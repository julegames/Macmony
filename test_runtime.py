import subprocess
import sys
import unittest


def invoke(*args):
    return subprocess.run([sys.executable, 'macmony.py', *args], capture_output=True, text=True)


class RuntimeTests(unittest.TestCase):
    def test_argv(self):
        result = invoke('--trace', 'build/hello', '', '鸿蒙', '--flag')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, 'build/hello\n\n鸿蒙\n--flag\n')
        self.assertIn('svc 93(', result.stderr)

    def test_dynamic(self):
        result = invoke('--inspect', 'build/dynamic')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('/lib/ld-musl-aarch64.so.1', result.stdout)
        self.assertIn('--root', invoke('build/dynamic').stderr)

    def test_invalid(self):
        result = invoke('hello.S')
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('Traceback', result.stderr)

    def test_interpreter(self):
        result = invoke('--root', 'build/root', 'build/dynamic', '装载成功')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, 'build/dynamic\n装载成功\n')


class FirmwareTests(unittest.TestCase):
    def test_checksum(self):
        import firmware
        import tempfile
        import io
        from pathlib import Path
        with tempfile.TemporaryDirectory() as d:
            target = Path(d)
            row = ('system', 3, 3, firmware.hashlib.sha256(b'abc').digest())
            firmware.extract(io.BytesIO(b'bc'), b'123a', [row], target)
            with self.assertRaises(ValueError):
                firmware.extract(io.BytesIO(b'bd'), b'123a', [row], target)
            self.assertEqual((target/'system.img').read_bytes(), b'abc')

    def test_partition_offsets(self):
        import firmware
        import struct
        row = struct.pack('<HH32s15xQ32s', 5, 87, b'/system', 100, b'a'*32)
        self.assertEqual(list(firmware.partitions(row, 200)), [('system',100,100,b'a'*32)])
        with self.assertRaises(ValueError):
            list(firmware.partitions(row, 101))

    def test_guest_root(self):
        import tempfile
        from pathlib import Path
        import unicorn as uc
        from guest import Guest
        cpu = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
        cpu.mem_map(0x1000,4096)
        with tempfile.TemporaryDirectory() as d:
            base = Path(d).resolve()
            root = base/'root'
            root.mkdir()
            (base/'outside').write_bytes(b'private')
            (root/'link').symlink_to(base/'outside')
            (root/'inside').write_bytes(b'guest')
            guest = Guest(root)
            for name in [b'/../outside', b'/link']:
                cpu.mem_write(0x1000, name+b'\0')
                self.assertLess(guest.call(cpu,56,0,0x1000,0), 0)
            cpu.mem_write(0x1000, b'/inside\0')
            self.assertEqual(guest.call(cpu,56,0,0x1000,2), -13)
            fd = guest.call(cpu,56,0,0x1000,0)
            self.assertEqual(guest.call(cpu,63,fd,0x1000,5),5)
            self.assertEqual(cpu.mem_read(0x1000,5),b'guest')
            guest.close()

class StartupTests(unittest.TestCase):
    def test_sparse_shadow_move(self):
        from guest import Guest
        import unicorn as uc
        from unicorn import arm64_const as reg
        cpu = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
        g = Guest(None)
        cpu.reg_write(reg.UC_ARM64_REG_X3, 0x22)
        addr = g.call(cpu,222,0,2**31,0)
        self.assertGreater(addr,0)
        self.assertEqual(list(cpu.mem_regions()),[])
        self.assertEqual(g.call(cpu,226,addr,4096,1),0)
        src = g.call(cpu,222,0,4096,3)
        cpu.mem_write(src,b'page')
        cpu.reg_write(reg.UC_ARM64_REG_X3,3)
        cpu.reg_write(reg.UC_ARM64_REG_X4,addr)
        self.assertEqual(g.call(cpu,216,src,4096,4096),addr)
        self.assertEqual(cpu.mem_read(addr,4),b'page')
        with self.assertRaises(uc.UcError):
            cpu.mem_read(src,1)

    def test_resume(self):
        from unittest.mock import patch
        from pathlib import Path
        from tempfile import TemporaryDirectory
        import download
        import zipfile
        import io
        import os
        payload = io.BytesIO()
        with zipfile.ZipFile(payload,'w') as z:
            z.writestr('test',b'abcdef')
        raw = payload.getvalue()
        def fetch(args,check):
            lo,hi = map(int,args[-2].split('-'))
            self.assertEqual(lo,5)
            Path(args[args.index('-D')+1]).write_text(f'Content-Range: bytes {lo}-{hi}/{len(raw)}\n')
            Path(args[args.index('-o')+1]).write_bytes(raw[lo:hi+1])
        with TemporaryDirectory() as temp, patch.object(download,'Remote') as remote, patch.object(download.subprocess,'run',fetch):
            old = Path.cwd()
            try:
                os.chdir(temp)
                remote.return_value.size = len(raw)
                folder = Path('devices/phone/downloads')
                folder.mkdir(parents=True)
                (folder/f'{len(raw)}.partial').write_bytes(raw[:5])
                import fcntl
                with (folder/'.lock').open('a+b') as lock:
                    fcntl.flock(lock,fcntl.LOCK_EX)
                    with self.assertRaisesRegex(RuntimeError,'正在下载'):
                        download.download('phone')
                self.assertEqual(download.download('phone').read_bytes(), raw)
            finally:
                os.chdir(old)

class LinuxVMTests(unittest.TestCase):
    def test_newc_overlay(self):
        import linuxvm
        import gzip
        from recovery import entries
        from pathlib import Path
        cpio = linuxvm.cpio([('etc',0o40755,b''),('etc/one',0o100644,b'123'),('two',0o100755,b'ab')])
        self.assertEqual(list(entries(gzip.compress(cpio))), [(Path('etc/one'),b'123'), (Path('two'),b'ab')])

    def test_linux_image(self):
        import linuxvm
        import struct
        from pathlib import Path
        from tempfile import TemporaryDirectory
        with TemporaryDirectory() as tmp:
            kernel = Path(tmp)/'Image'
            stub = Path(tmp)/'stub'
            kernel.write_bytes(bytes(64))
            stub.write_bytes(bytes(128))
            with self.assertRaises(ValueError):
                linuxvm.boot_image(kernel,stub,720,1280)
            original = bytes(56)+b'ARM\x64'+bytes(4)
            kernel.write_bytes(original)
            combined = linuxvm.boot_image(kernel,stub,720,1280)
            self.assertEqual(combined[2<<20:], original)
            self.assertEqual(struct.unpack_from('>III',combined,116),(720,1280,2880))
            self.assertEqual(struct.unpack_from('<Q',combined,16)[0],len(combined))

class TransferRateTests(unittest.TestCase):
    def test_resume_and_idle(self):
        from download import TransferMeter
        from tempfile import TemporaryDirectory
        from pathlib import Path
        m = TransferMeter(2000, 6000)
        t = m.history[0][0]
        with TemporaryDirectory() as tmp:
            segment = Path(tmp)/'data'
            segment.write_bytes(bytes(1000))
            m.active[2000]=segment
            self.assertEqual(m.sample(t+2),(3000,500))
            m.done += 1000
            m.active.clear()
            self.assertEqual(m.sample(t+4),(3000,250))
            self.assertEqual(m.sample(t+16),(3000,0))


class ButtonTests(unittest.TestCase):
    def test_recovery_actions(self):
        from unittest.mock import patch
        import controls
        with patch.object(controls,'exchange') as sent,patch.object(controls.time,'sleep'):
            for name,key in [('volumeDown','volumedown'),('volumeUp','volumeup'),('power','power')]:
                controls.dispatch(None,name,True)
                sent.assert_called_with(None,'send-key',{'keys':[{'type':'qcode','data':key}],'hold-time':180})
            for name in ('home','recent','quit','reset','tap -1 10','tap 10 32768'):
                with self.assertRaises(ValueError):
                    controls.dispatch(None,name,True)
            self.assertEqual(sent.call_count,3)
            controls.dispatch(None,'tap 32767 0',True)
            self.assertEqual(sent.call_count,6)
            self.assertEqual(sent.call_args.args[2]['events'][0]['data']['down'],False)

    def test_normal_keys(self):
        from unittest.mock import patch
        import controls
        with patch.object(controls,'exchange') as sent,patch.object(controls.time,'sleep'):
            for name,keys in [('recent',['alt','tab']),('home',['ac_home']),('back',['ac_back'])]:
                controls.dispatch(None,name,False)
                self.assertEqual([k['data'] for k in sent.call_args.args[2]['keys']],keys)

    def test_guest_rejects_invalid_memory(self):
        from unittest.mock import patch
        from pathlib import Path
        import os
        import linuxvm
        with patch.dict(os.environ,{'MACMONY_RAM':'256'}), patch('shutil.which',return_value='/test'):
            with self.assertRaisesRegex(ValueError,'配置'):
                linuxvm.launch(Path('phone'),Path('.'),Path(__file__))

    def test_vm_lock(self):
        import linuxvm, fcntl
        from pathlib import Path
        from tempfile import TemporaryDirectory
        with TemporaryDirectory() as root:
            with (Path(root)/'.vm-lock').open('a+b') as lock:
                fcntl.flock(lock,fcntl.LOCK_EX)
                with self.assertRaisesRegex(RuntimeError,'已有虚拟机'):
                    linuxvm.run(root,'.',__file__)


class HuaweiGuestTests(unittest.TestCase):
    def test_sparse_disk_atomicity(self):
        import struct, zlib, tempfile
        from pathlib import Path
        from harmony_guest import make_disk
        with tempfile.TemporaryDirectory() as tmp:
            disk=Path(tmp)/'disk'
            template=Path(tmp)/'sparse'
            header=struct.pack('<4sIQ',b'DMSP',1,2**30)
            data=struct.pack('<QQ',4096,4)+b'test'
            def write(blob):
                c=zlib.compressobj(wbits=-15)
                template.write_bytes(c.compress(blob)+c.flush())
            write(header+data+data)
            with self.assertRaises(ValueError):
                make_disk(template,disk)
            self.assertFalse(disk.exists())
            write(header+data)
            make_disk(template,disk)
            template.unlink()
            make_disk(template,disk)
            with disk.open('rb') as f:
                f.seek(4096)
                self.assertEqual(f.read(4),b'test')

    def test_channel_is_not_a_shell(self):
        from harmony_guest import gesture
        for bad in ('X 1 id','C 1 ls','H','U 3','key 3 1\nH','tap -1 4'):
            try:
                self.assertEqual(list(gesture(bad,720,1620)),[])
            except ValueError:
                pass
        self.assertEqual(list(gesture('point 32767 0',1440,960)),[('T 0 1439 0',0)])
        self.assertEqual(list(gesture('key 30 1',1440,960)),[('K 30 1',0)])
        self.assertEqual(list(gesture('light 128',1440,960)),[('L 128',0)])
        self.assertEqual(list(gesture('volume 40 1',1440,960)),[('V 40 1',0)])
        for bad in ('volume 101 0','volume -1 0','volume 5 2'):self.assertEqual(list(gesture(bad,1440,960)),[])
        for bad in ('light 0','light 256','light -3'):self.assertEqual(list(gesture(bad,1440,960)),[])

    def test_pointer_images(self):
        import base64,tempfile
        from pathlib import Path
        from harmony_guest import keep_shape
        image=b'<svg viewBox="0 0 40 40"></svg>'
        text=base64.b64encode(image)
        with tempfile.TemporaryDirectory() as tmp:
            work=Path(tmp)
            number,path=keep_shape(b'shape 19 '+text+b'\n',work)
            self.assertEqual((number,path.read_bytes()),(19,image))
            for bad in (b'shape 64 '+text,b'shape ../x '+text,b'shape 1 ?',b'shape 1',b'shape 1 '+base64.b64encode(b'text')):
                self.assertEqual(keep_shape(bad,work),(None,None))
            self.assertEqual([p.name for p in work.iterdir()],['pointer-19.svg'])

    def test_only_writable_disk_is_guest_data(self):
        import tempfile
        from pathlib import Path
        from harmony_guest import command,DISKS
        with tempfile.TemporaryDirectory() as tmp:
            base=Path(tmp)/'pc'
            base.mkdir()
            for n in DISKS:
                (base/(n+'.img')).touch()
            (base/'guest.erofs').touch()
            (base/'compat-data.img').touch()
            args=command(base,base,base,4096,4)
            disks=[args[i+1] for i,s in enumerate(args) if s=='-drive']
            self.assertEqual(len(disks),7)
            self.assertEqual(sum('readonly=on' in d for d in disks),6)
            self.assertIn('id=data,',next(d for d in disks if 'readonly=on' not in d))
            self.assertTrue(all('hostfwd' not in str(a) for a in args))

    def test_firmware_profiles(self):
        import tempfile
        from pathlib import Path
        from harmony_guest import command, DISKS
        with tempfile.TemporaryDirectory() as tmp:
            for name,model,size,dpi in (('phone','HBN-AL10','720x1620',320),('pc','HAD-W24','1440x960',160)):
                base=Path(tmp)/name
                base.mkdir()
                for file in [*(n+'.img' for n in DISKS),'guest.erofs','compat-data.img']:
                    (base/file).touch()
                args=command(base,base,base,4096,4)
                config=args[args.index('-append')+1].split()
                self.assertIn('drmy.device.model='+model,config)
                self.assertIn('drmy.dpi='+str(dpi),config)
                self.assertIn('drmy.hz=60',config)
                para=next(c[10:].split(';') for c in config if c.startswith('drmy.para='))
                for prop in ('persist.rosen.disableddgr.enabled=1',
                             'persist.sys.arkui.vsyncdelay.enable=false',
                             'persist.sys.graphic.shader.highfreq.cachesize=500',
                             'persist.graphic.profiler.renderservice.rdo.enable=false'):
                    self.assertIn(prop,para)
                self.assertIn('loglevel=5',config)
                w,h=size.split('x')
                self.assertIn(f'virtio-gpu-pci,xres={w},yres={h}',args)
                self.assertIn('user,id=nic,restrict=on',args)
                self.assertIn('user,id=nic,restrict=off',command(base,base,base,4096,4,True))
                self.assertEqual(args[args.index('-vnc')+1],f'unix:{base}/display.sock')
                for name in ('ctl','snd','inp'):
                    self.assertIn(f'virtserialport,chardev={name},name=moe.n4tsu.droidmony.{name}',args)

    def test_reject_corrupted_runtime(self):
        import tempfile
        from pathlib import Path
        import harmony_guest as h
        with tempfile.TemporaryDirectory() as tmp:
            home=Path(tmp)
            package=home/'invalid.ipa'
            package.write_bytes(b'bad package')
            folder=home/'runtimes'/f'iDroidmony-{h.VERSION}-mm1'
            with self.assertRaisesRegex(ValueError,'SHA-256'):
                h.install(package,folder)
            self.assertFalse(folder.exists())
            folder.mkdir(parents=True)
            (folder/'source-revision').write_text(h.SOURCE)
            (folder/'kernel').write_bytes(b'broken')
            with self.assertRaisesRegex(ValueError,'校验失败'):
                h.ensure_runtime(home)


class DownloadQueueTests(unittest.TestCase):
    def test_ordered_commit(self):
        from download import ordered_ranges
        from threading import Event
        ready=Event()
        def load(n):
            if n==0:
                self.assertTrue(ready.wait(2))
            if n==1:
                ready.set()
            return n
        self.assertEqual(list(ordered_ranges(load,range(23),3)),list(range(23)))

    def test_abort_at_first_bad_range(self):
        from download import ordered_ranges
        def load(n):
            if n==2:
                raise IOError('failed')
            return n
        saved=[]
        with self.assertRaisesRegex(IOError,'failed'):
            for n in ordered_ranges(load,range(10),3):
                saved.append(n)
        self.assertEqual(saved,[0,1])


    def test_lite_phone_keeps_geometry(self):
        import os
        from unittest.mock import patch
        from harmony_guest import display_for, DISPLAY
        with patch.dict(os.environ,{'MACMONY_LITE':'1'}):
            self.assertEqual(display_for('pc'),DISPLAY['pc'])
            w,h,dpi=display_for('phone')
            self.assertEqual((w,h,dpi),(480,1080,213))
            self.assertEqual(w*9,h*4)


class GPUTests(unittest.TestCase):
    def fake(self,root,probe,qemu='exit 0'):
        for name,body in (('probe',probe),('qemu-system-aarch64',qemu)):
            path=root/'gpu/bin'/name
            path.parent.mkdir(parents=True,exist_ok=True)
            path.write_text('#!/bin/sh\n'+body+'\n')
            path.chmod(0o755)

    def test_probe_and_fallback(self):
        import os,tempfile
        from pathlib import Path
        from unittest.mock import patch
        from harmony_guest import find_gpu,find_qemu
        good='echo Apple; echo 16,16,16,64,64'
        with tempfile.TemporaryDirectory() as d,patch('builtins.print'):
            root=Path(d)
            self.assertIsNone(find_qemu(root))
            self.assertIsNone(find_gpu(None))
            self.fake(root,good)
            qemu=find_qemu(root)
            self.assertEqual(qemu,root/'gpu/bin/qemu-system-aarch64')
            self.assertEqual(find_gpu(qemu),'16,16,16,64,64')
            with patch.dict(os.environ,{'MACMONY_GPU':'0'}):self.assertIsNone(find_gpu(qemu))
            for bad in ('exit 1','echo Apple','echo Apple; echo "1 init=/bin/sh"','echo Apple; echo 1,2,3,4','echo a; echo b; echo c'):
                self.fake(root,bad)
                self.assertIsNone(find_gpu(qemu),bad)
            self.fake(root,good,'exit 1')
            self.assertIsNone(find_qemu(root))

    def test_refresh_rate(self):
        import os
        from unittest.mock import patch
        from harmony_guest import refresh_rate
        for value,rate in (('120',120),('60',60),('144',120),('30',60),('-1',60),('fast',60),('',60)):
            with patch.dict(os.environ,{'MACMONY_HZ':value}):
                self.assertEqual(refresh_rate('16,16,16,16,16'),rate)
                self.assertEqual(refresh_rate(None),60)

    def test_battery(self):
        from types import SimpleNamespace
        from unittest.mock import patch
        import harmony_guest
        row=" -InternalBattery-0 (id=1234567)\t%s present: true\n"
        cases={
            "Now drawing from 'Battery Power'\n"+row%'63%; discharging; 4:10 remaining':(63,2),
            "Now drawing from 'AC Power'\n"+row%'27%; charging; 1:32 remaining':(27,1),
            "Now drawing from 'AC Power'\n"+row%'98%; finishing charge; 0:10 remaining':(98,1),
            "Now drawing from 'AC Power'\n"+row%'80%; AC attached; not charging':(80,3),
            "Now drawing from 'AC Power'\n"+row%'100%; charged; 0:00 remaining':(100,4),
            "Now drawing from 'AC Power'\n":(100,4),
        }
        for text,want in cases.items():
            with patch.object(harmony_guest.subprocess,'run',return_value=SimpleNamespace(stdout=text)):
                self.assertEqual(harmony_guest.mac_battery(),want)
        with patch.object(harmony_guest.subprocess,'run',side_effect=OSError):
            self.assertEqual(harmony_guest.mac_battery(),(100,4))

    def test_command(self):
        import os,tempfile
        from pathlib import Path
        from unittest.mock import patch
        from harmony_guest import command,DISKS
        qemu=Path('/x/gpu/bin/qemu-system-aarch64')
        with tempfile.TemporaryDirectory() as d,patch.dict(os.environ,{'MACMONY_HZ':'120'}):
            base=Path(d)/'phone'
            base.mkdir()
            for name in [n+'.img' for n in DISKS]+['compat-data.img','guest.erofs']:(base/name).touch()
            def boot(*how):
                args=[str(a) for a in command(base,base,base,4096,2,False,*how)]
                return args,args[args.index('-append')+1].split()
            def has(args,start):return any(a.startswith(start) for a in args)
            with patch('harmony_guest.mac_battery',return_value=(42,2)):args,kernel=boot()
            self.assertIn('drmy.battery=42',kernel)
            self.assertIn('drmy.charging=2',kernel)
            self.assertEqual(args[0],'qemu-system-aarch64')
            self.assertTrue(has(args,'virtio-gpu-pci,'))
            self.assertFalse(has(args,'shm-display'))
            self.assertIn('-vnc',args)
            self.assertNotIn('iothread,id=io0',args)
            self.assertIn('drmy.anim=0',kernel)
            self.assertIn('drmy.hz=60',kernel)
            self.assertIn('loglevel=5',kernel)
            self.assertFalse(has(kernel,'drmy.rows'))
            self.assertIn('tlb_keeps',kernel)
            self.assertIn('sysctl.net.unix.max_dgram_qlen=2400',kernel)
            args,kernel=boot(qemu)
            self.assertEqual(args[:3],[str(qemu),'-L','/x/gpu/share/qemu'])
            self.assertTrue(has(args,'virtio-gpu-pci,') and has(args,'shm-display,path='))
            self.assertNotIn('-vnc',args)
            self.assertIn('iothread,id=io0',args)
            blk=[a for a in args if a.startswith('virtio-blk-pci,')]
            self.assertEqual(len(blk),7)
            self.assertTrue(all('iothread=io0' in b for b in blk))
            args,kernel=boot(qemu,'16,16,16,16,16')
            self.assertTrue(has(args,'virtio-gpu-venus-pci,') and has(args,'shm-display,path='))
            self.assertNotIn('-vnc',args)
            for word in ('drmy.rows=16,16,16,16,16','drmy.anim=1','drmy.hz=120','tlb_keeps','loglevel=5'):self.assertIn(word,kernel)
            self.assertFalse(any('disableddgr' in k for k in kernel))
            self.assertFalse(any('sethgmrefreshratemode' in k for k in kernel))
            pc=Path(d)/'pc'
            pc.mkdir()
            for f in base.iterdir():(pc/f.name).touch()
            args=[str(a) for a in command(pc,base,base,4096,2,False,qemu,'16,16,16,16,16')]
            pc_kernel=args[args.index('-append')+1].split()
            pc_para=next(k[10:].split(';') for k in pc_kernel if k.startswith('drmy.para='))
            for prop in ('persist.rosen.sethgmrefreshratemode.enabled=2',
                         'persist.sys.arkui.vsyncdelay.enable=false',
                         'persist.sys.graphic.shader.highfreq.cachesize=500',
                         'persist.graphic.profiler.renderservice.rdo.enable=false'):
                self.assertIn(prop,pc_para)

    def test_qemu_env_and_overrides(self):
        import inspect,os,tempfile
        from pathlib import Path
        from unittest.mock import patch
        import harmony_guest as h
        from recovery import entries
        with tempfile.TemporaryDirectory() as d:
            root=Path(d)
            base=root/'pc'
            base.mkdir()
            for name in [n+'.img' for n in h.DISKS]+['compat-data.img','guest.erofs']:(base/name).touch()
            with patch.dict(os.environ,{},clear=True):
                env=h.qemu_env(base)
                self.assertEqual(env['MVK_CONFIG_SHOULD_MAXIMIZE_CONCURRENT_COMPILATION'],'1')
                self.assertEqual(env['MACMONY_VK_PIPELINE_CACHE'],str(base/'vk_pipeline_cache.bin'))
            with patch.dict(os.environ,{'MACMONY_VK_PIPELINE_CACHE':'/custom/cache'},clear=True):
                self.assertEqual(h.qemu_env(base)['MACMONY_VK_PIPELINE_CACHE'],'/custom/cache')
            custom=root/'tuned-kernel'
            args_missing=h.command(base,base,base,4096,2,kernel=custom)
            self.assertEqual(args_missing[args_missing.index('-kernel')+1],base/'kernel')
            custom.write_bytes(b'k')
            args_custom=h.command(base,base,base,4096,2,kernel=custom)
            self.assertEqual(args_custom[args_custom.index('-kernel')+1],custom)
            assets=root/'assets'
            guest=assets/'guest'
            guest.mkdir(parents=True)
            (guest/'source-revision').write_text(h.SOURCE)
            (guest/'host').write_bytes(b'HOST')
            self.assertEqual(dict(entries(h.initrd(assets,'pc'))),{Path('init'):b'HOST'})
            (guest/'msh').write_bytes(b'MSH')
            self.assertEqual(dict(entries(h.initrd(assets,'pc'))),{Path('init'):b'HOST',Path('msh'):b'MSH'})
            self.assertNotIn('start_new_session=True',inspect.getsource(h.session))


class DesktopModeTests(unittest.TestCase):
    def test_desktop_geometry(self):
        from harmony_guest import desktop_mode, DISPLAY
        for raw in ('','0x0','-50x720','not a mode','12x12x12','99999x400'):
            self.assertEqual(desktop_mode(raw),DISPLAY['pc'])
        for w,h in [(1470,923),(1440,900),(1920,1080),(2560,1080),(3840,2160),(1200,1920),(1440,960)]:
            x,y,dpi=desktop_mode(f'{w}x{h}')
            self.assertLess(abs((x/y)/(w/h)-1),0.004)
            self.assertLessEqual(x,1920)
            self.assertLessEqual(y,1200)
            self.assertEqual((x%16,y%2),(0,0))
            self.assertTrue(100<=dpi<=280)

    def test_native_desktop(self):
        import os
        from unittest.mock import patch
        from harmony_guest import native_mode, display_for, NATIVE_PIXELS
        self.assertEqual(native_mode('1728x1084@2'),(3456,2168,320))
        self.assertEqual(native_mode('1920x1080@1'),(1920,1080,160))
        for raw in ('','1728x1084','1728x1084@9','0x0@2'):
            self.assertIsNone(native_mode(raw))
        width,height,dpi=native_mode('3200x1800@2')
        self.assertLess(width*height,NATIVE_PIXELS*1.01)
        self.assertLess(abs(width/height-16/9),0.01)
        with patch.dict(os.environ,{'MACMONY_QUALITY':'native','MACMONY_DESKTOP':'1728x1084@2'}):
            self.assertEqual(display_for('pc',True),(3456,2168,320))
            # Software rendering could not keep up with that many pixels.
            self.assertLessEqual(display_for('pc',False)[0],1600)

    def test_modes_and_mouse(self):
        from harmony_guest import desktop_mode, gesture
        modes=[desktop_mode('1470x923',m) for m in ('lite','balanced','sharp')]
        self.assertLess(modes[0][0],modes[1][0])
        self.assertLess(modes[1][0],modes[2][0])
        for line in ['mouse 0 9 -5','mouse 1 0 1','mouse 1 0 0','mouse 2 -120 0','mouse 2 0 7','mouse 3 1920 0']:
            self.assertEqual(list(gesture(line,1920,1200)),[('M '+line[6:],0)])
        for line in ['mouse 0 9000 1','mouse 1 3 1','mouse 2 2401 0','mouse 3 1921 1','mouse 3 -1 1','mouse 4 1 1']:
            self.assertFalse(list(gesture(line,1920,1200)))
