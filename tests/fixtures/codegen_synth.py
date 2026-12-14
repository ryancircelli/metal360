# SPDX-License-Identifier: 0BSD
"""A tiny synthetic generated-code tree: invented functions in the shape the recompiler emits (no real game code)."""

from __future__ import annotations

import struct
from pathlib import Path

PCH = """#pragma once
#define REX_IMAGE_BASE 0x82000000ull
#define REX_IMAGE_SIZE 0x1000ull
#define REX_CODE_BASE 0x82000100ull
#define REX_CODE_SIZE 0x400ull
"""

SAVE = "".join(f"\tREX_STORE_U32(ctx.r3.u32 + {4 * i}, ctx.r{14 + i}.u32);\n" for i in range(18))
SAVE += "".join(f"\tREX_STORE_U64(ctx.r3.u32 + {100 + 8 * i}, ctx.f{14 + i}.u64);\n" for i in range(18))
LOAD = "".join(f"\tctx.r{14 + i}.u64 = REX_LOAD_U32(ctx.r3.u32 + {4 * i});\n" for i in range(18))
LOAD += "".join(f"\tctx.f{14 + i}.u64 = REX_LOAD_U64(ctx.r3.u32 + {100 + 8 * i});\n" for i in range(18))


def fn(addr: int, body: str) -> str:
    return f"DEFINE_REX_FUNC(sub_{addr:08X}) {{\n\tREX_FUNC_PROLOGUE();\n{body}}}\n\n"


def sources(with_setjmp: bool = True, two_setjmp: bool = False, fiber_longjmp: bool = False) -> str:
    out = ""
    # a leaf that spins on a flag in memory (polling loop) and a function with a sync
    out += fn(0x82000100,
              "loc_82000100:\n\tREX_GUEST_BARRIER();\n\t// lwz r11,0(r3)\n\tctx.r11.u64 = REX_LOAD_U32(ctx.r3.u32 + 0);\n"
              "\t// cmpwi r11,0\n\tctx.cr0.compare<int32_t>(ctx.r11.s32, 0, ctx.xer);\n"
              "\t// beq 0x82000100\n\tif (ctx.cr0.eq) goto loc_82000100;\n\t// blr\n\treturn;\n")
    out += fn(0x82000120, "\t// sync\n\t// stw r4,0(r3)\n\tREX_STORE_U32(ctx.r3.u32 + 0, ctx.r4.u32);\n\t// sync 0\nREX_GUEST_BARRIER();\n\t// blr\n\treturn;\n"
              .replace("\n\t// sync 0\nREX_GUEST_BARRIER();", "\n\t// sync\n\tREX_GUEST_BARRIER();"))
    # a caller that takes the address of 0x82000100 and creates a thread with a constant stack size
    out += fn(0x82000140,
              "\t// stwu r1,-96(r1)\n\tea = -96 + ctx.r1.u32;\n\tREX_STORE_U32(ea, ctx.r1.u32);\n\tctx.r1.u32 = ea;\n"
              "\t// lis r3,-32768\n\tctx.r3.s64 = -2147483648;\n\t// ori r3,r3,256\n\tctx.r3.u64 = ctx.r3.u64 | 256;\n"
              "\t// li r4,0\n\tctx.r4.s64 = 0;\n"
              "\t// bl 0x82000200\n\tctx.lr = 0x82000150;\n\t__imp__ExCreateThread(ctx, base);\n"
              "\t// bl 0x82000120\n\tctx.lr = 0x82000154;\n\t__imp__sub_82000120(ctx, base);\n"
              "\t// bctrl\n\tctx.lr = 0x82000158;\n\tREX_CALL_INDIRECT_FUNC(ctx.ctr.u32);\n\t// blr\n\treturn;\n")
    if with_setjmp:
        out += fn(0x82000200, SAVE + "\t// blr\n\treturn;\n")
        out += fn(0x82000300, LOAD + "\t// blr\n\treturn;\n")
        out += fn(0x82000340,
                  "\t// bl 0x82000200\n\tctx.lr = 0x82000344;\n\tenv = ctx;\n\ttemp.s64 = ppc_setjmp(ctx.r3.u32);\n"
                  "\tif (temp.s64 != 0) ctx = env;\n\tctx.r3 = temp;\n\t// li r30,5\n\tctx.r30.s64 = 5;\n\t// blr\n\treturn;\n")
    if two_setjmp:
        out += fn(0x82000380, SAVE + "\t// blr\n\treturn;\n")
    if fiber_longjmp:
        out += fn(0x82000390, LOAD + "\t__imp__KeSetCurrentStackPointers(ctx, base);\n\t// blr\n\treturn;\n")
    return out


def write_tree(d: Path, with_image: bool = True, **kw) -> Path:
    d.mkdir(parents=True, exist_ok=True)
    (d / "game_pch.h").write_text(PCH)
    (d / "game_recomp.0.cpp").write_text(sources(**kw))
    if with_image:
        img = bytearray(0x1000)
        struct.pack_into(">I", img, 0x800, 0x82000100)   # a function pointer in data
        (d / "image.bin").write_bytes(bytes(img))
    return d
