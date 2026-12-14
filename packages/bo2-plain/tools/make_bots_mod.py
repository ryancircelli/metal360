# SPDX-License-Identifier: 0BSD
"""Assemble the bundled Xbox 360 Zombies script from original code.

init sets scr_zm_enable_bots to 1, enabling the stock solo bot path.
Our two additional exports call the stock _zm::zbot_spawn two or three
times. The package redirects the single spawn call in the stock add_bots
function to the selected export before the VM links it.
"""
import struct
import sys
from pathlib import Path

NAME = "maps/mp/zombies/_zm_bot.gsc"
ZOMBIES = "maps/mp/zombies/_zm"
SOURCE_CRC, INIT_CRC = 0xFC0868AE, 0x218BA50F


def build() -> bytes:
    out = bytearray(0x40)
    strings = {}
    for value in (NAME, "init", "", "setdvar", "scr_zm_enable_bots", "1", ZOMBIES, "add_bots", "zbot_spawn"):
        strings[value] = len(out)
        out += value.encode() + b"\0"

    includes = len(out)
    out.extend(struct.pack(">I", strings[ZOMBIES]))
    code = len(out)
    exports = []
    imports = {}
    fixups = {}

    def align(boundary):
        out.extend(bytes(-len(out) % boundary))

    def start(name, checksum):
        align(4)
        out.extend(bytes(4))
        exports.append((checksum, len(out), strings[name], 0, 0))
        out.append(0x26)  # Function without locals.

    def push_string(value):
        out.append(0x0A)
        align(2)
        fixups.setdefault(value, []).append(len(out))
        out.extend(struct.pack(">H", strings[value]))

    def call(name, namespace, argc):
        imports.setdefault((name, namespace, argc), []).append(len(out))
        out.extend(b"\x2E\x00")
        align(4)
        out.extend(struct.pack(">I", strings[name]))
        out.append(0x36)  # Discard the return value.

    start("init", INIT_CRC)
    out.append(0x2D)  # Start arguments. The last argument comes first.
    push_string("1")
    push_string("scr_zm_enable_bots")
    call("setdvar", "", 2)
    out.append(0x00)

    for name, count in (("add_bots", 2), ("zbot_spawn", 3)):
        start(name, 0)
        for index in range(count):
            if index:
                out.append(0x09)  # Float argument to wait.
                align(4)
                out.extend(struct.pack(">f", 0.2))
                out.append(0x2B)  # Wait for the first client to begin spawning.
            out.append(0x2D)
            call("zbot_spawn", ZOMBIES, 0)
        out.append(0x00)

    export_table = len(out)
    for export in exports:
        out.extend(struct.pack(">IIHBB", *export))
    import_table = len(out)
    for (name, namespace, argc), calls in imports.items():
        out.extend(struct.pack(">HHHBB", strings[name], strings[namespace], len(calls), argc, 0x02))
        out.extend(struct.pack(f">{len(calls)}I", *calls))
    string_table = len(out)
    for value, locations in fixups.items():
        out.extend(struct.pack(">HBB", strings[value], len(locations), 0))
        out.extend(struct.pack(f">{len(locations)}I", *locations))
    end = len(out)
    struct.pack_into(
        ">8s10I6H4B", out, 0, b"\x80GSC\r\n\x00\x06",
        SOURCE_CRC, includes, string_table, code, string_table, export_table, import_table,
        end, end, export_table - code, strings[NAME], len(fixups), len(exports), len(imports), 0, 0, 1, 0, 0, 0,
    )
    return bytes(out)


if __name__ == "__main__":
    data = build()
    dest = Path(sys.argv[1]) / NAME
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_bytes(data)
    print(dest, len(data), "bytes")
