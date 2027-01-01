#!/bin/sh
# Build a tuned Linux 6.12.123 ARM64 guest kernel for Macmony on Apple Silicon HVF.
#
# Tunings over pinned iDroidmony a6cef246 (ios/guest/kernel.{config,patch}, slow.c):
# - CONFIG_HZ_1000=y (1 ms tick instead of 10 ms CONFIG_HZ_100)
# - CONFIG_FUTEX_PI=y + CONFIG_RT_MUTEXES=y (enables PI futex locking in tuned msh)
# - CONFIG_EROFS_FS_PCPU_KTHREAD=y + CONFIG_EROFS_FS_PCPU_KTHREAD_HIPRI=y
#   (per-CPU high-priority LZ4 decompression kthreads across the 6 EROFS partitions)
# - CONFIG_IKCONFIG=y + CONFIG_IKCONFIG_PROC=y (/proc/config.gz verification)
# - Guard mm_cpumask()/smp_mb()/loaded_mm in check_and_switch_context() with
#   if (!tlb_keeps) to eliminate cross-vCPU atomic bounce on every context switch.
# - virtgpu_vram.c: mmap of a VirtIO GPU blob honours its offset (the display driver's
#   metadata table lies behind the picture).
# - Preserves CONFIG_ARM64_4K_PAGES=y, CONFIG_PREEMPT=y, CONFIG_NO_HZ_IDLE=y,
#   CONFIG_COMPACTION=n, CONFIG_MIGRATION=n, slow.c, and VirtIO GPU 16K blob patch.
#
# On Linux arm64: builds directly in a temporary directory.
# On macOS arm64: boots an ephemeral QEMU/HVF Alpine arm64 guest (-smp 8 -m 6144)
# using an existing read-only bootstrap kernel and compiles entirely in guest tmpfs.
#
# Usage: sh vm/guest/tune-kernel.sh [iDroidmony_checkout] [output_dir]
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
CHECKOUT=${1:-"$ROOT/build/compat/iDroidmony"}
OUT_DIR=${2:-"$ROOT/build/guest"}
REV=a6cef246bb6b3aa2d47d4608f46430f91b525c4a

LINUX_VER=6.12.123
LINUX_SUM=392e4f76ff9c70efabf4dc6d35ed340934b8b8c58e1c02fe8e19c53d842d37d5
LINUX_URL="https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-${LINUX_VER}.tar.xz"

ALPINE_VER=3.21.10
ALPINE_SUM=fc957a820e80660eec7c1dde2b619385f153f1c04d0eb537449eb6b6c24ba107
ALPINE_URL="https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/aarch64/alpine-minirootfs-${ALPINE_VER}-aarch64.tar.gz"

DOWNLOADS="$ROOT/build/downloads"
mkdir -p "$DOWNLOADS" "$OUT_DIR"

verify_sha256() {
    expected=$1
    file=$2
    if command -v sha256sum >/dev/null 2>&1; then
        actual=$(sha256sum "$file" | awk '{print $1}')
    else
        actual=$(shasum -a 256 "$file" | awk '{print $1}')
    fi
    if [ "$actual" != "$expected" ]; then
        echo "SHA-256 mismatch for $file: got $actual, expected $expected" >&2
        exit 1
    fi
}

fetch_file() {
    url=$1
    dest=$2
    sum=$3
    if [ ! -f "$dest" ]; then
        echo "Downloading $(basename "$dest")..."
        curl -sSfL --retry 5 -o "$dest.part" "$url"
        mv "$dest.part" "$dest"
    fi
    verify_sha256 "$sum" "$dest"
}

LINUX_TAR="$DOWNLOADS/linux-${LINUX_VER}.tar.xz"
fetch_file "$LINUX_URL" "$LINUX_TAR" "$LINUX_SUM"

TMP=$(mktemp -d /tmp/macmony-kernel-XXXXXX)
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/in" "$TMP/result"

# Extract pinned iDroidmony kernel inputs
git -C "$CHECKOUT" show "${REV}:ios/guest/kernel.config" > "$TMP/in/base.config"
git -C "$CHECKOUT" show "${REV}:ios/guest/kernel.patch" > "$TMP/in/kernel.patch"
git -C "$CHECKOUT" show "${REV}:ios/guest/slow.c" > "$TMP/in/slow.c"

# Produce tuned kernel config fragment
python3 - "$TMP/in/base.config" "$TMP/in/fragment" <<'PY'
import sys
from pathlib import Path

src = Path(sys.argv[1]).read_text()
for old, new in (
    ('CONFIG_LOCALVERSION="-droidmony"', 'CONFIG_LOCALVERSION="-macmony"'),
    ('CONFIG_HZ_100=y', 'CONFIG_HZ_1000=y'),
):
    assert src.count(old) == 1, f'expected 1 occurrence of {old}'
    src = src.replace(old, new, 1)

extra = """
# Macmony Apple Silicon HVF tuning
CONFIG_RT_MUTEXES=y
CONFIG_FUTEX_PI=y
CONFIG_EROFS_FS_PCPU_KTHREAD=y
CONFIG_EROFS_FS_PCPU_KTHREAD_HIPRI=y
CONFIG_IKCONFIG=y
CONFIG_IKCONFIG_PROC=y
"""
Path(sys.argv[2]).write_text(src + extra)
PY

cat > "$TMP/in/build-inside.sh" <<'EOF'
#!/bin/sh
set -eu
IN=$1
WORK=$2
OUT=$3

mkdir -p "$WORK" "$OUT"
echo "[kernel] extracting Linux 6.12.123..."
mkdir -p "$WORK/linux"
tar -xf "$IN/linux-6.12.123.tar.xz" --strip-components=1 -C "$WORK/linux"

cd "$WORK/linux"
echo "[kernel] applying iDroidmony patch..."
patch -s -p1 < "$IN/kernel.patch"

echo "[kernel] applying Macmony tlb_keeps + FUTEX_PI Kconfig tuning..."
python3 - <<'PY'
from pathlib import Path

def replace_once(path, old, new, label):
    p = Path(path)
    s = p.read_text()
    c = s.count(old)
    if c != 1:
        raise AssertionError(f'{label}: expected 1 match in {path}, found {c}')
    p.write_text(s.replace(old, new, 1))

# 1. Expose FUTEX_PI with select RT_MUTEXES so minimal allnoconfig enables PI futexes
replace_once(
    'init/Kconfig',
    'config FUTEX_PI\n\tbool\n\tdepends on FUTEX && RT_MUTEXES\n\tdefault y\n',
    'config FUTEX_PI\n\tbool "Priority-inheritance futexes"\n\tdepends on FUTEX\n\tselect RT_MUTEXES\n\tdefault y\n',
    'init/Kconfig FUTEX_PI',
)

# 2. Skip per-switch mm_cpumask atomics + smp_mb() + loaded_mm when tlb_keeps is active on HVF
replace_once(
    'arch/arm64/mm/context.c',
    '\tstruct mm_struct *before = this_cpu_read(loaded_mm);\n'
    '\tunsigned long flags;\n'
    '\tunsigned int cpu;\n'
    '\tu64 asid, old_active_asid;\n\n'
    '\t/* see __tlb_only_here() */\n'
    '\tcpumask_set_cpu(smp_processor_id(), mm_cpumask(mm));\n'
    '\tsmp_mb();\n',
    '\tstruct mm_struct *before = NULL;\n'
    '\tunsigned long flags;\n'
    '\tunsigned int cpu;\n'
    '\tu64 asid, old_active_asid;\n\n'
    '\tif (!tlb_keeps) {\n'
    '\t\tbefore = this_cpu_read(loaded_mm);\n'
    '\t\t/* see __tlb_only_here() */\n'
    '\t\tcpumask_set_cpu(smp_processor_id(), mm_cpumask(mm));\n'
    '\t\tsmp_mb();\n'
    '\t}\n',
    'context.c enter tlb_keeps guard',
)

replace_once(
    'arch/arm64/mm/context.c',
    '\t/* The change of the ASID has emptied the TLB. */\n'
    '\tif (before && before != mm)\n'
    '\t\tcpumask_clear_cpu(smp_processor_id(), mm_cpumask(before));\n'
    '\tthis_cpu_write(loaded_mm, mm);\n',
    '\tif (!tlb_keeps) {\n'
    '\t\t/* The change of the ASID has emptied the TLB. */\n'
    '\t\tif (before && before != mm)\n'
    '\t\t\tcpumask_clear_cpu(smp_processor_id(), mm_cpumask(before));\n'
    '\t\tthis_cpu_write(loaded_mm, mm);\n'
    '\t}\n',
    'context.c exit tlb_keeps guard',
)

# 3. Map a picture buffer from the offset that was asked for, not always from its first byte.
# The display driver keeps a lock and a metadata table behind the picture. Without this it
# found the first pixels there instead: the compositor then waited for a "lock" that was a
# pixel (100,000 sched_yield calls per lookup, a whole CPU while scrolling) and blanked it.
replace_once(
    'drivers/gpu/drm/virtio/virtgpu_vram.c',
    '\tif (vm_size > vram->vram_node.size)\n'
    '\t\treturn -EINVAL;\n',
    '\tif (vma->vm_pgoff > vram->vram_node.size >> PAGE_SHIFT ||\n'
    '\t    vm_size > vram->vram_node.size - (vma->vm_pgoff << PAGE_SHIFT))\n'
    '\t\treturn -EINVAL;\n',
    'virtgpu_vram.c offset check',
)
replace_once(
    'drivers/gpu/drm/virtio/virtgpu_vram.c',
    '\t\t\t\t vram->vram_node.start >> PAGE_SHIFT,\n',
    '\t\t\t\t (vram->vram_node.start >> PAGE_SHIFT) + vma->vm_pgoff,\n',
    'virtgpu_vram.c offset',
)
PY

cp "$IN/fragment" fragment
cp "$IN/slow.c" kernel/time/slow.c
grep -q slow.o kernel/time/Makefile || echo 'obj-y += slow.o' >> kernel/time/Makefile
sed -i 'N;s/^void __init\nsched_clock_register/void\nsched_clock_register/;P;D' kernel/time/sched_clock.c

export ARCH=arm64 LLVM=1 KBUILD_BUILD_USER=macmony KBUILD_BUILD_HOST=macmony KBUILD_BUILD_TIMESTAMP=@0
echo "[kernel] running allnoconfig..."
KCONFIG_ALLCONFIG=fragment make -s allnoconfig

for l in $(grep '^CONFIG_.*=y' fragment); do
    grep -qx "$l" .config || { echo "CONFIG NOT SET: $l" >&2; exit 1; }
done
for l in $(sed -n 's/^# \(CONFIG_[A-Z0-9_]*\) is not set$/\1/p' fragment); do
    ! grep -q "^$l=" .config || { echo "CONFIG STILL SET: $l" >&2; exit 1; }
done
for forbidden in CONFIG_COMPACTION CONFIG_MIGRATION CONFIG_TRANSPARENT_HUGEPAGE CONFIG_HZ_100; do
    ! grep -q "^${forbidden}=y" .config || { echo "FORBIDDEN CONFIG SET: $forbidden" >&2; exit 1; }
done

JOBS=$(nproc)
echo "[kernel] compiling Image with LLVM=1 -j${JOBS}..."
make -s -j"$JOBS" Image
cp arch/arm64/boot/Image "$OUT/Image"
cp .config "$OUT/config"
ls -lh "$OUT/Image"
EOF
chmod 755 "$TMP/in/build-inside.sh"

if [ "$(uname -s)" = "Linux" ] && [ "$(uname -m)" = "aarch64" ]; then
    ln -s "$LINUX_TAR" "$TMP/in/linux-${LINUX_VER}.tar.xz"
    sh "$TMP/in/build-inside.sh" "$TMP/in" "$TMP/work" "$TMP/result"
else
    # Ephemeral QEMU/HVF Alpine arm64 build on macOS
    QEMU_BIN=${QEMU_BIN:-}
    if [ -z "$QEMU_BIN" ]; then
        for cand in \
            "$ROOT/build/gpu/bin/qemu-system-aarch64" \
            "/Applications/Macmony.app/Contents/Resources/gpu/bin/qemu-system-aarch64" \
            "$(command -v qemu-system-aarch64 2>/dev/null || true)"; do
            if [ -n "$cand" ] && [ -x "$cand" ]; then
                QEMU_BIN=$cand
                break
            fi
        done
    fi
    if [ -z "$QEMU_BIN" ]; then
        echo "No qemu-system-aarch64 found (set QEMU_BIN or build Macmony GPU first)" >&2
        exit 1
    fi

    BOOTSTRAP_KERNEL=${BOOTSTRAP_KERNEL:-}
    if [ -z "$BOOTSTRAP_KERNEL" ]; then
        for cand in \
            "$HOME/Library/Application Support/Macmony/runtimes/iDroidmony-0.1.1-mm1/kernel" \
            "$OUT_DIR/kernel"; do
            if [ -f "$cand" ]; then
                BOOTSTRAP_KERNEL=$cand
                break
            fi
        done
    fi
    if [ -z "$BOOTSTRAP_KERNEL" ]; then
        echo "No bootstrap ARM64 kernel found (set BOOTSTRAP_KERNEL)" >&2
        exit 1
    fi

    ALPINE_TAR="$DOWNLOADS/alpine-minirootfs-${ALPINE_VER}-aarch64.tar.gz"
    fetch_file "$ALPINE_URL" "$ALPINE_TAR" "$ALPINE_SUM"

    # Build initramfs = Alpine minirootfs + /init
    mkdir -p "$TMP/overlay"
    cat > "$TMP/overlay/init" <<'EOF'
#!/bin/sh
set -eu
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
mkdir -p /dev/pts /dev/shm /tmp /build
mount -t devpts devpts /dev/pts
mount -t tmpfs -o size=5G tmpfs /build
mount -t tmpfs -o size=512M tmpfs /tmp

finish() {
    rc=$?
    echo "MACMONY_KERNEL_BUILD_RC=$rc"
    sync
    poweroff -f || echo o > /proc/sysrq-trigger || true
    sleep 5
}
trap finish EXIT

ip link set lo up
ip link set eth0 up
ip addr add 10.0.2.15/24 dev eth0
ip route add default via 10.0.2.2
printf 'nameserver 10.0.2.3\n' > /etc/resolv.conf

echo "[vm] installing Alpine LLVM/kernel build toolchain..."
apk add --no-cache clang lld llvm make flex bison bc perl python3 bash xz tar patch musl-dev linux-headers findutils diffutils coreutils

mkdir -p /build/in /build/out
echo "[vm] reading inputs from /dev/vda..."
tar -xf /dev/vda -C /build/in
sh /build/in/build-inside.sh /build/in /build/work /build/out

echo "[vm] writing Image + config to /dev/vdb..."
tar -cf /dev/vdb -C /build/out Image config
sync
echo "MACMONY_KERNEL_BUILD_OK=1"
EOF
    chmod 755 "$TMP/overlay/init"

    bsdtar -cf - --format newc -C "$TMP/overlay" init "@$ALPINE_TAR" | gzip -1 > "$TMP/initrd.cpio.gz"

    # Pack inputs into /dev/vda tar and allocate 64 MiB /dev/vdb output image
    cp "$LINUX_TAR" "$TMP/in/linux-${LINUX_VER}.tar.xz"
    COPYFILE_DISABLE=1 tar -cf "$TMP/in.tar" -C "$TMP/in" .
    python3 -c 'import sys; open(sys.argv[1], "wb").truncate(64 << 20)' "$TMP/out.raw"

    QEMU_SHARE=$(dirname "$(dirname "$QEMU_BIN")")/share/qemu
    echo "Launching ephemeral QEMU/HVF Alpine arm64 builder ($QEMU_BIN)..."
    set -- "$QEMU_BIN"
    if [ -d "$QEMU_SHARE" ]; then
        set -- "$@" -L "$QEMU_SHARE"
    fi
    "$@" -no-user-config -nodefaults -no-reboot \
        -machine virt,accel=hvf,gic-version=3 -cpu host -m 6144 -smp 8 \
        -kernel "$BOOTSTRAP_KERNEL" -initrd "$TMP/initrd.cpio.gz" \
        -append "console=ttyAMA0 panic=-1 loglevel=3 tlb_keeps rdinit=/init" \
        -serial stdio -display none -monitor none \
        -drive "if=none,format=raw,id=in,readonly=on,file=$TMP/in.tar" \
        -device virtio-blk-pci,drive=in \
        -drive "if=none,format=raw,id=out,cache=writeback,file=$TMP/out.raw" \
        -device virtio-blk-pci,drive=out \
        -netdev user,id=nic -device virtio-net-pci,netdev=nic,romfile= \
        -device virtio-rng-pci

    tar -xf "$TMP/out.raw" -C "$TMP/result" Image config
fi

# Verify ARM64 Image header, 4K page size flag, embedded IKCONFIG, and runtime markers
python3 - "$TMP/result/Image" "$TMP/result/config" <<'PY'
import gzip, struct, sys
from pathlib import Path

img = Path(sys.argv[1]).read_bytes()
cfg = Path(sys.argv[2]).read_text()

assert len(img) > 4 << 20, f'Image too small: {len(img)}'
assert img[56:60] == b'ARM\x64', f'Bad ARM64 Image magic: {img[56:60]!r}'
flags, = struct.unpack_from('<Q', img, 24)
page_code = (flags >> 1) & 3
assert page_code == 1, f'Expected 4K pages (code 1), got {page_code}'

# Extract embedded /proc/config.gz directly from the compiled Image binary
st = img.index(b'IKCFG_ST') + 8
ed = img.index(b'IKCFG_ED', st)
embedded_cfg = gzip.decompress(img[st:ed]).decode('utf-8')
assert embedded_cfg == cfg, 'Embedded IKCONFIG does not match exported .config'
lines = set(embedded_cfg.splitlines())

required = [
    'CONFIG_ARM64_4K_PAGES=y',
    'CONFIG_LOCALVERSION="-macmony"',
    'CONFIG_PREEMPT=y',
    'CONFIG_HZ_1000=y',
    'CONFIG_NO_HZ_IDLE=y',
    'CONFIG_HIGH_RES_TIMERS=y',
    'CONFIG_RT_MUTEXES=y',
    'CONFIG_FUTEX=y',
    'CONFIG_FUTEX_PI=y',
    'CONFIG_EROFS_FS_ZIP=y',
    'CONFIG_EROFS_FS_PCPU_KTHREAD=y',
    'CONFIG_EROFS_FS_PCPU_KTHREAD_HIPRI=y',
    'CONFIG_IKCONFIG=y',
    'CONFIG_IKCONFIG_PROC=y',
]
for item in required:
    assert item in lines, f'Missing {item} in embedded Image config'

forbidden = [
    'CONFIG_HZ_100=y',
    'CONFIG_COMPACTION=y',
    'CONFIG_MIGRATION=y',
    'CONFIG_TRANSPARENT_HUGEPAGE=y',
]
for item in forbidden:
    assert item not in lines, f'Forbidden {item} present in embedded Image config'

for needle in (b'6.12.123-macmony', b'tlb_keeps', b'erofs_worker/%u'):
    assert needle in img, f'Expected literal {needle!r} in built Image'

print(f'Verified ARM64 4K Image ({len(img)} bytes, flags=0x{flags:x}, embedded IKCONFIG matches)')
PY

cp "$TMP/result/Image" "$OUT_DIR/kernel.tmp"
mv "$OUT_DIR/kernel.tmp" "$OUT_DIR/kernel"
cp "$TMP/result/config" "$OUT_DIR/kernel.config.tmp"
mv "$OUT_DIR/kernel.config.tmp" "$OUT_DIR/kernel.config"
echo "Installed tuned kernel -> $OUT_DIR/kernel ($(wc -c < "$OUT_DIR/kernel") bytes)"
