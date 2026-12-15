# SPDX-License-Identifier: 0BSD
"""Synthetic container images for the format tests. Everything is generated
here at run time from the public layouts; nothing comes from a game."""

from __future__ import annotations

import struct

SECTOR = 2048


def make_xex(title_id=0x41560001, media_id=0x11223344, version=5, base=1, magic=b"XEX2", extra_keys=True,
             exec_at=None) -> bytes:
    keys = [(0x000003FF, 0x1234), (0x000200FF, 0xAAAA)] if extra_keys else []
    n = len(keys) + 1
    exec_off = exec_at or 24 + n * 8
    table = b"".join(struct.pack(">2I", k, v) for k, v in keys) + struct.pack(">2I", 0x00040006, exec_off)
    info = struct.pack(">4I4B", media_id, version, base, title_id, 2, 1, 1, 1) + struct.pack(">I", 0xFFFFFFFF)
    if exec_at:  # large header: execution info far into it, PE data offset (header size) just past it
        head = magic + struct.pack(">5I", 1, exec_at + 0x100, 0, 0x100, n) + table
        head += b"\x00" * (exec_at - len(head)) + info
        return head + b"\x00" * (exec_at + 0x2000 - len(head))
    head = magic + struct.pack(">5I", 1, 0x20000, 0, 0x100, n) + table + info
    return head + b"\x00" * (0x3000 - len(head))


def make_xiso(files: dict[str, bytes], offset: int = 0) -> bytes:
    """files: 'dir/sub/name' -> bytes. Directories are implied. A balanced tree per directory."""
    tree: dict = {}
    for path, data in files.items():
        node = tree
        parts = path.split("/")
        for p in parts[:-1]:
            node = node.setdefault(p, {})
        node[parts[-1]] = data
    blocks: list[tuple[int, bytes]] = []
    next_sector = [33 + 1]

    def alloc(data: bytes) -> int:
        s = next_sector[0]
        blocks.append((s, data))
        next_sector[0] += max(1, (len(data) + SECTOR - 1) // SECTOR)
        return s

    # simpler/robust: make the tree root the first-laid-out entry by storing root first
    def build_dir_rooted(node: dict) -> tuple[int, int]:
        entries = sorted(node.items(), key=lambda kv: kv[0].lower())
        resolved = []
        for name, val in entries:
            if isinstance(val, dict):
                s, size = build_dir_rooted(val)
                resolved.append((name, s, size, 0x10))
            else:
                s = alloc(val) if val else 0
                resolved.append((name, s, len(val), 0x20))
        if not resolved:
            return 0, 0
        order: list[int] = []

        def visit(lo, hi):  # pre-order so the subtree root is laid out first
            if lo >= hi:
                return
            mid = (lo + hi) // 2
            order.append(mid)
            visit(lo, mid)
            visit(mid + 1, hi)
        visit(0, len(resolved))
        offs, pos = {}, 0
        for idx in order:
            offs[idx] = pos
            pos += (14 + len(resolved[idx][0]) + 3) & ~3
        size = max(SECTOR, (pos + SECTOR - 1) // SECTOR * SECTOR)
        buf = bytearray(b"\xff" * size)

        def place(lo, hi):
            if lo >= hi:
                return 0
            mid = (lo + hi) // 2
            left, right = place(lo, mid), place(mid + 1, hi)
            name, s, sz, attr = resolved[mid]
            o = offs[mid]
            buf[o:o + 14 + len(name)] = struct.pack("<HHIIBB", left, right, s, sz, attr, len(name)) + name.encode("latin-1")
            return o // 4
        place(0, len(resolved))
        return alloc(bytes(buf)), size

    root_sector, root_size = build_dir_rooted(tree)
    total_sectors = next_sector[0]
    img = bytearray(offset + total_sectors * SECTOR)
    vd = b"MICROSOFT*XBOX*MEDIA" + struct.pack("<2I", root_sector, root_size) + b"\x00" * 8
    vd = vd.ljust(0x7EC, b"\x00") + b"MICROSOFT*XBOX*MEDIA"
    img[offset + 32 * SECTOR: offset + 32 * SECTOR + len(vd)] = vd
    for s, data in blocks:
        img[offset + s * SECTOR: offset + s * SECTOR + len(data)] = data
    return bytes(img)


BLOCK = 0x1000


def _utf16(s: str, n: int) -> bytes:
    return s.encode("utf-16-be").ljust(n, b"\x00")


def make_stfs(files: dict[str, bytes], *, title_id=0x41560001, content_type=0x2, version=1, base=1,
              magic=b"LIVE", read_only=True, chained=False, name="Pack", licence=True,
              header_size=0xA000) -> bytes:
    """Independent construction: data blocks come in runs of 0xAA, each run followed by its table(s)."""
    t = 1 if read_only else 2
    # collect entries: files in dirs ('a/b.txt' -> dir 'a' then file)
    entries: list[dict] = []
    dir_index: dict[str, int] = {}
    data_blocks: list[bytes] = []
    chains: dict[int, int] = {}

    def add_dir(path):
        if path in dir_index or not path:
            return dir_index.get(path, 0xFFFF)
        parent = add_dir(path.rsplit("/", 1)[0]) if "/" in path else 0xFFFF
        dir_index[path] = len(entries)
        entries.append(dict(name=path.rsplit("/", 1)[-1], dir=True, parent=parent, blocks=0, start=0, size=0, consec=True))
        return dir_index[path]

    for path, data in files.items():
        parent = add_dir(path.rsplit("/", 1)[0]) if "/" in path else 0xFFFF
        nb = (len(data) + BLOCK - 1) // BLOCK
        entries.append(dict(name=path.rsplit("/", 1)[-1], dir=False, parent=parent, blocks=nb, size=len(data),
                            data=data, consec=not chained, start=None))
    # file table occupies block 0.. (reserve) — allocate after counting blocks
    ft_blocks = (len(entries) * 0x40 + BLOCK - 1) // BLOCK or 1
    data_blocks = [b""] * ft_blocks  # placeholders
    nxt = ft_blocks
    # interleave chained files' blocks to make them non-consecutive
    pending = [e for e in entries if not e["dir"] and e["blocks"]]
    if chained:
        queues = [(e, list(range(e["blocks"]))) for e in pending]
        order = []
        while any(q for _, q in queues):
            for e, q in queues:
                if q:
                    order.append((e, q.pop(0)))
        slot = {}
        for i, (e, k) in enumerate(order):
            slot[(id(e), k)] = nxt + i
        for e in pending:
            e["start"] = slot[(id(e), 0)]
            e["slots"] = [slot[(id(e), k)] for k in range(e["blocks"])]
        total = nxt + len(order)
        data_blocks += [b""] * len(order)
        for e in pending:
            d = e["data"].ljust(e["blocks"] * BLOCK, b"\x00")
            for k, s in enumerate(e["slots"]):
                data_blocks[s] = d[k * BLOCK:(k + 1) * BLOCK]
            for k in range(len(e["slots"]) - 1):
                chains[e["slots"][k]] = e["slots"][k + 1]
            chains[e["slots"][-1]] = 0xFFFFFF
    else:
        for e in pending:
            e["start"] = nxt
            d = e["data"].ljust(e["blocks"] * BLOCK, b"\x00")
            for k in range(e["blocks"]):
                data_blocks.append(d[k * BLOCK:(k + 1) * BLOCK])
            nxt += e["blocks"]
        total = nxt
    ft = bytearray()
    for e in entries:
        flags = len(e["name"]) | (0x40 if e["consec"] else 0) | (0x80 if e["dir"] else 0)
        start = e["start"] or 0
        ft += (e["name"].encode("ascii").ljust(0x28, b"\x00") + bytes([flags])
               + e["blocks"].to_bytes(3, "little") * 2 + start.to_bytes(3, "little")
               + struct.pack(">H", e["parent"]) + struct.pack(">I", e["size"]) + b"\x00" * 8)
    ft = ft.ljust(ft_blocks * BLOCK, b"\x00")
    for k in range(ft_blocks):
        data_blocks[k] = bytes(ft[k * BLOCK:(k + 1) * BLOCK])
        if k + 1 < ft_blocks:
            chains[k] = k + 1
        else:
            chains[k] = 0xFFFFFF
    # lay out real blocks: [L0 table(s)][170 data][L1 table(s) after every 170th group's data, when >170 blocks]
    real: list[bytes] = []
    n = len(data_blocks)
    for g in range((n + 0xA9) // 0xAA):
        table = bytearray()
        for i in range(0xAA):
            idx = g * 0xAA + i
            nb = chains.get(idx, 0xFFFFFF) if idx < n else 0
            table += b"\x11" * 20 + b"\x80" + nb.to_bytes(3, "big")
        real += [bytes(table).ljust(BLOCK, b"\x00")] * t
        run = data_blocks[g * 0xAA:(g + 1) * 0xAA]
        real += run + [b"\x00" * BLOCK] * (0xAA - len(run))
        if n > 0xAA and g % 0xAA == 0:
            real += [b"\x22" * BLOCK] * t   # level-1 table (contents not read)
    hdr = bytearray(header_size)
    hdr[:4] = magic
    struct.pack_into(">I", hdr, 0x340, header_size)
    struct.pack_into(">I", hdr, 0x344, content_type)
    struct.pack_into(">Q", hdr, 0x34C, sum(len(v) for v in files.values()))
    struct.pack_into(">I", hdr, 0x354, 0xCAFEF00D)
    struct.pack_into(">I", hdr, 0x358, version)
    struct.pack_into(">I", hdr, 0x35C, base)
    struct.pack_into(">I", hdr, 0x360, title_id)
    if licence:
        struct.pack_into(">QII", hdr, 0x22C, 0xFFFFFFFFFFFFFFFF, 1, 0)
    hdr[0x379] = 0x24
    hdr[0x37B] = 1 if read_only else 0
    struct.pack_into(">I", hdr, 0x379 + 28, n)
    hdr[0x37C:0x37E] = struct.pack("<H", ft_blocks)
    hdr[0x37E:0x381] = (0).to_bytes(3, "little")
    hdr[0x411:0x411 + 0x80] = _utf16(name, 0x80)
    hdr[0x1691:0x1691 + 0x80] = _utf16("Test Title", 0x80)
    return bytes(hdr) + b"".join(real)
