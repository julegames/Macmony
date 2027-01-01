#!/bin/sh
# Rebuild the external Linux guest supervisor, never the iOS application.
# Usage: sh vm/guest/build-host.sh <iDroidmony git checkout> <Alpine aarch64 sysroot> <output>
set -eu
revision=a6cef246bb6b3aa2d47d4608f46430f91b525c4a
checkout=$(cd "$1" && pwd)
root=$(cd "$2" && pwd)
mkdir -p "$3"
out=$(cd "$3" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$(dirname "$0")/desktop.inc" "$out/desktop.inc"
git -C "$checkout" archive "$revision" ios/guest protocol LICENSE | tar -xf - -C "$work"
cp "$out/desktop.inc" "$work/ios/guest/desktop.inc"
cp "$(dirname "$0")/pointer.py" "$work/pointer.py"
cp "$(dirname "$0")/screen.py" "$(dirname "$0")/sound.py" "$(dirname "$0")/front.c" "$work/"
cd "$work"
# Keep upstream's oobe_page.json, which removes Huawei's activation-lock and
# recovery-key pages from the first-boot guide (the same four keys as Droidmony).
# Do not apply upstream's appkit binary patch: Macmony changes the framework's
# own appfreeze timeout parameter below instead.
# This only edits a temporary source checkout, not the firmware.
python3 - <<'PY'
from pathlib import Path
p = Path("ios/guest/prepare.cc")
lines = p.read_text().splitlines()
assert sum("oobe_page.json" in s for s in lines)==1
lines = [s for s in lines if 'libappkit_native.z.so' not in s]
code='\n'.join(lines)+'\n'
# HAD-W24 has no sys_prod/etc/oobe of its own, so the page list was never
# written there and setup waited for Huawei's activation without end.
oobe='is_dir("/fw/sys_prod/etc/oobe")'
assert code.count(oobe)==1
code=code.replace(oobe,'is_dir("/fw/sys_prod/etc")')
# The framework reads this value in thousandths. 10 schedules the check
# every 30 ms. Give software rendering three normal intervals (9 s).
# Use the same watchdog for all bundles, including the scene manager.
ratio='const.sys.dfx.appfreeze.timeout_unit_time_ratio='
exception=r'hiviewdfx.appfreeze.filter_bundle_name=com.ohos.sceneboard\n'
assert code.count(ratio+'10')==1 and code.count(exception)==1
code=code.replace(ratio+'10',ratio+'3000').replace(exception,'')
old='std::min(W,H)*160/360'
assert code.count(old)==1
code=code.replace(old,'c.num("dpi",std::min(W,H)*160/360)')
entry='bool prepare(const Conf&c)'
marker='empty_dir("chip_prod/etc/init");'
assert code.count(entry)==1 and code.count(marker)==1
code=code.replace(entry,'#include "desktop.inc"\n'+entry)
code=code.replace(marker,marker+' if(c.get("device.model")=="HAD-W24")macmony_pc_drivers();')
p.write_text(code)
# HAD-W24 sys_prod is an ext-family image. Keep it read-only like EROFS.
host=Path("ios/guest/host.cc")
src=host.read_text()
mount='need(p,(std::string("/fw/")+p).c_str(),"erofs",MS_RDONLY,nullptr)'
assert src.count(mount)==1
fs='(conf.get("device.model")=="HAD-W24" && !strcmp(p,"sys_prod")) ? "ext4" : "erofs"'
host.write_text(src.replace(mount,mount.replace('"erofs"',fs)))
PY
python3 pointer.py
python3 screen.py
python3 sound.py
gccdir=$(find "$root/usr/lib/gcc/aarch64-alpine-linux-musl" -mindepth 1 -maxdepth 1 -type d | head -1)
# The Vulkan driver runs inside HarmonyOS's programs, with their C library. Only
# its name and those of its functions are needed here.
printf '.globl %s\n.type %s,%%function\n%s: ret\n' dlopen dlopen dlopen dlsym dlsym dlsym \
    strcmp strcmp strcmp memset memset memset memcpy memcpy memcpy > libc.s
elf='clang --target=aarch64-linux-musl -fuse-ld=lld -nostdlib -shared'
$elf -Wl,-soname,libc.so libc.s -o libc.so
$elf -O2 -Wall -fPIC -fvisibility=hidden -fno-stack-protector -mno-outline-atomics -march=armv8-a \
    -isystem "$root/usr/include" -isystem "${HOMEBREW_PREFIX:-/opt/homebrew}/opt/vulkan-headers/include" \
    -Wl,-soname,vulkan.mac.so -Wl,--no-undefined -Wl,-z,max-page-size=16384 front.c libc.so -o vulkan_mac_so
llvm-strip vulkan_mac_so
xxd -i vulkan_mac_so > ios/guest/front.inc
clang++ --target=aarch64-alpine-linux-musl --sysroot="$root" --gcc-install-dir="$gccdir" \
    -stdlib=libstdc++ -static -std=c++20 -O2 -march=armv8-a -fno-exceptions \
    -ffunction-sections -Wl,--gc-sections --ld-path="$(command -v ld.lld)" \
    ios/guest/host.cc ios/guest/prepare.cc ios/guest/screen.cc -o "$out/host"
llvm-strip "$out/host"
printf '%s\n' "$revision" > "$out/source-revision"
cp LICENSE "$out/guest-license"
tar -czf "$out/guest-source.tar.gz" LICENSE protocol ios/guest/*.cc ios/guest/*.h ios/guest/*.inc front.c
