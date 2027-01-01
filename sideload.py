"""Hand HarmonyOS packages to a running virtual machine. See vm/guest/sideload.py.

The app reads the lines that begin with "@package" and translates them.
"""
from pathlib import Path
import re
import secrets
import socket
import tempfile

import hapsign

KIND = {'pc': '2in1', 'phone': 'phone'}


class Guest:
    def __init__(self, path):
        self.socket = socket.socket(socket.AF_UNIX)
        self.socket.settimeout(15)
        self.socket.connect(str(path))
        self.lines = self.socket.makefile('rb')

    def close(self):
        self.lines.close()
        self.socket.close()

    def answer(self, timeout):
        self.socket.settimeout(timeout)
        line = self.lines.readline(1 << 20)
        if not line.endswith(b'\n'):
            raise hapsign.PackageError('no-answer')
        return line.decode(errors='replace').strip()

    def hello(self):
        number = secrets.token_hex(8)
        self.socket.sendall(f'HELLO {number}\n'.encode())
        # An answer to somebody who has gone may still come first.
        for _ in range(8):
            said = self.answer(15)
            if said == 'READY ' + number:
                return
            if said == 'WAIT ' + number:
                raise hapsign.PackageError('not-started')
        raise hapsign.PackageError('no-answer')

    def put(self, path, progress):
        size = path.stat().st_size
        self.socket.settimeout(60)
        self.socket.sendall(f'PUT {path.name} {size}\n'.encode())
        with path.open('rb') as f:
            done = 0
            while part := f.read(1 << 18):
                self.socket.sendall(part)
                done += len(part)
                progress(done / size)
        said = self.answer(60)
        if said != 'OK':
            raise hapsign.PackageError('refused', said.removeprefix('ERROR ')[:200])

    def install(self):
        self.socket.sendall(b'INSTALL\n')
        said = self.answer(330)
        return said.removeprefix('DONE ').replace('\\n', '\n').strip()


def verdict(said, resigned):
    """None if it is installed, otherwise why not."""
    if 'successfully' in said:
        return None
    code = re.search(r'\b(95\d{5,6})\b', said)
    detail = ' '.join(said.split())[:300]
    if code and code[1] == '9568332':
        return hapsign.PackageError('other-signature', detail)
    if not resigned and re.search('signature|not trusted|pkcs7|provision|certificate|udid', said, re.I):
        return hapsign.PackageError('untrusted', detail)
    return hapsign.PackageError('refused', detail)


def main(device, path, files):
    def tell(*words):
        print('@package', *words, flush=True)

    last = [-1]

    def progress(step):
        def report(done):
            percent = int(done * 100)
            if (step, percent) != last[0]:
                last[0] = (step, percent)
                tell(step, percent)
        return report
    try:
        if not files:
            raise hapsign.PackageError('not-a-package')
        key = hapsign.keys(Path.cwd() / 'sign')
        with tempfile.TemporaryDirectory(prefix='macmony-package-') as tmp:
            ready, app, resigned = hapsign.make_ready(files, tmp, key, KIND[device], progress('sign'))
            guest = Guest(path)
            try:
                guest.hello()
                for n, item in enumerate(ready):
                    guest.put(item, lambda done: progress('send')((n + done) / len(ready)))
                tell('install', 0)
                said = guest.install()
            finally:
                guest.close()
        print(said, flush=True)
        problem = verdict(said, resigned)
        if problem:
            raise problem
        tell('done', app.bundle)
        return 0
    except hapsign.PackageError as exc:
        tell('error', exc.code, exc.detail.replace('\n', ' '))
    except TimeoutError:
        tell('error', 'no-answer')
    except OSError as exc:
        tell('error', 'refused', exc.strerror or str(exc).replace('\n', ' '))
    return 1
