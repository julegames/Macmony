"""Private CLI for Macmony.app. The working directory is Application Support."""
import sys
import tempfile
from pathlib import Path
import firmware
import recovery
import macmony


def main():
    action, device, *args = sys.argv[1:]
    if device not in firmware.DEVICES:
        raise ValueError('未知设备')
    base = Path('devices') / device
    root = base / 'recovery'
    if action in ('install','boot','preview'):
        import shutil
        import linuxvm
        from download import download
        assets = Path(args[0]).resolve()
        base.mkdir(parents=True, exist_ok=True)
        if action == 'install':
            if shutil.disk_usage(base).free < (34 if device=='pc' else 19)*10**9:
                raise OSError('安装所需空间不足')
            package = Path(args[1]) if len(args)>1 else download(device)
            print('正在验证完整更新包', flush=True)
            sys.argv = ['firmware',device,'--extract','--zip',str(package)]
            firmware.main()
            (base/'installed').write_text('raw-v2')
        if action=='preview':
            return linuxvm.run(base,assets,Path('kernel/Image'),recovery=True)
        import harmony_guest
        runtime=harmony_guest.ensure_runtime(Path.cwd())
        return harmony_guest.session(base,runtime,assets)
    if action == 'package':
        import sideload
        return sideload.main(device,args[0],args[1:])
    if action == 'probe':
        assets = Path(args[0]).resolve()
        paths = ':'.join('/'+str(p.relative_to(root)) for p in (root/'lib64').rglob('*') if p.is_dir())
        print('正在启动 init · PID 1',flush=True)
        sys.argv = ['macmony','--pid1','--root',str(root),'--libpath','/lib64:'+paths,str(assets/'msh'),'/','/bin/init','init']
        return macmony.main() or 75
    if action == 'prepare':
        if root.exists():
            raise ValueError('恢复目录已存在')
        print('读取固件，核对机型和分区表…', flush=True)
        image = base / ('updater_ramdisk.img' if device == 'phone' else 'updater_ramdisk_a.img')
        if not image.is_file():
            sys.argv = ['firmware', device, '--recovery'] + (['--zip', args[0]] if args else [])
            firmware.main()
        with tempfile.TemporaryDirectory(dir=base) as tmp:
            stage = Path(tmp)/'recovery'
            for name, data in recovery.entries(image.read_bytes()):
                target = stage/name
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(data)
            if not all((stage/p).is_file() for p in ('bin/sh','lib/ld-musl-aarch64.so.1')):
                raise ValueError('缺少 Shell 或动态链接器')
            stage.rename(root)
        print('恢复环境准备完成')
        return 0
    if action != 'run':
        raise ValueError(action)
    msh, command = args
    libs = [root/'lib64', *((root/'lib64').rglob('*'))]
    paths = ':'.join('/'+str(p.relative_to(root)) for p in libs if p.is_dir())
    sys.argv = ['macmony','--root',str(root),'--libpath',paths,msh,'/','/bin/sh','sh','-c',command]
    return macmony.main()


if __name__ == '__main__':
    try:
        sys.exit(main())
    except Exception as exc:
        sys.exit(f'Macmony: {exc}')
