"""weaken.py <object> <symbol>: let another definition of the symbol win at link time."""
import struct
import sys

path, name = sys.argv[1], sys.argv[2].encode()
data = bytearray(open(path, "rb").read())
magic, _, _, _, commands = struct.unpack_from("<5I", data)
assert magic == 0xFEEDFACF, "not a 64-bit Mach-O object"
at, found = 32, 0
for _ in range(commands):
    command, size = struct.unpack_from("<2I", data, at)
    if command == 2:  # LC_SYMTAB
        symbols, count, strings, _ = struct.unpack_from("<4I", data, at + 8)
        for entry in range(symbols, symbols + 16 * count, 16):
            start = strings + struct.unpack_from("<I", data, entry)[0]
            if data[start:start + len(name) + 1] == name + b"\0":
                flags = struct.unpack_from("<H", data, entry + 6)[0]
                struct.pack_into("<H", data, entry + 6, flags | 0x80)  # N_WEAK_DEF
                found += 1
    at += size
assert found == 1, f"expected one {name.decode()}, found {found}"
open(path, "wb").write(data)
