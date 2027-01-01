"""Macmony host for an external iDroidmony Linux guest.

Use QEMU/HVF on Apple Silicon. The original Huawei partitions stay read-only.
Only keyboard, touch, time, battery, frame counters, pointer images and power
signals cross the local control channel, and sound has a channel of its own. No
host file sharing, forwarded ports or console commands.
"""
import base64
import fcntl
import gzip
import hashlib
import os
from pathlib import Path
import queue
import re
import signal
import shutil
import socket
import struct
import subprocess
import tempfile
import threading
import time
import zipfile
import zlib

import hapsign
from linuxvm import DISKS, cpio

VERSION = '0.1.1'
ARCHIVE_HASH = '82c43b5f3e48ae90f5f932b967b4f78f4df6faf346ddb4bb9d1080b7c529e736'
SOURCE = 'a6cef246bb6b3aa2d47d4608f46430f91b525c4a'
URL = ('https://github.com/ZONGRUICHD-Rd/iDroidmony/releases/download/'
       f'v{VERSION}/iDroidmony-{VERSION}-unsigned.ipa')
FILES = {
    'kernel':'e86d270b36761421b0b976778a28a7b7e5d5413567fa2a64d2d5bc9c223a19ff',
    'guest.erofs':'419b7cdf5686def3a28f3483ded001691bae59a15c39a2542b411a437b5a7c73',
    'data.sparse':'066e75a3040255ec76ffdad5e331210c65470ec8d8c0c36efca433b68441e43d',
}
DISPLAY = {'phone':(720,1620,320), 'pc':(1440,960,160)}
NATIVE_PIXELS = 3840*2400


def verify(archive):
    h=hashlib.sha256()
    with archive.open('rb') as f:
        for b in iter(lambda:f.read(1<<20),b''):
            h.update(b)
    if h.hexdigest()!=ARCHIVE_HASH:
        raise ValueError('运行组件与上游发布的 SHA-256 不一致')


def install(archive,dest):
    """Use the pinned release's kernel and drivers, not its app or boot policy."""
    verify(archive)
    dest.parent.mkdir(parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        stage=Path(tmp)/'vm'
        stage.mkdir()
        with zipfile.ZipFile(archive) as src:
            for name in FILES:
                found=[m for m in src.infolist() if m.filename.endswith('.app/guest/'+name)]
                if len(found)!=1 or not 0<found[0].file_size<384<<20:
                    raise ValueError('上游包缺少运行组件 '+name)
                (stage/name).write_bytes(src.read(found[0]))
        (stage/'source-revision').write_text(SOURCE)
        stage.rename(dest)


def initrd(assets,device,trust=None):
    # A combined update may retain the existing phone guest while upgrading
    # the PC mount driver. Standard source builds use a shared guest.
    pc=assets/'guest-pc'
    files=pc if device=='pc' and pc.is_dir() else assets/'guest'
    if (files/'source-revision').read_text().strip()!=SOURCE:
        raise ValueError('Linux 启动组件版本不符')
    records=[(d,0o40755,b'') for d in ('dev','proc','sys')]
    records.append(('init',0o100755,(files/'host').read_bytes()))
    tuned_msh=files/'msh'
    if tuned_msh.is_file():
        records.append(('msh',0o100755,tuned_msh.read_bytes()))
    if trust:
        records.append(('sideload',0o100644,trust))
    return gzip.compress(cpio(records),mtime=0)


def own_trust(base):
    """This Mac's entry for the trusted publishers, or None without a key."""
    try:
        return hapsign.trust(hapsign.keys(Path(base).parent.parent/'sign'))
    except (OSError,ValueError) as exc:
        print('Packages cannot be signed:',exc,flush=True)
        return None


def make_disk(template,path):
    if path.is_symlink():
        raise ValueError('数据盘不能是链接')
    if path.exists():
        if not path.is_file() or path.stat().st_size<1<<30:
            raise ValueError('数据盘不完整，原文件已保留')
        return
    unpacker=zlib.decompressobj(-15)
    raw=unpacker.decompress(template.read_bytes(),128<<20)
    if not unpacker.eof or len(raw)<16:
        raise ValueError('数据盘模板解压失败')
    magic,version,size=struct.unpack_from('<4sIQ',raw)
    if magic!=b'DMSP' or version!=1 or not 1<<30<=size<=128<<30:
        raise ValueError('数据盘模板格式错误')
    with tempfile.TemporaryDirectory(dir=path.parent) as tmp:
        disk=Path(tmp)/'init.img'
        with disk.open('xb') as f:
            f.truncate(size)
            i=16
            end=0
            while i<len(raw):
                offset,count=struct.unpack_from('<QQ',raw,i)
                i+=16
                if offset<end or offset+count>size or i+count>len(raw):
                    raise ValueError('无效的稀疏数据范围')
                f.seek(offset)
                f.write(raw[i:i+count])
                i+=count
                end=offset+count
            f.flush()
            os.fsync(f.fileno())
        os.link(disk,path)


def native_mode(value):
    """The Mac screen's own pixels, so that nothing is stretched, or None.

    The value is the size in points and the pixels per point: 1728x1084@2.
    """
    match=re.fullmatch(r'(\d{3,5})x(\d{3,5})@([1-4])',value)
    if not match:
        return None
    w,h,density=map(int,match.groups())
    # Keep a 5K or 6K screen within what the display can carry at full rate.
    scale=min(density,(NATIVE_PIXELS/(w*h))**0.5)
    width=max(320,round(w*scale/16)*16)
    height=max(320,round(width*h/w/2)*2)
    # 160 dots per inch is one pixel per point, so controls keep a Mac's size.
    return width,height,max(100,min(640,round(160*width/w)))


def desktop_mode(value,quality="balanced"):
    # Use the active screen's logical aspect ratio. Limit software GPU load.
    try:
        w,h=map(int,value.partition('@')[0].split('x'))
    except ValueError:
        return DISPLAY['pc']
    if not (320<=w<=16384 and 320<=h<=16384):
        return DISPLAY['pc']
    limit,high,pixels={"lite":(1440,720,1000000),"balanced":(1600,1000,1600000),
                       "sharp":(2560,1600,4100000)}.get(quality,(1600,1000,1600000))
    scale=min(limit/w,high/h,(pixels/(w*h))**0.5)
    width,height=(max(320,round(n*scale/2)*2) for n in (w,h))
    # Avoid unaligned widths such as 1146 on the MacBook Air.
    width=max(320,round(width/16)*16)
    if abs((width/height)/(w/h)-1)>0.003:
        height=max(320,round(width*h/w/2)*2)
    return width,height,max(100,min(280,round(height/6)))


def display_for(device,gpu=None):
    if device=='pc':
        # Software rendering cannot fill this many pixels.
        if gpu and os.getenv('MACMONY_QUALITY')=='native':
            mode=native_mode(os.getenv('MACMONY_DESKTOP',''))
            if mode:
                return mode
        return desktop_mode(os.getenv('MACMONY_DESKTOP',''),os.getenv('MACMONY_QUALITY','balanced'))
    if device=='phone' and os.getenv('MACMONY_LITE')=='1':
        return 480,1080,213
    return DISPLAY[device]


def find_qemu(assets):
    """The bundled QEMU, or None when this Mac cannot run it."""
    qemu=Path(assets)/'gpu/bin/qemu-system-aarch64'
    try:
        subprocess.run([qemu,'--version'],capture_output=True,timeout=20,check=True)
    except (OSError,subprocess.SubprocessError):
        return None
    return qemu


def find_gpu(qemu):
    """The GPU's row alignment, or None to draw in software.

    See vm/gpu/probe.c. Anything unexpected means drawing in software.
    """
    if os.getenv('MACMONY_GPU','1')=='0':
        return None
    try:
        if not qemu:raise OSError('QEMU')
        root=qemu.parent.parent
        found=subprocess.run([root/'bin/probe',root/'lib/libMoltenVK.dylib'],
                             capture_output=True,text=True,timeout=20,check=True).stdout.splitlines()
        name,rows=found
        if not re.fullmatch(r'[0-9]{1,4}(,[0-9]{1,4}){4}',rows):
            raise ValueError(rows)
    except (OSError,ValueError,subprocess.SubprocessError) as exc:
        print('GPU 加速不可用，改用软件渲染：',exc,flush=True)
        return None
    print('GPU 加速 · '+name,flush=True)
    return rows


def refresh_rate(gpu):
    """The Mac screen's, up to 120 Hz. Software rendering cannot keep up."""
    value=os.getenv('MACMONY_HZ','60')
    return max(60,min(120,int(value))) if gpu and value.isdecimal() else 60


def qemu_env(base):
    """Environment for the bundled QEMU/MoltenVK process."""
    env=os.environ.copy()
    env.setdefault('MVK_CONFIG_SHOULD_MAXIMIZE_CONCURRENT_COMPILATION','1')
    cache=Path(base)/'vk_pipeline_cache.bin'
    cache.parent.mkdir(parents=True,exist_ok=True)
    env.setdefault('MACMONY_VK_PIPELINE_CACHE',str(cache))
    return env


def mac_battery():
    """The Mac's charge in percent and its state as the guest's kernel numbers it:
    1 charging, 2 discharging, 3 plugged in without charging, 4 full. A Mac without
    a battery counts as full."""
    try:
        text=subprocess.run(['/usr/bin/pmset','-g','batt'],capture_output=True,text=True,timeout=5).stdout
    except (OSError,subprocess.SubprocessError):return 100,4
    found=re.search(r'InternalBattery.*?(\d+)%;([^;]*)',text)
    if not found:return 100,4
    level=min(100,int(found[1]))
    state=found[2].strip()
    if state=='discharging':return level,2
    if state in ('charging','finishing charge'):return level,1
    return level,4 if state=='charged' else 3


def command(base, runtime, work, memory, cores, online=False, bundled=None, gpu=None, *, kernel=None):
    width,height,dpi=display_for(base.name,gpu)
    if memory not in (3072,4096,6144,8192,12288,16384) or cores not in (2,4,6,8):
        raise ValueError('虚拟机配置错误')
    zone=Path('/etc/localtime').resolve().as_posix().partition('/zoneinfo/')[2]
    if not zone or not all(ch.isalnum() or ch in '/_+.-' for ch in zone):
        zone='UTC'
    level,charging=mac_battery()
    settings={'w':width,'h':height,'dpi':dpi,'hz':refresh_rate(gpu),'apps':'all','glass':0,
              'device.model':'HBN-AL10' if base.name=='phone' else 'HAD-W24',
              'battery':level,'charging':charging,'slow':1,'anim':0,'zone':zone}
    qemu=[bundled,'-L',bundled.parent.parent/'share/qemu'] if bundled else ['qemu-system-aarch64']
    card=f'virtio-gpu-pci,xres={width},yres={height}'
    para=['persist.sys.arkui.vsyncdelay.enable=false',
          'persist.sys.graphic.shader.highfreq.cachesize=500',
          'persist.graphic.profiler.renderservice.rdo.enable=false']
    if gpu:
        # The guest installs its Venus driver when it is told the row alignment.
        settings.update(rows=gpu,glass=1,anim=1)
        card=f'virtio-gpu-venus-pci,xres={width},yres={height},hostmem=4G'
        if base.name=='pc' and settings['hz']>60:
            # HarmonyOS keeps most of the desktop at 60 to save power. This is
            # its own choice "120" in the display settings, as the default.
            para.insert(0,'persist.rosen.sethgmrefreshratemode.enabled=2')
    else:
        # Avoid stalls in the default software Vulkan buffer queue.
        para.insert(0,'persist.rosen.disableddgr.enabled=1')
    settings['para']=';'.join(para)
    kernel_path=Path(kernel) if kernel and Path(kernel).is_file() else runtime/'kernel'
    args=[*qemu,'-no-user-config','-nodefaults','-no-reboot',
          '-machine','virt,accel=hvf,gic-version=3','-cpu','host','-m',str(memory),
          '-smp',str(cores),'-kernel',kernel_path,'-initrd',work/'initrd',
          '-serial','stdio','-display','none','-monitor','none']
    if not bundled:
        args.extend(['-vnc',f'unix:{work}/display.sock'])
    # The guest's kernel otherwise expects a TLB that empties on every ASID
    # change, as QEMU's own CPU has it. A real CPU keeps its entries, and
    # programs crash on the stale ones.
    # The compatibility layer sends all files of a Binder message before
    # the receiver may read any. With room for only 10, the default, the
    # desktop's many layers block both sides and the screen stays black.
    args.extend(['-append','console=ttyAMA0 panic=-1 loglevel=5 tlb_keeps sysctl.net.unix.max_dgram_qlen=2400 '+' '.join(
        f'drmy.{k}={v}' for k,v in settings.items())])
    if bundled:
        args.extend(['-object','iothread,id=io0'])
    disks={n:base/(n+'.img') for n in DISKS}
    disks['guest']=runtime/'guest.erofs'
    disks['data']=base/'compat-data.img'
    for name,path in disks.items():
        if not path.is_file():raise FileNotFoundError('缺少分区 '+name)
        mode='discard=unmap,cache=writeback' if name=='data' else 'readonly=on'
        spec=f'if=none,format=raw,id={name},{mode},file='+str(path).replace(',',',,')
        blk=f'virtio-blk-pci,drive={name},serial={name}'+(',iothread=io0' if bundled else '')
        args.extend(['-drive',spec,'-device',blk])
    args.extend(['-device',card])
    if bundled:
        # Homebrew's QEMU has only VNC, at 30 frames a second.
        args.extend(['-device',f'shm-display,path={work}/frames'])
    args.extend(['-netdev','user,id=nic,restrict='+('off' if online else 'on'),'-device','virtio-net-pci,netdev=nic,romfile=',
                 '-device','virtio-rng-pci','-device','virtio-serial-pci'])
    # hap only takes packages to install, see vm/guest/sideload.py, and clip only text
    # for the clipboard, see vm/guest/clip.py.
    for name in ('ctl','snd','inp','hap','clip'):
        args.extend(['-chardev',f'socket,path={work}/{name},server=on,wait=off,id={name}','-device',
                     f'virtserialport,chardev={name},name=moe.n4tsu.droidmony.{name}'])
    return args


def keep_shape(raw,work):
    """Store a pointer image that HarmonyOS sent, for the app to draw."""
    try:
        _,number,data=raw.split()
        number=int(number)
        image=base64.b64decode(data,validate=True)
    except ValueError:return None,None
    if not 0<=number<64 or len(image)>1<<18 or b'<svg' not in image:return None,None
    path=work/f'pointer-{number}.svg'
    path.write_bytes(image)
    return number,path


def gesture(line,width,height):
    """Encode an allowlisted Macmony event, yielding (guest message, delay)."""
    if line.startswith('mouse '):
        parts=line.split()
        if len(parts)==4:
            kind,x,y=map(int,parts[1:])
            # Move by pixels, a button, scroll by 1/120 clicks, move to a pixel.
            if ((kind==0 and max(abs(x),abs(y))<=8192) or
                (kind==1 and x in (0,1,2) and y in (0,1)) or
                (kind==2 and max(abs(x),abs(y))<=2400) or
                (kind==3 and 0<=x<=width and 0<=y<=height)):
                yield f'M {kind} {x} {y}',0
        return
    keys={'power':116,'volumeUp':115,'volumeDown':114,'back':158}
    if line in keys:
        yield f'K {keys[line]} 1',.16
        yield f'K {keys[line]} 0',.04
        return
    if line=='lift':
        yield 'U 0',0
        return
    if line.startswith('point '):
        _,xs,ys=line.split()
        x,y=int(xs),int(ys)
        if 0<=x<=32767 and 0<=y<=32767:
            yield f'T 0 {x*(width-1)//32767} {y*(height-1)//32767}',0
        return
    if line.startswith('light '):
        level=int(line[6:])
        if 1<=level<=255:yield f'L {level}',0
        return
    if line.startswith('volume '):
        _,level,muted=line.split()
        if 0<=int(level)<=100 and muted in ('0','1'):yield f'V {int(level)} {muted}',0
        return
    if line.startswith('key '):
        _,code,state=line.split()
        if 1<=int(code)<=248 and state in ('0','1'):
            yield f'K {int(code)} {state}',0
        return
    holding=line=='recent'
    if line in ('home','recent'):
        line='drag 16384 32650 16384 17800 220'
    parts=line.split()
    if len(parts)==3 and parts[0]=='tap':
        a,b=map(int,parts[1:])
        x,y=a,b
        duration=.13
        n=2
    elif len(parts)==6 and parts[0]=='drag':
        a,b,x,y,t=map(int,parts[1:])
        duration=min(.8,max(.1,t/1000))
        n=max(4,round(duration*120))
    else:return
    if min(a,b,x,y)<0 or max(a,b,x,y)>32767:return
    for i in range(n+1):
        xx=((n-i)*a+i*x)*(width-1)//(32767*n)
        yy=((n-i)*b+i*y)*(height-1)//(32767*n)
        yield f'T 0 {xx} {yy}',(.52 if holding and i==n else duration/n)
    yield 'U 0',.02


def session(base,runtime,assets,*,test_monitor=False):
    base=Path(base).resolve()
    runtime=Path(runtime).resolve()
    os.environ['PATH']='/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin'
    bundled=find_qemu(assets)
    if not bundled and not shutil.which('qemu-system-aarch64'):
        raise RuntimeError('未找到 QEMU，请先安装 Homebrew 的 qemu 软件包')
    ram=int(os.getenv('MACMONY_RAM','4096'))
    cores=int(os.getenv('MACMONY_CPUS','2'))
    with (base/'.vm-lock').open('a+b') as lock,tempfile.TemporaryDirectory(prefix='macmony-',dir='/tmp') as tmp:
        try:
            fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise RuntimeError('该设备已有虚拟机正在运行') from exc
        make_disk(runtime/'data.sparse',base/'compat-data.img')
        work=Path(tmp)
        (work/'initrd').write_bytes(initrd(assets,base.name,own_trust(base)))
        gpu=find_gpu(bundled)
        guest_dir=Path(assets)/'guest-pc' if base.name=='pc' and (Path(assets)/'guest-pc').is_dir() else Path(assets)/'guest'
        tuned_kernel=guest_dir/'kernel'
        if not tuned_kernel.is_file():
            tuned_kernel=Path(assets)/'guest'/'kernel'
        kernel_override=tuned_kernel if tuned_kernel.is_file() else None
        if test_monitor:print('Diagnostic directory',tmp,flush=True)
        print('正在启动 HarmonyOS · 兼容运行时',flush=True)
        with (base/'harmony.log').open('wb') as log:
            env=qemu_env(base)
            def start():
                args=command(base,runtime,work,ram,cores,os.getenv('MACMONY_NETWORK')=='1',bundled,gpu,kernel=kernel_override)
                if test_monitor:args.extend(['-qmp',f'unix:{work}/monitor,server=on,wait=off'])
                # Keep QEMU in the launcher's session so macOS propagates foreground QoS.
                return subprocess.Popen(args,env=env,stdin=subprocess.DEVNULL,stdout=log,stderr=subprocess.STDOUT)
            vm=start()
            stopping=threading.Event()
            previous_term=signal.signal(signal.SIGTERM,lambda *_:stopping.set())
            previous_int=signal.signal(signal.SIGINT,lambda *_:stopping.set())
            needed=('ctl','snd','inp','frames' if bundled else 'display.sock')
            try:
                for _ in range(200):
                    if gpu and vm.poll() is not None and not stopping.is_set():
                        print('GPU 加速启动失败，改用软件渲染',flush=True)
                        gpu=None
                        for name in ('ctl','snd','inp','hap','clip','display.sock','frames','monitor'):(work/name).unlink(missing_ok=True)
                        vm=start()
                    if vm.poll() is not None or stopping.is_set():break
                    if all((work/n).exists() for n in needed):break
                    time.sleep(.05)
                if stopping.is_set():return 0
                if vm.poll() is not None or not (work/'ctl').exists():
                    raise RuntimeError('虚拟机启动失败，请检查设备目录下的 harmony.log')
                with socket.socket(socket.AF_UNIX) as channel:
                    channel.connect(str(work/'ctl'))
                    # The app connects to the display channel it is told about.
                    if bundled:print('@frames '+str(work/'frames'),flush=True)
                    else:print('@screen '+str(work/'display.sock'),flush=True)
                    print('@input '+str(work/'inp'),flush=True)
                    print('@sound '+str(work/'snd'),flush=True)
                    print('@packages '+str(work/'hap'),flush=True)
                    print('@clipboard '+str(work/'clip'),flush=True)
                    send_lock=threading.Lock()
                    def send(data):
                        raw=(data+'\n').encode()
                        with send_lock:
                            channel.sendall(raw)
                    width,height,_=display_for(base.name,gpu)
                    delayed=queue.Queue(maxsize=32)
                    def run_delayed():
                        while not stopping.is_set():
                            steps=delayed.get()
                            if steps is None:return
                            for payload,delay in steps:
                                if stopping.is_set():return
                                try:send(payload)
                                except OSError:return
                                if delay and stopping.wait(delay):return
                    def inputs():
                        try:
                            pending=b''
                            while not stopping.is_set():
                                data=os.read(0,512)
                                if not data:
                                    if not test_monitor:stopping.set()
                                    return
                                lines=(pending+data).split(b'\n')
                                pending=lines.pop()
                                if len(pending)>64:return
                                for line in lines:
                                    if not line:continue
                                    steps=list(gesture(line.decode('ascii'),width,height))
                                    if not steps:continue
                                    if len(steps)==1 and not steps[0][1]:
                                        send(steps[0][0])
                                    else:
                                        try:delayed.put_nowait(steps)
                                        except queue.Full:pass
                        except (OSError,ValueError):return
                    started=threading.Event()
                    greeted=threading.Event()
                    def events():
                        with channel.makefile('rb') as stream:
                            for raw in stream:
                                if raw.startswith(b'film'):continue
                                if raw.startswith(b'shape '):
                                    number,path=keep_shape(raw,work)
                                    if path:print(f'@shape {number} {path}',flush=True)
                                    continue
                                line=raw[:512].decode(errors='replace').strip()
                                if line.startswith(('pointer ready','cursor ','state ','error ','apps ','again ','frames ','asleep ','light ','volume ','reveal','hello ')):
                                    print('@guest '+line,flush=True)
                                if line=='state running':
                                    started.set()
                                    if base.name=='pc':send('M 0 1 0')
                                if line.startswith('hello '):
                                    send('N '+str(int(time.time()*1000)))
                                    print('@controls ready',flush=True)
                                    greeted.set()
                    def battery():
                        told=None
                        while not stopping.is_set():
                            # The guest listens once it has said hello.
                            if greeted.wait(1):
                                now=mac_battery()
                                if now!=told:
                                    try:send('B %d %d'%now)
                                    except OSError:return
                                    told=now
                                stopping.wait(5)
                    for job in (events,run_delayed,inputs,battery):threading.Thread(target=job,daemon=True).start()
                    deadline=time.monotonic()+150
                    while vm.poll() is None and not stopping.wait(1):
                        if deadline and time.monotonic()>deadline and not started.is_set():
                            print('@guest stalled',flush=True)
                            deadline=None
                    if stopping.is_set() and vm.poll() is None:
                        try:
                            send('OFF')
                            vm.wait(15)
                        except (OSError,subprocess.TimeoutExpired):pass
            finally:
                stopping.set()
                signal.signal(signal.SIGTERM,previous_term)
                signal.signal(signal.SIGINT,previous_int)
                if vm.poll() is None:
                    vm.terminate()
                    try:vm.wait(5)
                    except subprocess.TimeoutExpired:
                        vm.kill()
                        vm.wait()
        return 0 if stopping.is_set() else vm.returncode


def ensure_runtime(home):
    """Install a versioned external guest alongside, not inside, device data."""
    root=home/'runtimes'
    root.mkdir(exist_ok=True,parents=True)
    dest=root/f'iDroidmony-{VERSION}-mm1'
    with (root/'.lock').open('a+b') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        if not dest.exists():
            print('正在获取 iDroidmony 的 Linux 运行组件（约 81 MB）…',flush=True)
            archive=root/f'iDroidmony-{VERSION}.ipa'
            subprocess.run(['/usr/bin/curl','-q','-fsSL','--proto','=https','--proto-redir','=https',
                            '--connect-timeout','20','--retry','3','--max-filesize','81449692',
                            '-o',archive,URL],check=True)
            install(archive,dest)
            archive.unlink()
        if (dest/'source-revision').read_text().strip()!=SOURCE:
            raise RuntimeError('运行组件版本不符')
        for name,expected in FILES.items():
            component=dest/name
            if (not component.is_file() or component.stat().st_size>384<<20
                or hashlib.sha256(component.read_bytes()).hexdigest()!=expected):
                raise ValueError('运行组件校验失败，请移走 runtimes 内对应的运行目录后重试')
        return dest
