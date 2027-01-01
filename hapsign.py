"""Sign HarmonyOS packages on the Mac, so that the virtual machine takes unsigned ones.

HarmonyOS keeps checking every signature. Macmony has a key of its own, made on
this Mac at the first use, and the virtual machine's list of trusted publishers
gets its certificate as one more entry (see vm/guest/sideload.py).

Ported from Droidmony's shared/src/jvmMain/kotlin/Signer.kt (AGPL-3.0), which
follows OpenHarmony's hap-sign-tool. Keys and signatures come from macOS's own
openssl, this file only writes the formats.
"""
from dataclasses import dataclass, field
import base64
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import tempfile
import uuid
import zlib

OPENSSL = '/usr/bin/openssl'
ROOT = 'Macmony Sideload Root'
LEAF = 'Macmony Sideload Application'
PAGE = 4096
PIECE = 1 << 20
MAGIC = b'<hap sign block>'
OLDER = b'HAP Sig Block 42'


class PackageError(ValueError):
    """A package that cannot be used. `code` is what the app translates."""
    def __init__(self, code, detail=''):
        super().__init__(f'{code} {detail}'.strip())
        self.code = code
        self.detail = detail


# ---- DER ----
def tlv(tag, *parts):
    body = b''.join(parts)
    n = len(body)
    if n < 128:
        return bytes([tag, n]) + body
    size = n.to_bytes((n.bit_length() + 7) // 8, 'big')
    return bytes([tag, 128 | len(size)]) + size + body


def seq(*parts):
    return tlv(0x30, *parts)


def integer(n):
    return tlv(2, n.to_bytes(n.bit_length() // 8 + 1, 'big'))


def oid(text):
    a, b, *rest = map(int, text.split('.'))
    out = bytearray()
    for n in (a * 40 + b, *rest):
        part = [n & 127]
        while n := n >> 7:
            part.append(n & 127 | 128)
        out += bytes(reversed(part))
    return tlv(6, bytes(out))


def moment(t):
    if t.year < 2050:
        return tlv(0x17, t.strftime('%y%m%d%H%M%SZ').encode())
    return tlv(0x18, t.strftime('%Y%m%d%H%M%SZ').encode())


def name(common):
    return seq(*(tlv(0x31, seq(oid('2.5.4.' + kind), tlv(tag, text.encode()))) for kind, tag, text in (
        ('6', 0x13, 'ZZ'), ('10', 0x0c, 'Macmony'), ('11', 0x0c, 'Macmony Sideload'), ('3', 0x0c, common))))


def subject(common):
    """A name the way HarmonyOS's trust lists write it."""
    return 'C=ZZ, O=Macmony, OU=Macmony Sideload, CN=' + common


ECDSA = seq(oid('1.2.840.10045.4.3.2'))
SHA256 = seq(oid('2.16.840.1.101.3.4.2.1'), tlv(5))
DATA = oid('1.2.840.113549.1.7.1')


def sha(*parts):
    h = hashlib.sha256()
    for part in parts:
        h.update(part)
    return h.digest()


def pem(der):
    text = base64.b64encode(der).decode()
    lines = '\n'.join(text[i:i + 64] for i in range(0, len(text), 64))
    return f'-----BEGIN CERTIFICATE-----\n{lines}\n-----END CERTIFICATE-----\n'


# ---- keys ----
def openssl(*args, data=None):
    done = subprocess.run([OPENSSL, *map(str, args)], input=data, capture_output=True)
    if done.returncode:
        raise OSError('openssl: ' + done.stderr.decode(errors='replace').strip()[:200])
    return done.stdout


def sign(key, data):
    return openssl('dgst', '-sha256', '-sign', key, data=data)


@dataclass
class Keys:
    root: bytes
    leaf: bytes
    key: Path
    serial: int


def certificate(common, serial, public, signer, authority):
    yes = tlv(1, b'\xff')
    usage = tlv(4, tlv(3, b'\x01\x06') if authority else tlv(3, b'\x07\x80'))
    extensions = [seq(oid('2.5.29.15'), yes, usage)]
    if authority:
        extensions.insert(0, seq(oid('2.5.29.19'), yes, tlv(4, seq(yes))))
    now = datetime.datetime.now(datetime.timezone.utc)
    body = seq(tlv(0xa0, integer(2)), integer(serial), ECDSA, name(ROOT),
               seq(moment(now - datetime.timedelta(days=3650)), moment(now + datetime.timedelta(days=7300))),
               name(common), public, tlv(0xa3, seq(*extensions)))
    return seq(body, ECDSA, tlv(3, b'\0', sign(signer, body)))


def keys(folder):
    """This Mac's key, made at the first use.

    The root's private half never leaves the temporary directory. It can not
    vouch for another key later.
    """
    folder = Path(folder)
    if not folder.exists():
        folder.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=folder.parent) as tmp:
            stage = Path(tmp) / 'sign'
            stage.mkdir(mode=0o700)
            root, leaf = Path(tmp) / 'root.pem', stage / 'app.pem'
            public = []
            for path in (root, leaf):
                path.touch(0o600)
                path.write_bytes(openssl('ecparam', '-name', 'prime256v1', '-genkey', '-noout'))
                public.append(openssl('ec', '-in', path, '-pubout', '-outform', 'DER'))
            serial = int.from_bytes(os.urandom(15), 'big') | 1 << 118
            (stage / 'root.der').write_bytes(certificate(ROOT, serial, public[0], root, True))
            (stage / 'app.der').write_bytes(certificate(LEAF, serial + 1, public[1], root, False))
            (stage / 'serial').write_text(str(serial + 1))
            try:
                stage.rename(folder)
            except OSError:  # another process was first
                if not folder.exists():
                    raise
    return Keys((folder / 'root.der').read_bytes(), (folder / 'app.der').read_bytes(),
                folder / 'app.pem', int((folder / 'serial').read_text()))


def trust(key):
    """What the guest adds to HarmonyOS's two lists: a file of the boot image."""
    who = subject(LEAF)
    source = {'name': 'macmony sideload', 'app-signing-cert': who, 'profile-signing-certificate': who,
              'profile-debug-signing-certificate': who, 'issuer-ca': subject(ROOT), 'root-ca': subject(ROOT),
              'max-certs-path': 2, 'critialcal-cert-extension': ['keyusage']}
    root = json.dumps(subject(ROOT)) + ':' + json.dumps(pem(key.root))
    return (root + '\n' + json.dumps(source) + '\n').encode()


# ---- packages ----
@dataclass
class Item:
    name: bytes
    head: bytes
    at: int
    packed: int
    method: int

    @property
    def text(self):
        return self.name.decode(errors='replace')

    @property
    def code(self):
        """Mapped into memory straight from the package, so it begins on a page."""
        t = self.text
        return self.method == 0 and (t.startswith('libs/') or t.endswith(('.so', '.abc', '.an')) or '.so.' in t)


class Package:
    def __init__(self, stream):
        self.stream = stream
        size = stream.seek(0, 2)
        n = min(size, 65557)
        tail = self.read(size - n, n)
        end = next((i for i in range(n - 22, -1, -1) if tail[i:i + 4] == b'PK\5\6'
                    and struct.unpack_from('<H', tail, i + 20)[0] == n - 22 - i), None)
        if end is None:
            raise PackageError('not-a-package')
        count, length, self.contents = struct.unpack_from('<HII', tail, end + 10)
        if count == 0xffff or self.contents + length != size - n + end or length > 1 << 26:
            raise PackageError('damaged')
        table = self.read(self.contents, length)
        self.items = []
        p = 0
        for _ in range(count):
            if p + 46 > length or table[p:p + 4] != b'PK\1\2':
                raise PackageError('damaged')
            flags, method = struct.unpack_from('<HH', table, p + 8)
            packed = struct.unpack_from('<I', table, p + 20)[0]
            names, extra, comment = struct.unpack_from('<HHH', table, p + 28)
            local = struct.unpack_from('<I', table, p + 42)[0]
            after = p + 46 + names + extra + comment
            if flags & 1:
                raise PackageError('encrypted')
            if after > length or local + 30 > self.contents:
                raise PackageError('damaged')
            head = self.read(local, 30)
            at = local + 30 + sum(struct.unpack_from('<HH', head, 26))
            if head[:4] != b'PK\3\4' or at + packed > self.contents:
                raise PackageError('damaged')
            self.items.append(Item(table[p + 46:p + 46 + names], table[p:p + 46], at, packed, method))
            p = after

    def read(self, at, n):
        self.stream.seek(at)
        data = self.stream.read(n)
        if at < 0 or len(data) != n:
            raise PackageError('damaged')
        return data

    def raw(self, item):
        at, left = item.at, item.packed
        while left:
            n = min(left, PIECE)
            yield self.read(at, n)
            at += n
            left -= n

    def unpacked(self, item):
        if item.method == 0:
            yield from self.raw(item)
            return
        if item.method != 8:
            raise PackageError('damaged', item.text)
        z = zlib.decompressobj(-15)
        try:
            for part in self.raw(item):
                while part:
                    yield z.decompress(part, PIECE)
                    part = z.unconsumed_tail
            yield z.flush()
        except zlib.error as exc:
            raise PackageError('damaged', item.text) from exc

    def text(self, wanted):
        item = next((i for i in self.items if i.text == wanted), None)
        if item is None:
            return None
        out = b''
        for part in self.unpacked(item):
            out += part
            if len(out) > 1 << 24:
                raise PackageError('damaged', wanted)
        return out

    @property
    def signed(self):
        """Whether somebody has signed it, not whether HarmonyOS trusts them."""
        return self.contents >= 32 and self.read(self.contents - 20, 16) in (MAGIC, OLDER)


@dataclass
class About:
    bundle: str
    devices: list
    permissions: list = field(default_factory=list)
    signed: bool = False


def about(package):
    raw = package.text('module.json')
    if raw is None:
        raise PackageError('not-a-package')
    try:
        info = json.loads(raw)
        bundle = info['app']['bundleName']
        module = info['module']
        asked = [p['name'] for p in module.get('requestPermissions', [])]
        devices = [str(d) for d in module.get('deviceTypes', [])]
    except (ValueError, KeyError, TypeError, AttributeError) as exc:
        raise PackageError('damaged', 'module.json') from exc
    if not isinstance(bundle, str) or not re.fullmatch(r'[A-Za-z][A-Za-z0-9_.]{0,127}', bundle):
        raise PackageError('damaged', 'bundleName')
    return About(bundle, devices, list(dict.fromkeys(asked)), package.signed)


def inspect(path):
    with open(path, 'rb') as f:
        return about(Package(f))


def unpack_app(path, folder):
    """The modules of an .app, which is a zip of packages."""
    found = []
    with open(path, 'rb') as f:
        outer = Package(f)
        inside = [i for i in outer.items if i.text.lower().endswith(('.hap', '.hsp'))]
        if not inside:
            raise PackageError('not-a-package')
        if len(inside) > 200:
            raise PackageError('damaged')
        for n, item in enumerate(inside):
            target = Path(folder) / f'{n}{item.text[-4:].lower()}'
            size = 0
            with target.open('xb') as out:
                for part in outer.unpacked(item):
                    size += len(part)
                    if size > 4 << 30:
                        raise PackageError('too-large')
                    out.write(part)
            found.append(target)
    return found


# ---- signatures ----
def number(key, bundle):
    return str(int.from_bytes(sha(key.leaf, bundle.encode()), 'big'))[:18]


def profile(key, app):
    """What the package may do: an ordinary app, with the permissions it asks for."""
    return json.dumps({
        'version-name': '2.0.0', 'version-code': 2, 'app-distribution-type': 'os_integration',
        'uuid': str(uuid.uuid5(uuid.NAMESPACE_DNS, app.bundle)),
        'validity': {'not-before': 1577836800, 'not-after': 2524608000}, 'type': 'release',
        'bundle-info': {'developer-id': 'Macmony', 'distribution-certificate': pem(key.leaf),
                        'bundle-name': app.bundle, 'apl': 'normal', 'app-feature': 'hos_normal_app',
                        'app-identifier': number(key, app.bundle)},
        'acls': {'allowed-acls': app.permissions},
        'permissions': {'restricted-permissions': []}, 'issuer': 'macmony'}).encode()


def pkcs7(key, content, owner=None):
    """Signed data. With `owner` it is about code: the content stays outside."""
    def attribute(kind, value):
        return seq(oid(kind), tlv(0x31, value))
    listed = [attribute('1.2.840.113549.1.9.3', DATA),
              attribute('1.2.840.113549.1.9.5', moment(datetime.datetime.now(datetime.timezone.utc))),
              attribute('1.2.840.113549.1.9.4', tlv(4, sha(content)))]
    if owner is not None:
        listed.append(attribute('1.3.6.1.4.1.2011.2.376.1.4.1', tlv(0x0c, owner.encode())))
    listed = b''.join(sorted(listed))
    signer = seq(integer(1), seq(name(ROOT), integer(key.serial)), SHA256, tlv(0xa0, listed), ECDSA,
                 tlv(4, sign(key.key, tlv(0x31, listed))))
    inner = seq(DATA) if owner is not None else seq(DATA, tlv(0xa0, tlv(4, content)))
    return seq(oid('1.2.840.113549.1.7.2'),
               tlv(0xa0, seq(integer(1), tlv(0x31, SHA256), inner, tlv(0xa0, key.leaf), tlv(0x31, signer))))


class Seal:
    """fs-verity's sums: of each page, of the pages of those, up to a single one."""
    def __init__(self):
        self.size = 0
        self.rest = b''
        self.first = bytearray()

    def write(self, data):
        self.size += len(data)
        data = self.rest + data
        whole = len(data) // PAGE * PAGE
        for i in range(0, whole, PAGE):
            self.first += sha(data[i:i + PAGE])
        self.rest = data[whole:]

    def done(self):
        """The tree, top first, and the sum at its top."""
        if self.rest:
            self.first += sha(self.rest.ljust(PAGE, b'\0'))
            self.rest = b''
        if not self.size:
            return b'', b''
        if self.size <= PAGE:
            return b'', bytes(self.first)

        def padded(b):
            return bytes(b).ljust(-(-len(b) // PAGE) * PAGE, b'\0')
        levels = [padded(self.first)]
        while len(levels[-1]) > PAGE:
            last = levels[-1]
            levels.append(padded(b''.join(sha(last[i:i + PAGE]) for i in range(0, len(last), PAGE))))
        return b''.join(reversed(levels)), sha(levels[-1])


def sealed(key, owner, size, tree, top, at):
    """What the code block says of one file. `at`: where its tree is, 0 if nowhere."""
    inside = 1 if at else 0
    about_file = struct.pack('<BBBBIQ64s32sIIQ', 1, 1, 12, 0, 0, size, top, b'', inside, 0, at).ljust(256, b'\0')
    signature = pkcs7(key, struct.pack('<8sHH32s', b'FSVerity', 1, 32, sha(about_file)), owner)
    padded = signature.ljust(-(-len(signature) // 4) * 4, b'\0')
    out = struct.pack('<IIIQ32sII', 0, len(signature), inside, size, b'', inside, 60 + len(padded)) + padded
    if inside:
        out += struct.pack('<IIQQ64s', 1, 80, len(tree), at, top)
    return out


def code_block(key, owner, at, code, libraries):
    """The seals of the part that is run and of each library, for place `at`."""
    head = 32 + 3 * 12
    gap = -(at + head) % PAGE
    tree, top = code.done()
    whole = struct.pack('<I', 0xc1b5cc66) + sealed(key, owner, code.size, tree, top, at + head + gap)
    names = [n.encode() for n, _ in libraries]
    infos = []
    for _, seal in libraries:
        below, above = seal.done()
        infos.append(sealed(key, owner, seal.size, below, above, 0))
    letters = b''.join(names)
    a = 12 + 16 * len(names)
    b = a + -(-len(letters) // 4) * 4
    table = b''
    for n, info in zip(names, infos):
        table += struct.pack('<IIII', a, len(n), b, len(info))
        a += len(n)
        b += len(info)
    native = table + letters.ljust(-(-len(letters) // 4) * 4, b'\0') + b''.join(infos)
    native = struct.pack('<III', 0x0ed2e720, 12 + len(native), len(names)) + native
    parts = [struct.pack('<IBBB', 0x1e3831ab, 1, 1, 12).ljust(64, b'\0'), whole, native]
    start = head + gap + len(tree)
    out = struct.pack('<qIIII8x', -0x1fb93739ac760333, 1, start + sum(map(len, parts)), 3, 3 if names else 1)
    p = start
    for i, part in enumerate(parts, 1):
        out += struct.pack('<III', i, p, len(part))
        p += len(part)
    return out + bytes(gap) + tree + b''.join(parts)


def sign_package(source, target, key, permissions=(), progress=lambda done: None):
    """Write `source` anew: code first and on pages, without an earlier signature.

    `permissions` are those of all packages of the app together.
    """
    with open(source, 'rb') as f, open(target, 'w+b') as out:
        package = Package(f)
        app = about(package)
        app.permissions = list(dict.fromkeys([*app.permissions, *permissions]))
        order = sorted(package.items, key=lambda i: 0 if i.code else 1 if i.method == 0 else 2)
        if all(i.code for i in order):
            raise PackageError('damaged')
        total = sum(i.packed for i in order) or 1
        table = bytearray()
        at = run = 0
        first = True
        for item in order:
            page = item.code or first
            if page or (item.method == 0 and item.packed >= PIECE and item.text.startswith('resources/resfile/')):
                step = PAGE
            else:
                step = 4 if item.method == 0 else 1
            gap = -(at + 30 + len(item.name)) % step
            head = bytearray(item.head)
            flags = struct.unpack_from('<H', head, 8)[0]
            struct.pack_into('<H', head, 8, flags & ~8)
            struct.pack_into('<HH', head, 30, 0, 0)
            struct.pack_into('<I', head, 42, at)
            table += head + item.name
            out.write(b'PK\3\4' + head[6:28] + struct.pack('<HH', len(item.name), gap) + item.name + bytes(gap))
            at += 30 + len(item.name) + gap
            if not item.code and first:
                first = False
                run = at
            for part in package.raw(item):
                out.write(part)
                at += len(part)
                progress(at / total * .6)
            if at > 0xf0000000:
                raise PackageError('too-large')

        def end(where):
            return struct.pack('<4sHHHHIIH', b'PK\5\6', 0, 0, len(order), len(order), len(table), where, 0)

        def contents(until):
            out.seek(0)
            for i in range(0, until, PIECE):
                yield out.read(min(PIECE, until - i))
        code = Seal()
        for part in contents(run):
            code.write(part)
        libraries = []
        for item in order:
            if item.text.endswith('/') or not (item.text.startswith('libs/') or item.text.endswith('.an')):
                continue
            seal = Seal()
            for part in package.unpacked(item):
                seal.write(part)
            libraries.append((item.text, seal))
        profiled = pkcs7(key, profile(key, app))
        block = code_block(key, number(key, app.bundle), at + 48, code, libraries)
        prop = struct.pack('<III', 0x30000001, len(block), at + 48) + block
        # Each piece of the contents, the table and its end, as if there were no
        # signature, then all of them with what is signed beside them.
        sums = []

        def add(data):
            for i in range(0, len(data), PIECE):
                part = data[i:i + PIECE]
                sums.append(sha(b'\xa5', struct.pack('<I', len(part)), part))
        for n, part in enumerate(contents(at)):
            add(part)
            progress(.7 + .3 * min(1, n * PIECE / at))
        add(bytes(table))
        add(end(at))
        digest = sha(b'\x5a', struct.pack('<I', len(sums)), *sums, prop, profiled)
        signature = pkcs7(key, struct.pack('<5I', 2, 1, 40, 0x201, 32) + digest)
        p = 36
        signing = b''
        for kind, part in ((0x20000003, prop), (0x20000002, profiled), (0x20000000, signature)):
            signing += struct.pack('<III', kind, len(part), p)
            p += len(part)
        signing += prop + profiled + signature
        size = len(signing) + 32
        out.seek(at)
        out.write(signing + struct.pack('<IQ16sI', 3, size, MAGIC, 3) + table + end(at + size))
    progress(1)
    return app


def make_ready(paths, folder, key, device, progress=lambda done: None):
    """Packages for the guest, in `folder`, and what they are.

    Signed packages keep their signature. Unsigned ones get Macmony's.
    """
    folder = Path(folder)
    found = []
    for n, path in enumerate(map(Path, paths)):
        if path.suffix.lower() == '.app':
            inside = folder / f'app{n}'
            inside.mkdir()
            found += unpack_app(path, inside)
        else:
            found.append(path)
    known = [(p, inspect(p)) for p in found]
    if len({a.bundle for _, a in known}) != 1:
        raise PackageError('several-apps')
    # An .app may hold a module for each kind of device.
    fit = [(p, a) for p, a in known if device in a.devices or 'default' in a.devices]
    if not fit:
        raise PackageError('wrong-device', ', '.join(dict.fromkeys(d for _, a in known for d in a.devices)))
    asked = list(dict.fromkeys(p for _, a in fit for p in a.permissions))
    resign = any(not a.signed for _, a in fit)
    ready = []
    for n, (path, app) in enumerate(fit):
        target = folder / f'{n}{path.suffix.lower() if path.suffix.lower() == ".hsp" else ".hap"}'
        if target.exists():
            raise PackageError('damaged')
        if resign:
            sign_package(path, target, key, asked, lambda done: progress((n + done) / len(fit)))
        else:
            shutil.copyfile(path, target)
        ready.append(target)
    return ready, fit[0][1], resign
