import io
import json
import socket
import struct
import subprocess
import tempfile
import threading
import unittest
import zipfile
from pathlib import Path
from unittest import mock

import hapsign
import sideload


def package(path, bundle='com.example.app', devices=('2in1',), permissions=()):
    info = {'app': {'bundleName': bundle}, 'module': {
        'name': 'entry', 'deviceTypes': list(devices), 'requestPermissions': [{'name': p} for p in permissions]}}
    with zipfile.ZipFile(path, 'w') as z:
        z.writestr('module.json', json.dumps(info), zipfile.ZIP_DEFLATED)
        z.writestr('ets/modules.abc', bytes(range(256)) * 40)
        z.writestr('libs/arm64-v8a/libentry.so', b'\x7fELF' + b'x' * 9000)
        z.writestr('resources.index', b'index' * 7)
    return path


class SigningTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.folder = tempfile.TemporaryDirectory()
        cls.base = Path(cls.folder.name)
        cls.key = hapsign.keys(cls.base / 'sign')

    @classmethod
    def tearDownClass(cls):
        cls.folder.cleanup()

    def signed(self, **about):
        source = package(self.base / 'in.hap', **about)
        target = self.base / 'out.hap'
        hapsign.sign_package(source, target, self.key)
        return source, target

    def test_key_is_private_and_kept(self):
        self.assertEqual(self.key.key.stat().st_mode & 0o777, 0o600)
        self.assertEqual(hapsign.keys(self.base / 'sign').leaf, self.key.leaf)
        # The root's private half is gone.
        self.assertEqual(sorted(p.name for p in (self.base / 'sign').iterdir()),
                         ['app.der', 'app.pem', 'root.der', 'serial'])

    def test_chain(self):
        for name, der in (('root', self.key.root), ('leaf', self.key.leaf)):
            (self.base / name).write_text(hapsign.pem(der))
        done = subprocess.run([hapsign.OPENSSL, 'verify', '-CAfile', self.base / 'root', self.base / 'leaf'],
                              capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)

    def test_contents_survive(self):
        source, target = self.signed()
        with zipfile.ZipFile(source) as a, zipfile.ZipFile(target) as b:
            self.assertIsNone(b.testzip())
            self.assertEqual(sorted(a.namelist()), sorted(b.namelist()))
            for name in a.namelist():
                self.assertEqual(a.read(name), b.read(name))
            for item in b.infolist():
                if item.filename.endswith(('.so', '.abc')):
                    data = target.read_bytes()
                    names, extra = struct.unpack_from('<HH', data, item.header_offset + 26)
                    self.assertEqual((item.header_offset + 30 + names + extra) % 4096, 0)

    def test_signed_twice(self):
        source, target = self.signed(permissions=['ohos.permission.INTERNET'])
        self.assertFalse(hapsign.inspect(source).signed)
        self.assertTrue(hapsign.inspect(target).signed)
        again = self.base / 'again.hap'
        app = hapsign.sign_package(target, again, self.key)
        self.assertEqual(app.permissions, ['ohos.permission.INTERNET'])
        # The old signature is left out, not wrapped.
        self.assertLess(abs(again.stat().st_size - target.stat().st_size), 64)

    def test_trust_entries_fit_the_lists(self):
        root, source = hapsign.trust(self.key).decode().splitlines()
        self.assertEqual(list(json.loads('{' + root + '}')), [hapsign.subject(hapsign.ROOT)])
        self.assertEqual(json.loads(source)['root-ca'], hapsign.subject(hapsign.ROOT))

    def test_rejected(self):
        bad = self.base / 'bad.hap'
        for data in (b'', b'nothing', b'PK\5\6' + b'\xff' * 18):
            bad.write_bytes(data)
            with self.assertRaises(hapsign.PackageError):
                hapsign.inspect(bad)
        with self.assertRaises(hapsign.PackageError):
            hapsign.inspect(package(bad, bundle="a'; reboot"))

    def ready(self, *paths, device='2in1'):
        with tempfile.TemporaryDirectory() as tmp:
            files, app, resigned = hapsign.make_ready(paths, tmp, self.key, device)
            return [f.name for f in files], app, resigned

    def test_choice_of_modules(self):
        phone = package(self.base / 'phone.hap', devices=['phone'])
        laptop = package(self.base / 'laptop.hap', devices=['2in1'])
        both = self.base / 'both.app'
        with zipfile.ZipFile(both, 'w') as z:
            z.write(phone, 'phone.hap')
            z.write(laptop, 'laptop.hap')
        self.assertEqual(self.ready(both)[0], ['0.hap'])
        with self.assertRaises(hapsign.PackageError) as caught:
            self.ready(phone)
        self.assertEqual((caught.exception.code, caught.exception.detail), ('wrong-device', 'phone'))
        other = package(self.base / 'other.hap', bundle='com.example.other')
        with self.assertRaises(hapsign.PackageError) as caught:
            self.ready(laptop, other)
        self.assertEqual(caught.exception.code, 'several-apps')

    def test_signature_of_others_is_kept(self):
        _, target = self.signed()
        before = target.read_bytes()
        with tempfile.TemporaryDirectory() as tmp:
            files, _, resigned = hapsign.make_ready([target], tmp, self.key, '2in1')
            self.assertFalse(resigned)
            self.assertEqual(files[0].read_bytes(), before)


class TransferTests(unittest.TestCase):
    """The Mac's side against a stand-in for vm/guest/sideload.py."""
    def run_main(self, said, started=True):
        got = {}
        with tempfile.TemporaryDirectory(dir='/tmp') as tmp:
            source = package(Path(tmp) / 'in.hap')
            listener = socket.socket(socket.AF_UNIX)
            listener.bind(tmp + '/hap')
            listener.listen()

            def guest():
                peer, _ = listener.accept()
                with peer, peer.makefile('rwb') as f:
                    for line in f:
                        kind, *rest = line.decode().split()
                        if kind == 'HELLO':
                            f.write(b'DONE left over\n')
                            f.write(f'{"READY" if started else "WAIT"} {rest[0]}\n'.encode())
                        elif kind == 'PUT':
                            got[rest[0]] = f.read(int(rest[1]))
                            f.write(b'OK\n')
                        elif kind == 'INSTALL':
                            f.write(f'DONE {said}\n'.encode())
                        f.flush()
            thread = threading.Thread(target=guest, daemon=True)
            thread.start()
            out = io.StringIO()
            with mock.patch('sys.stdout', out), mock.patch('pathlib.Path.cwd', return_value=Path(tmp)):
                code = sideload.main('pc', tmp + '/hap', [str(source)])
            thread.join(5)
            listener.close()
        return code, out.getvalue(), got

    def test_install(self):
        code, out, got = self.run_main('install bundle successfully.\\n')
        self.assertEqual(code, 0, out)
        self.assertIn('@package done com.example.app', out)
        self.assertTrue(hapsign.Package(io.BytesIO(got['0.hap'])).signed)

    def test_refused(self):
        code, out, _ = self.run_main('error: failed to install bundle.\\ncode:9568332\\nerror: sign info inconsistent.')
        self.assertEqual(code, 1)
        self.assertIn('@package error other-signature', out)

    def test_not_started(self):
        code, out, got = self.run_main('', started=False)
        self.assertEqual((code, got), (1, {}))
        self.assertIn('@package error not-started', out)


if __name__ == '__main__':
    unittest.main()
