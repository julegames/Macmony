#!/bin/sh
# Build the QEMU that gives HarmonyOS the Mac's GPU, into build/gpu.
#
#   guest: Mesa Venus -> virtio-gpu -> virglrenderer -> MoltenVK -> Metal
#
# Usage: sh vm/gpu/build.sh
# QEMU_TARBALL and VIRGL_SRC (a git checkout) replace the two downloads.
set -eu
qemu=11.2.0
qemu_hash=baae6eac4a6dbeffaff194e23f0fe7f72514480071bb2d0f0e9b70c3b4aaded5
virgl=dd0652b13e589c4c124ea79123a3adcd85173f4f
brew=${HOMEBREW_PREFIX:-/opt/homebrew}
packages='meson ninja pkgconf glib pixman libslirp dtc molten-vk vulkan-headers libepoxy'

cd "$(dirname "$0")/../.."
here=$PWD
out=$here/build/gpu
stamp=$(cat vm/gpu/build.sh vm/gpu/*.patch vm/gpu/probe.c vm/gpu/metal_reads.cpp vm/gpu/weaken.py vm/gpu/entitlements.plist | shasum -a 256 | cut -d' ' -f1)
if [ "$(cat "$out/stamp" 2>/dev/null)" = "$stamp" ]; then exit 0; fi

for name in $packages; do
    test -d "$brew/opt/$name" || { echo "Please run: brew install $packages" >&2; exit 1; }
done
export PATH="$brew/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=13.0

# QEMU cannot be built below a path with spaces in it.
work=$(mktemp -d /tmp/macmony-gpu.XXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir -p build/downloads

tarball=${QEMU_TARBALL:-build/downloads/qemu-$qemu.tar.xz}
if [ ! -f "$tarball" ]; then
    curl -q -fL --proto '=https' --retry 3 -o "$tarball.partial" "https://download.qemu.org/qemu-$qemu.tar.xz"
    mv "$tarball.partial" "$tarball"
fi
echo "$qemu_hash  $tarball" | shasum -a 256 -c - >/dev/null
source=${VIRGL_SRC:-build/downloads/virglrenderer}
if [ ! -d "$source/.git" ]; then git init -q "$source"; fi
if ! git -C "$source" cat-file -e "$virgl" 2>/dev/null; then
    git -C "$source" fetch -q --depth=1 https://github.com/utmapp/virglrenderer.git "$virgl"
fi

mkdir "$work/virgl"
git -C "$source" archive "$virgl" | tar -xf - -C "$work/virgl"
tar -xJf "$tarball" -C "$work"
patch -s -p1 -d "$work/virgl" < vm/gpu/virglrenderer.patch
patch -s -p1 -d "$work/qemu-$qemu" < vm/gpu/qemu.patch

# virglrenderer generates some of its tables with PyYAML.
if ! python3 -c 'import yaml' 2>/dev/null; then
    python3 -m venv "$work/venv"
    "$work/venv/bin/pip" install -q pyyaml==6.0.3
    PATH="$work/venv/bin:$PATH"
fi

echo 'Building virglrenderer'
(
    cd "$work/virgl"
    meson setup build . --prefix="$work/prefix" -Dbuildtype=release -Ddefault_library=static \
        -Dvenus=true -Dplatforms= -Drender-server-mode=thread -Drender-server-worker=thread -Dtests=false
    ninja -C build install
) > "$work/log" 2>&1 || { tail -40 "$work/log" >&2; exit 1; }

echo 'Building QEMU'
(
    mkdir "$work/qemu-$qemu/build"
    cd "$work/qemu-$qemu/build"
    PKG_CONFIG_PATH="$work/prefix/lib/pkgconfig" ../configure --target-list=aarch64-softmmu \
        --without-default-features --disable-tcg --enable-system --enable-hvf --enable-vnc --enable-slirp \
        --enable-pixman --enable-virglrenderer --enable-fdt=system --disable-tools --disable-docs \
        --disable-guest-agent --extra-cflags="-I$brew/include" --extra-ldflags="-L$brew/lib"
    ninja qemu-system-aarch64
) > "$work/log" 2>&1 || { tail -40 "$work/log" >&2; exit 1; }

stage=$work/stage
mkdir -p "$stage/bin" "$stage/lib" "$stage/share/qemu/keymaps" "$stage/notices"
cp "$work/qemu-$qemu/build/qemu-system-aarch64" "$stage/bin/"
strip -x "$stage/bin/qemu-system-aarch64" 2>/dev/null
cp "$work/qemu-$qemu/pc-bios/keymaps/en-us" "$stage/share/qemu/keymaps/"
clang -O2 -Wall -I"$brew/include" vm/gpu/probe.c -o "$stage/bin/probe"

# Bring along every library that is not part of macOS, and what those need.
# MoltenVK is linked again with a hook in front of its shader converter, see
# metal_reads.cpp. The hook depends on the exact version.
molten=$(basename "$(readlink "$brew/opt/molten-vk")")
case $molten in
1.4.2|1.4.2_*)
    convert=__ZN3mvk19SPIRVToMSLConverter7convertERNS_33SPIRVToMSLConversionConfigurationERNS_26SPIRVToMSLConversionResultEbbb
    mkdir "$work/molten"
    (cd "$work/molten" && ar x "$brew/opt/molten-vk/lib/libMoltenVK.a" && chmod u+w ./*.o)
    ld -r -arch arm64 -platform_version macos 13.0 13.0 -alias "$convert" _macmony_convert_original \
        "$work"/molten/*.o -o "$work/molten.o"
    python3 vm/gpu/weaken.py "$work/molten.o" "$convert"
    clang++ -std=c++17 -O2 -Wall -dynamiclib vm/gpu/metal_reads.cpp "$work/molten.o" \
        -install_name @executable_path/../lib/libMoltenVK.dylib -framework Metal -framework Foundation \
        -framework QuartzCore -framework CoreGraphics -framework IOSurface -framework IOKit -framework AppKit \
        -o "$stage/lib/libMoltenVK.dylib"
    strip -x "$stage/lib/libMoltenVK.dylib" 2>/dev/null ;;
*)
    echo "warning: MoltenVK $molten is not 1.4.2, some icons in HarmonyOS will be blank" >&2
    cp "$brew/opt/molten-vk/lib/libMoltenVK.dylib" "$stage/lib/" ;;
esac
adopt() {
    otool -L "$1" | awk -v p="$brew/" 'NR>1 && index($1,p)==1 {print $1}' | while read -r dep; do
        name=${dep##*/}
        if [ "$name" != "${1##*/}" ]; then
            install_name_tool -change "$dep" "@executable_path/../lib/$name" "$1" 2>/dev/null
        fi
        if [ ! -f "$stage/lib/$name" ]; then
            cp "$dep" "$stage/lib/$name"
            chmod u+w "$stage/lib/$name"
            adopt "$stage/lib/$name"
        fi
    done
    case $1 in *.dylib) install_name_tool -id "@executable_path/../lib/${1##*/}" "$1" 2>/dev/null;; esac
}
chmod u+w "$stage/lib/libMoltenVK.dylib"
adopt "$stage/lib/libMoltenVK.dylib"
adopt "$stage/bin/qemu-system-aarch64"
if otool -L "$stage"/bin/* "$stage"/lib/* | grep -F "	$brew/"; then
    echo 'A library was left behind' >&2; exit 1
fi

cp "$work/qemu-$qemu/COPYING" "$stage/notices/QEMU-GPL-2.0.txt"
cp "$work/qemu-$qemu/COPYING.LIB" "$stage/notices/LGPL-2.1.txt"
cp "$work/virgl/COPYING" "$stage/notices/virglrenderer.txt"
for pair in molten-vk:LICENSE libepoxy:COPYING pixman:COPYING libslirp:COPYRIGHT pcre2:LICENCE.md gettext:COPYING; do
    cp "$brew/opt/${pair%%:*}/${pair#*:}" "$stage/notices/${pair%%:*}.txt"
done
for name in glib pixman libslirp dtc molten-vk libepoxy pcre2 gettext; do
    echo "$name $(basename "$(readlink "$brew/opt/$name")")"
done > "$stage/notices/versions.txt"

for lib in "$stage"/lib/*.dylib "$stage/bin/probe"; do codesign -f -s - "$lib" 2>/dev/null; done
codesign -f -s - --entitlements vm/gpu/entitlements.plist "$stage/bin/qemu-system-aarch64" 2>/dev/null
"$stage/bin/qemu-system-aarch64" -device help | grep -q virtio-gpu-venus-pci
echo "$stamp" > "$stage/stamp"
rm -rf "$out"
ditto "$stage" "$out"
echo "Built $out"
