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
git -C "$checkout" archive "$revision" ios/guest protocol drivers/display/composer.cc drivers/link.h drivers/ohos.h LICENSE | tar -xf - -C "$work"
cp "$out/desktop.inc" "$work/ios/guest/desktop.inc"
cp "$(dirname "$0")/pointer.py" "$work/pointer.py"
cp "$(dirname "$0")/screen.py" "$(dirname "$0")/sound.py" "$(dirname "$0")/sideload.py" "$(dirname "$0")/front.c" \
    "$(dirname "$0")/light.py" "$(dirname "$0")/light.c" "$(dirname "$0")/clip.py" "$(dirname "$0")/clip.c" \
    "$(dirname "$0")/volume.py" "$(dirname "$0")/volume.c" "$work/"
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
code=code.replace(marker,marker+' if(c.get("device.model")=="HAD-W24"){ int mw=c.num("w",720),mh=c.num("h",1560); macmony_pc_w=mw; macmony_pc_h=mh; macmony_pc_dpi=std::max(80,std::min(640,c.num("dpi",std::min(mw,mh)*160/360))); macmony_pc_drivers(); }')
p.write_text(code)

# HarmonyOS 7.0 renamed RSHardwareThread to CompThread_0; also promote
# composer_host and multimodalinput threads to SCHED_RR so VSync/commit/input
# do not wait on CFS scheduling ticks.
grp=Path("ios/guest/groups.h")
gs=grp.read_text()
old_draw='static const std::set<std::string> drawing={"render_service","RSUniRenderThre","RSHardwareThrea","VSyncGenerator"};'
assert gs.count(old_draw)==1
gs=gs.replace(old_draw,'static const std::set<std::string> drawing={"render_service","RSUniRenderThre","RSHardwareThrea","CompThread_0","CompThread_1","VSyncGenerator"};')
old_loop='if(first&&c=="render_service")for(auto&t:list_dir("/proc/"+p+"/task")){ std::string d=read_file("/proc/"+p+"/task/"+t+"/comm"); if(!d.empty())d.pop_back(); pid_t i=atoi(t.c_str()); if(drawing.count(d)&&(syscall(SYS_sched_getscheduler,i)&15)!=SCHED_RR&&urgent(i))n++; }'
assert gs.count(old_loop)==1
gs=gs.replace(old_loop,'if(first&&(c=="render_service"||c=="composer_host"||c=="multimodalinput"))for(auto&t:list_dir("/proc/"+p+"/task")){ std::string d=read_file("/proc/"+p+"/task/"+t+"/comm"); if(!d.empty())d.pop_back(); pid_t i=atoi(t.c_str()); bool want=(c=="render_service")?drawing.count(d)!=0:true; if(want&&(syscall(SYS_sched_getscheduler,i)&15)!=SCHED_RR&&urgent(i))n++; }')
grp.write_text(gs)

# HAD-W24 sys_prod is an ext-family image, bind-mount optional tuned /msh over
# /g/msh, cap zram/swappiness for desktop RAM, and reduce periodic /proc scans.
host=Path("ios/guest/host.cc")
src=host.read_text()
mount='need(p,(std::string("/fw/")+p).c_str(),"erofs",MS_RDONLY,nullptr)'
assert src.count(mount)==1
fs='(conf.get("device.model")=="HAD-W24" && !strcmp(p,"sys_prod")) ? "ext4" : "erofs"'
src=src.replace(mount,mount.replace('"erofs"',fs))

guest_mnt='if(!need("guest","/g","erofs",MS_RDONLY,nullptr))fail("Droidmony\'s own files are missing");'
assert src.count(guest_mnt)==1
src=src.replace(guest_mnt,guest_mnt+' if(exists("/msh"))mount("/msh","/g/msh",nullptr,MS_BIND,nullptr);')

zram_old='snprintf(b,40,"%llu",(unsigned long long)i.totalram*i.mem_unit*3/2);'
assert src.count(zram_old)==1
src=src.replace(zram_old,'unsigned long long ram=(unsigned long long)i.totalram*i.mem_unit; snprintf(b,40,"%llu",ram>=(8ull<<30)?(4ull<<30):ram*3/2);')
swap_old='put("/proc/sys/vm/swappiness","150");'
assert src.count(swap_old)==1
src=src.replace(swap_old,'put("/proc/sys/vm/swappiness","20");')

# Cache samgr's PID once found so the 2 s liveness check is 1 file read instead
# of scanning every /proc/<pid>/comm entry.
run_old='static bool running(const char*name){ for(auto&p:list_dir("/proc"))if(isdigit((unsigned char)p[0])&&read_file("/proc/"+p+"/comm")==std::string(name)+"\\n")return true; return false; }'
assert src.count(run_old)==1
src=src.replace(run_old,run_old+'\nstatic bool samgr_alive(){ static std::string cached; if(!cached.empty()&&read_file("/proc/"+cached+"/comm")=="samgr\\n")return true; cached.clear(); for(auto&p:list_dir("/proc"))if(isdigit((unsigned char)p[0])&&read_file("/proc/"+p+"/comm")=="samgr\\n"){ cached=p; return true; } return false; }')
samgr_old='if(running("samgr")){ lives=true; gone=0; }'
assert src.count(samgr_old)==1
src=src.replace(samgr_old,'if(samgr_alive()){ lives=true; gone=0; }')

# Back off groups_sort once HarmonyOS is running and settled; gate periodic
# groups_tell and busiest /proc+kmsg bursts behind drmy.debug=1.
sort_old='if(groups&&(!shown||k%20==0)){ if(int n=groups_sort(careful<1))say("%d threads that draw go first",n); } if(shown&&groups&&(after+=2)%60==40&&after<300)say("groups: %s",groups_tell().c_str());'
assert src.count(sort_old)==1
src=src.replace(sort_old,'if(groups&&(!shown||(!fine&&k%20==0)||(fine&&k%120==0))){ if(int n=groups_sort(careful<1))say("%d threads that draw go first",n); } if(conf.num("debug",0)&&shown&&groups&&(after+=2)%60==40&&after<300)say("groups: %s",groups_tell().c_str());')

busy_old='std::thread(busiest,30).detach();'
assert src.count(busy_old)==1
src=src.replace(busy_old,'if(conf.num("debug",0))std::thread(busiest,30).detach();')

host.write_text(src)
PY
python3 pointer.py
python3 screen.py
python3 sound.py
python3 light.py
python3 sideload.py
python3 clip.py
python3 volume.py
gccdir=$(find "$root/usr/lib/gcc/aarch64-alpine-linux-musl" -mindepth 1 -maxdepth 1 -type d | head -1)
# The Vulkan and display composer drivers run inside HarmonyOS's programs, with
# their C library. Only library SONAMEs and imported symbol names are needed.
printf '.globl %s\n.type %s,%%function\n%s: ret\n' dlopen dlopen dlopen dlsym dlsym dlsym \
    strcmp strcmp strcmp memset memset memset memcpy memcpy memcpy > libc.s
elf='clang --target=aarch64-linux-musl -fuse-ld=lld -nostdlib -shared'
$elf -Wl,-soname,libc.so libc.s -o libc.so
$elf -O2 -Wall -fPIC -fvisibility=hidden -fno-stack-protector -mno-outline-atomics -march=armv8-a \
    -isystem "$root/usr/include" -isystem "${HOMEBREW_PREFIX:-/opt/homebrew}/opt/vulkan-headers/include" \
    -Wl,-soname,vulkan.mac.so -Wl,--no-undefined -Wl,-z,max-page-size=16384 front.c libc.so -o vulkan_mac_so
llvm-strip vulkan_mac_so
xxd -i vulkan_mac_so > ios/guest/front.inc

printf '.globl %s\n.type %s,%%function\n%s: ret\n' HiLogPrint HiLogPrint HiLogPrint > libhilog.s
$elf -Wl,-soname,libhilog.so libhilog.s -o libhilog.so
printf '.globl %s\n.type %s,%%function\n%s: ret\n' _Znwm _Znwm _Znwm _ZdlPv _ZdlPv _ZdlPv > libcxx.s
$elf -Wl,-soname,libc++.so libcxx.s -o libc++.so
{
  for sym in pthread_mutex_lock pthread_mutex_unlock pthread_cond_wait pthread_cond_broadcast \
      pthread_create sched_yield sendmsg recvmsg socket connect close usleep clock_gettime \
      memcpy memset fstat strcmp ioctl fcntl open __errno_location strlen snprintf calloc free; do
    printf '.globl %s\n.type %s,%%function\n%s: ret\n' "$sym" "$sym" "$sym"
  done
} > libmusl.s
$elf -Wl,-soname,libc.musl-aarch64.so.1 libmusl.s -o libc.musl-aarch64.so.1
clang++ --target=aarch64-linux-musl --sysroot="$root" --gcc-install-dir="$gccdir" \
    -Idrivers -Iprotocol -DSYSTEM_NEW -O2 -Wall -Wno-unused -fPIC -fvisibility=hidden \
    -fno-exceptions -fno-rtti -fno-stack-protector -fno-sized-deallocation -fno-threadsafe-statics \
    -mno-outline-atomics -march=armv8-a -std=c++20 -c drivers/display/composer.cc -o composer.o
$elf -Wl,-Bsymbolic -Wl,-z,max-page-size=16384 -Wl,-soname,libdisplay_composer_vdi_impl.z.so \
    -Wl,--no-undefined composer.o libhilog.so libc++.so libc.musl-aarch64.so.1 -o composer_vdi_so
llvm-strip composer_vdi_so
xxd -i composer_vdi_so > ios/guest/composer.inc

for sym in dlopen dlsym atoi calloc lseek pread _exit __errno_location poll read write snprintf sscanf strrchr __libc_start_main; do
    printf '.globl %s\n.type %s,%%function\n%s: ret\n' "$sym" "$sym" "$sym"
done > libprogram.s
$elf -Wl,-soname,libc.so libprogram.s -o libprogram.so
for tool in light clip volume; do
    clang --target=aarch64-linux-musl -fuse-ld=lld -nostdlib -O2 -Wall -fPIE -pie -fno-stack-protector \
        -mno-outline-atomics -march=armv8-a -isystem "$root/usr/include" \
        -Wl,-dynamic-linker,/lib/ld-musl-aarch64.so.1 -Wl,-z,max-page-size=16384 \
        "$root/usr/lib/Scrt1.o" "$root/usr/lib/crti.o" $tool.c libprogram.so "$root/usr/lib/crtn.o" -o macmony_$tool
    llvm-strip macmony_$tool
    xxd -i macmony_$tool > ios/guest/$tool.inc
done

clang++ --target=aarch64-alpine-linux-musl --sysroot="$root" --gcc-install-dir="$gccdir" \
    -stdlib=libstdc++ -static -std=c++20 -O2 -march=armv8-a -fno-exceptions \
    -ffunction-sections -Wl,--gc-sections --ld-path="$(command -v ld.lld)" \
    ios/guest/host.cc ios/guest/prepare.cc ios/guest/screen.cc -o "$out/host"
llvm-strip "$out/host"
printf '%s\n' "$revision" > "$out/source-revision"
cp LICENSE "$out/guest-license"
tar -czf "$out/guest-source.tar.gz" LICENSE protocol drivers/display/composer.cc drivers/link.h drivers/ohos.h ios/guest/*.cc ios/guest/*.h ios/guest/*.inc front.c light.c clip.c volume.c
