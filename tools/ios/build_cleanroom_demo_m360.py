#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""Build the clean-room original homebrew demo archive ``Metal360-Demo.m360``.

Zero external dependencies (Python 3 standard library only). Deterministically:
1. Assembles a small original big-endian PowerPC 360 program that allocates a
   double-buffered 320x180 linear RGBA framebuffer and GPU primary ring buffer,
   renders a smooth 60 FPS animated plasma wave + centered "METAL360" banner +
   controller-reactive orbiting orb, submits frames through ``VdSwap`` +
   ``CP_RB_WPTR``, and paces cleanly with ``KeDelayExecutionThread``.
2. Wraps the executable in an unencrypted XEX2 image using basic zero-run
   page layout (``default.xex``, Title ID ``4D333630`` = ASCII ``"M360"``).
3. Generates clean-room procedural cover artwork (``meta/cover.png``) and
   metadata (``meta/title.json``).
4. Packs everything into a valid v1 4096-byte-aligned ``.m360`` container with
   ``default.xex`` stored uncompressed (``"none"``).
"""

from __future__ import annotations

import argparse
import json
import math
import struct
import zlib
from pathlib import Path

# ---------------------------------------------------------------------------
# Constants: Demo Identity, Memory Layout, Display, and Kernel Ordinals
# ---------------------------------------------------------------------------

TITLE_ID_INT = 0x4D333630  # ASCII "M360"
TITLE_ID_HEX = f"{TITLE_ID_INT:08X}"
GAME_ID = "metal360-demo"
DISPLAY_NAME = "Metal360 Demo"

FRAME_W = 320
FRAME_H = 180
FRAME_STRIDE = FRAME_W * 4  # 1280 bytes (multiple of 256-byte linear pitch align)
FB_ALLOC_SIZE = 0x80000     # 512 KiB physical block -> two 256 KiB front buffers
FB1_OFFSET = 0x40000        # 256 KiB offset for second buffer (4 KiB aligned)
RING_SIZE_LOG2 = 13         # 1 << (13 + 3) = 65536 bytes = 16384 dwords (0x4000)
RING_ALLOC_SIZE = 0x10000   # 64 KiB
RING_DWORDS_MASK = 0x3FFF   # Wrap at 16384 dwords
RPTR_ALLOC_SIZE = 0x1000    # 4 KiB writeback page

GPU_MMIO_BASE = 0x7FC80000
CP_RB_WPTR_OFF = 0x01C5 * 4  # 0x0714

# XEX2 / PE layout (64 KiB pages matching Xbox 360 0x82000000 virtual heap)
IMAGE_BASE = 0x82000000
PAGE_SIZE = 0x10000
SECTION_ALIGN = 0x1000
TEXT_RVA = 0x1000
RDATA_RVA = 0x2000
PDATA_RVA = 0x2C00
DATA_RVA = 0x10000      # Page 1 (read/write data page)
IMAGE_SIZE = 0x20000    # 2 x 64 KiB pages: Page 0 code/rodata, Page 1 data

TEXT_VA = IMAGE_BASE + TEXT_RVA
RDATA_VA = IMAGE_BASE + RDATA_RVA
PDATA_VA = IMAGE_BASE + PDATA_RVA
DATA_VA = IMAGE_BASE + DATA_RVA

# Sizes of populated portions packed via XEX2 basic compression (zero-run encoding)
CODE_PAGE_DATA_SIZE = 0x3000  # PE headers + .text + .rdata + .pdata (12 KiB)
CODE_PAGE_ZERO_SIZE = PAGE_SIZE - CODE_PAGE_DATA_SIZE  # 52 KiB zero-fill
DATA_PAGE_DATA_SIZE = 0x1000  # .data (4 KiB)
DATA_PAGE_ZERO_SIZE = PAGE_SIZE - DATA_PAGE_DATA_SIZE  # 60 KiB zero-fill

# Thunk area inside .text (each thunk is 16 bytes, aligned)
THUNK_BASE_VA = TEXT_VA + 0x0E00

# .rdata layout
SIN_LUT_VA = RDATA_VA + 0x0000       # 256 bytes: sin_lut[0..255] in 0..255
FONT_DATA_VA = RDATA_VA + 0x0100     # 5x7 bitmap glyphs (8 bytes per glyph)
STR_TITLE_VA = RDATA_VA + 0x0200     # glyph indices for "METAL360"
STR_SUB_VA = RDATA_VA + 0x0220       # glyph indices for "CLEAN-ROOM DEMO"

# .data layout (read/write)
IMP_VAL_BASE_VA = DATA_VA + 0x0000   # 0x0000..0x003F: import value slots
FETCH_BUF_VA = DATA_VA + 0x0040      # 0x0040..0x0057: 6 x u32 TextureFetch
SWAP_FB_VA = DATA_VA + 0x0060        # u32: frontbuffer virtual address
SWAP_FMT_VA = DATA_VA + 0x0064       # u32: TextureFormat::k_8_8_8_8 (6)
SWAP_CS_VA = DATA_VA + 0x0068        # u32: color space (0 = RGB)
SWAP_W_VA = DATA_VA + 0x006C         # u32: width (320)
SWAP_H_VA = DATA_VA + 0x0070         # u32: height (180)
DELAY_INT_VA = DATA_VA + 0x0078      # i64: KeDelayExecutionThread interval (-140000)
INPUT_STATE_VA = DATA_VA + 0x0080    # 16 bytes: X_INPUT_STATE

# Imports: (library_name, ordinal, symbol_name)
IMPORTS: list[tuple[str, int, str]] = [
    ("xboxkrnl.exe", 0x005A, "KeDelayExecutionThread"),
    ("xboxkrnl.exe", 0x00B9, "MmAllocatePhysicalMemory"),
    ("xboxkrnl.exe", 0x00BE, "MmGetPhysicalAddress"),
    ("xboxkrnl.exe", 0x01B6, "VdEnableRingBufferRPtrWriteBack"),
    ("xboxkrnl.exe", 0x01C3, "VdInitializeRingBuffer"),
    ("xboxkrnl.exe", 0x025B, "VdSwap"),
    ("xam.xex", 0x0191, "XamInputGetState"),
]

# M360 container constants (v2; this demo stores every entry uncompressed)
M360_MAGIC = b"M360"
M360_VERSION = 2
M360_FLAGS = 0
M360_HEADER_SIZE = 64
M360_ALIGN = 4096
M360_HEADER_STRUCT = struct.Struct("<4sHHQQIIQ24s")

# ---------------------------------------------------------------------------
# Clean-Room 5x7 Pixel Font (Original Glyph Bitmaps)
# ---------------------------------------------------------------------------

GLYPH_ORDER = " METAL360CNROPD-"
FONT_5X7: dict[str, tuple[int, ...]] = {
    " ": (0b00000, 0b00000, 0b00000, 0b00000, 0b00000, 0b00000, 0b00000),
    "M": (0b10001, 0b11011, 0b10101, 0b10101, 0b10001, 0b10001, 0b10001),
    "E": (0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b11111),
    "T": (0b11111, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100),
    "A": (0b01110, 0b10001, 0b10001, 0b11111, 0b10001, 0b10001, 0b10001),
    "L": (0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b11111),
    "3": (0b11110, 0b00001, 0b00001, 0b01110, 0b00001, 0b00001, 0b11110),
    "6": (0b01110, 0b10000, 0b10000, 0b11110, 0b10001, 0b10001, 0b01110),
    "0": (0b01110, 0b10001, 0b10011, 0b10101, 0b11001, 0b10001, 0b01110),
    "C": (0b01110, 0b10001, 0b10000, 0b10000, 0b10000, 0b10001, 0b01110),
    "N": (0b10001, 0b11001, 0b10101, 0b10011, 0b10001, 0b10001, 0b10001),
    "R": (0b11110, 0b10001, 0b10001, 0b11110, 0b10100, 0b10010, 0b10001),
    "O": (0b01110, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01110),
    "P": (0b11110, 0b10001, 0b10001, 0b11110, 0b10000, 0b10000, 0b10000),
    "D": (0b11100, 0b10010, 0b10001, 0b10001, 0b10001, 0b10010, 0b11100),
    "-": (0b00000, 0b00000, 0b00000, 0b11111, 0b00000, 0b00000, 0b00000),
}

# ---------------------------------------------------------------------------
# Clean-Room PowerPC 360 Mini-Assembler
# ---------------------------------------------------------------------------


def _s16(v: int) -> int:
    if not -32768 <= v <= 32767:
        raise ValueError(f"signed 16-bit immediate out of range: {v}")
    return v & 0xFFFF


def _u16(v: int) -> int:
    if not 0 <= v <= 0xFFFF:
        raise ValueError(f"unsigned 16-bit immediate out of range: {v}")
    return v & 0xFFFF


def _reg(r: int) -> int:
    if not 0 <= r <= 31:
        raise ValueError(f"register out of range: {r}")
    return r


class PPCAssembler:
    """Minimal clean-room big-endian PowerPC 360 instruction encoder."""

    def __init__(self, base_va: int) -> None:
        self.base_va = base_va
        self.words: list[int] = []
        self.labels: dict[str, int] = {}
        self._fixups: list[tuple[int, str, str]] = []  # (word_idx, kind, target)
        self.functions: list[tuple[int, int]] = []  # (start_va, insn_count)

    @property
    def pc(self) -> int:
        return self.base_va + len(self.words) * 4

    def emit(self, word: int) -> None:
        self.words.append(word & 0xFFFFFFFF)

    def label(self, name: str) -> None:
        if name in self.labels:
            raise ValueError(f"duplicate label: {name}")
        self.labels[name] = self.pc

    def define_external(self, name: str, va: int) -> None:
        self.labels[name] = va

    # --- D-form ---
    def _d(self, op: int, rt: int, ra: int, imm: int) -> None:
        self.emit((op << 26) | (_reg(rt) << 21) | (_reg(ra) << 16) | (imm & 0xFFFF))

    def addi(self, rt: int, ra: int, si: int) -> None:
        self._d(14, rt, ra, _s16(si))

    def addis(self, rt: int, ra: int, si: int) -> None:
        self._d(15, rt, ra, _s16(si))

    def li(self, rt: int, si: int) -> None:
        self.addi(rt, 0, si)

    def lis(self, rt: int, si: int) -> None:
        self.addis(rt, 0, si)

    def li32(self, rt: int, val: int) -> None:
        val &= 0xFFFFFFFF
        hi = (val >> 16) & 0xFFFF
        lo = val & 0xFFFF
        if hi == 0 and lo < 0x8000:
            self.li(rt, lo)
        elif hi == 0xFFFF and lo >= 0x8000:
            self.li(rt, lo - 0x10000)
        else:
            hi_s = hi - 0x10000 if hi >= 0x8000 else hi
            self.lis(rt, hi_s)
            if lo:
                self.ori(rt, rt, lo)

    def ori(self, ra: int, rs: int, ui: int) -> None:
        self._d(24, rs, ra, _u16(ui))

    def oris(self, ra: int, rs: int, ui: int) -> None:
        self._d(25, rs, ra, _u16(ui))

    def xori(self, ra: int, rs: int, ui: int) -> None:
        self._d(26, rs, ra, _u16(ui))

    def andi_(self, ra: int, rs: int, ui: int) -> None:
        self._d(28, rs, ra, _u16(ui))

    def mulli(self, rt: int, ra: int, si: int) -> None:
        self._d(7, rt, ra, _s16(si))

    def cmpwi(self, ra: int, si: int, bf: int = 0) -> None:
        self.emit((11 << 26) | (bf << 23) | (_reg(ra) << 16) | _s16(si))

    def cmplwi(self, ra: int, ui: int, bf: int = 0) -> None:
        self.emit((10 << 26) | (bf << 23) | (_reg(ra) << 16) | _u16(ui))

    def lwz(self, rt: int, d: int, ra: int) -> None:
        self._d(32, rt, ra, _s16(d))

    def lbz(self, rt: int, d: int, ra: int) -> None:
        self._d(34, rt, ra, _s16(d))

    def stw(self, rs: int, d: int, ra: int) -> None:
        self._d(36, rs, ra, _s16(d))

    def stwu(self, rs: int, d: int, ra: int) -> None:
        self._d(37, rs, ra, _s16(d))

    def lhz(self, rt: int, d: int, ra: int) -> None:
        self._d(40, rt, ra, _s16(d))

    def lha(self, rt: int, d: int, ra: int) -> None:
        self._d(42, rt, ra, _s16(d))

    # --- X/XO-form (op 31) ---
    def _x(self, op: int, a: int, b: int, c: int, xo: int, rc: int = 0) -> None:
        self.emit(
            (op << 26)
            | (_reg(a) << 21)
            | (_reg(b) << 16)
            | (_reg(c) << 11)
            | (xo << 1)
            | (rc & 1)
        )

    def add(self, rt: int, ra: int, rb: int) -> None:
        self._x(31, rt, ra, rb, 266)

    def subf(self, rt: int, ra: int, rb: int) -> None:
        """rt = rb - ra"""
        self._x(31, rt, ra, rb, 40)

    def sub(self, rt: int, ra: int, rb: int) -> None:
        """rt = ra - rb"""
        self.subf(rt, rb, ra)

    def mullw(self, rt: int, ra: int, rb: int) -> None:
        self._x(31, rt, ra, rb, 235)

    def or_(self, ra: int, rs: int, rb: int) -> None:
        self._x(31, rs, ra, rb, 444)

    def mr(self, ra: int, rs: int) -> None:
        self.or_(ra, rs, rs)

    def and_(self, ra: int, rs: int, rb: int) -> None:
        self._x(31, rs, ra, rb, 28)

    def xor(self, ra: int, rs: int, rb: int) -> None:
        self._x(31, rs, ra, rb, 316)

    def srw(self, ra: int, rs: int, rb: int) -> None:
        self._x(31, rs, ra, rb, 536)

    def srawi(self, ra: int, rs: int, sh: int) -> None:
        self._x(31, rs, ra, sh, 824)

    def cmpw(self, ra: int, rb: int, bf: int = 0) -> None:
        self.emit((31 << 26) | (bf << 23) | (_reg(ra) << 16) | (_reg(rb) << 11) | (0 << 1))

    def cmplw(self, ra: int, rb: int, bf: int = 0) -> None:
        self.emit((31 << 26) | (bf << 23) | (_reg(ra) << 16) | (_reg(rb) << 11) | (32 << 1))

    def lbzx(self, rt: int, ra: int, rb: int) -> None:
        self._x(31, rt, ra, rb, 87)

    def stwx(self, rs: int, ra: int, rb: int) -> None:
        self._x(31, rs, ra, rb, 151)

    def mflr(self, rt: int) -> None:
        self.emit((31 << 26) | (_reg(rt) << 21) | (8 << 16) | (339 << 1))

    def mtlr(self, rs: int) -> None:
        self.emit((31 << 26) | (_reg(rs) << 21) | (8 << 16) | (467 << 1))

    def mtctr(self, rs: int) -> None:
        self.emit((31 << 26) | (_reg(rs) << 21) | (9 << 16) | (467 << 1))

    # --- M-form ---
    def rlwinm(self, ra: int, rs: int, sh: int, mb: int, me: int) -> None:
        self.emit(
            (21 << 26)
            | (_reg(rs) << 21)
            | (_reg(ra) << 16)
            | ((sh & 31) << 11)
            | ((mb & 31) << 6)
            | ((me & 31) << 1)
        )

    def rlwimi(self, ra: int, rs: int, sh: int, mb: int, me: int) -> None:
        self.emit(
            (20 << 26)
            | (_reg(rs) << 21)
            | (_reg(ra) << 16)
            | ((sh & 31) << 11)
            | ((mb & 31) << 6)
            | ((me & 31) << 1)
        )

    def slwi(self, ra: int, rs: int, n: int) -> None:
        self.rlwinm(ra, rs, n, 0, 31 - n)

    def srwi(self, ra: int, rs: int, n: int) -> None:
        self.rlwinm(ra, rs, 32 - n, n, 31)

    def clrlwi(self, ra: int, rs: int, n: int) -> None:
        self.rlwinm(ra, rs, 0, n, 31)

    # --- Branches ---
    def b(self, target: str) -> None:
        self._fixups.append((len(self.words), "b", target))
        self.emit(18 << 26)

    def bl(self, target: str) -> None:
        self._fixups.append((len(self.words), "bl", target))
        self.emit((18 << 26) | 1)

    def _bc(self, bo: int, bi: int, target: str) -> None:
        self._fixups.append((len(self.words), f"bc:{bo}:{bi}", target))
        self.emit((16 << 26) | (bo << 21) | (bi << 16))

    def beq(self, target: str) -> None:
        self._bc(12, 2, target)

    def bne(self, target: str) -> None:
        self._bc(4, 2, target)

    def blt(self, target: str) -> None:
        self._bc(12, 0, target)

    def bge(self, target: str) -> None:
        self._bc(4, 0, target)

    def bgt(self, target: str) -> None:
        self._bc(12, 1, target)

    def ble(self, target: str) -> None:
        self._bc(4, 1, target)

    def bdnz(self, target: str) -> None:
        self._bc(16, 0, target)

    def blr(self) -> None:
        self.emit((19 << 26) | (20 << 21) | (16 << 1))

    def resolve(self) -> bytes:
        for idx, kind, target in self._fixups:
            if target not in self.labels:
                raise ValueError(f"undefined branch target: {target}")
            src_va = self.base_va + idx * 4
            dst_va = self.labels[target]
            disp = dst_va - src_va
            if disp & 3:
                raise ValueError(f"misaligned branch target {target}: {dst_va:#x}")
            if kind in ("b", "bl"):
                if not -(1 << 25) <= disp < (1 << 25):
                    raise ValueError(f"branch out of range: {target}")
                lk = 1 if kind == "bl" else 0
                self.words[idx] = (18 << 26) | (disp & 0x03FFFFFC) | lk
            elif kind.startswith("bc:"):
                _, bo_s, bi_s = kind.split(":")
                if not -(1 << 15) <= disp < (1 << 15):
                    raise ValueError(f"conditional branch out of range: {target}")
                self.words[idx] = (
                    (16 << 26)
                    | (int(bo_s) << 21)
                    | (int(bi_s) << 16)
                    | (disp & 0xFFFC)
                )
            else:
                raise ValueError(f"unknown fixup kind: {kind}")
        return b"".join(struct.pack(">I", w) for w in self.words)


# ---------------------------------------------------------------------------
# Demo Program Assembly (100% Clean-Room Original PowerPC 360 Code)
# ---------------------------------------------------------------------------


def build_demo_program() -> tuple[bytes, list[tuple[int, int]], dict[str, tuple[int, int]]]:
    """Assemble the clean-room visual demo and return (.text_code, pdata, import_addrs).

    import_addrs maps symbol_name -> (value_va, thunk_va).
    """
    asm = PPCAssembler(TEXT_VA)
    import_addrs: dict[str, tuple[int, int]] = {}
    for i, (_lib, _ord, sym) in enumerate(IMPORTS):
        val_va = IMP_VAL_BASE_VA + i * 4
        thunk_va = THUNK_BASE_VA + i * 16
        import_addrs[sym] = (val_va, thunk_va)
        asm.define_external(sym, thunk_va)

    # =======================================================================
    # Function 0: demo_main (Entry Point at TEXT_VA = 0x82001000)
    #
    # Callee-saved register allocation in demo_main:
    #   r14 = ring_va         (virtual address of 64 KiB GPU ring buffer)
    #   r15 = fb_base_va      (virtual address of 512 KiB physical fb block)
    #   r16 = wptr_dwords     (ring write pointer in dwords, 0..0x3FFF)
    #   r17 = frame_counter   (0, 1, 2, ...)
    #   r18 = palette_phase   (accumulated color phase, shifted by buttons)
    #   r19 = orb_dx          (thumbstick X offset, -48..+48)
    #   r20 = orb_dy          (thumbstick Y offset, -28..+28)
    #   r21 = sin_lut_va      (RDATA sin_lut[256])
    #   r22 = data_base_va    (DATA_VA = 0x82003000)
    #   r23 = gpu_mmio_base   (0x7FC80000)
    #   r24 = cur_fb_va       (active backbuffer VA for this frame)
    #   r25 = buttons_held    (controller button bitmask)
    # =======================================================================
    main_start = asm.pc
    asm.label("demo_main")
    asm.mflr(0)
    asm.stwu(1, -0xA0, 1)
    asm.stw(0, 0xA8, 1)

    asm.li32(21, SIN_LUT_VA)
    asm.li32(22, DATA_VA)
    asm.li32(23, GPU_MMIO_BASE)

    # Allocate 64 KiB physical ring buffer: MmAllocatePhysicalMemory(0, 0x10000, 0x404)
    asm.li(3, 0)
    asm.li32(4, RING_ALLOC_SIZE)
    asm.li(5, 0x0404)  # kXPageReadWrite | kXPageWriteCombine
    asm.bl("MmAllocatePhysicalMemory")
    asm.mr(14, 3)

    # Allocate 4 KiB read-pointer writeback page
    asm.li(3, 0)
    asm.li32(4, RPTR_ALLOC_SIZE)
    asm.li(5, 0x0404)
    asm.bl("MmAllocatePhysicalMemory")
    asm.mr(26, 3)

    # Allocate 512 KiB physical block for double-buffered 320x180 front buffers
    asm.li(3, 0)
    asm.li32(4, FB_ALLOC_SIZE)
    asm.li(5, 0x0404)
    asm.bl("MmAllocatePhysicalMemory")
    asm.mr(15, 3)

    # Translate ring buffer & rptr writeback VAs to physical addresses
    asm.mr(3, 14)
    asm.bl("MmGetPhysicalAddress")
    asm.li(4, RING_SIZE_LOG2)
    asm.bl("VdInitializeRingBuffer")

    asm.mr(3, 26)
    asm.bl("MmGetPhysicalAddress")
    asm.li(4, 6)  # block_size_log2 = 6 (standard)
    asm.bl("VdEnableRingBufferRPtrWriteBack")

    # Initialize loop state
    asm.li(16, 0)  # wptr_dwords = 0
    asm.li(17, 0)  # frame = 0
    asm.li(18, 0)  # palette_phase = 0
    asm.li(19, 0)  # orb_dx = 0
    asm.li(20, 0)  # orb_dy = 0
    asm.li(25, 0)  # buttons = 0

    # --- Main 60 FPS Render Loop ---
    asm.label("frame_loop")

    # 1. Poll controller input (user 0, gamepad flag = 1)
    asm.li(3, 0)
    asm.li(4, 1)
    asm.addi(5, 22, INPUT_STATE_VA - DATA_VA)
    asm.bl("XamInputGetState")
    asm.cmpwi(3, 0)
    asm.bne("input_none")

    # Connected: read buttons (u16 at +4), thumb_lx (i16 at +8), thumb_ly (i16 at +10)
    asm.lhz(25, (INPUT_STATE_VA - DATA_VA) + 4, 22)
    asm.lha(19, (INPUT_STATE_VA - DATA_VA) + 8, 22)
    asm.srawi(19, 19, 9)  # -64..+63
    asm.lha(20, (INPUT_STATE_VA - DATA_VA) + 10, 22)
    asm.srawi(20, 20, 10)  # -32..+31
    asm.li(3, 0)
    asm.sub(20, 3, 20)  # invert Y so stick-up moves orb up
    asm.cmpwi(25, 0)
    asm.beq("input_done")
    asm.addi(18, 18, 3)  # holding any button accelerates color cycling
    asm.b("input_done")

    asm.label("input_none")
    asm.li(25, 0)
    asm.li(19, 0)
    asm.li(20, 0)

    asm.label("input_done")

    # 2. Select double buffer: cur_fb_va = fb_base_va + ((frame & 1) ? FB1_OFFSET : 0)
    asm.andi_(3, 17, 1)
    asm.mr(24, 15)
    asm.beq("use_fb0")
    asm.addis(24, 24, FB1_OFFSET >> 16)
    asm.label("use_fb0")

    # 3. Render animated plasma background: render_plasma(fb_va, frame, pal_phase, sin_lut)
    asm.mr(3, 24)
    asm.mr(4, 17)
    asm.mr(5, 18)
    asm.mr(6, 21)
    asm.bl("render_plasma")

    # 4. Draw centered translucent card + border + animated progress bar
    asm.mr(3, 24)
    asm.mr(4, 17)
    asm.mr(5, 21)
    asm.bl("draw_card")

    # 5. Draw crisp bitmap text: "METAL360" (scale 3) and "CLEAN-ROOM DEMO" (scale 2)
    # "METAL360": 8 chars * (5+1)*3 - 3 = 141 px wide -> x = (320-141)//2 = 89, y = 60
    # Drop shadow first (dark navy), then crisp white foreground
    asm.mr(3, 24)
    asm.li32(4, STR_TITLE_VA)
    asm.li(5, 91)
    asm.li(6, 62)
    asm.li(7, 3)
    asm.li32(8, 0xFF141820)  # ABGR dark shadow
    asm.bl("draw_string")

    asm.mr(3, 24)
    asm.li32(4, STR_TITLE_VA)
    asm.li(5, 89)
    asm.li(6, 60)
    asm.li(7, 3)
    asm.li32(8, 0xFFF8FCFF)  # ABGR crisp white
    asm.bl("draw_string")

    # "CLEAN-ROOM DEMO": 15 chars * (5+1)*2 - 2 = 178 px wide -> x = 71, y = 90
    asm.mr(3, 24)
    asm.li32(4, STR_SUB_VA)
    asm.li(5, 71)
    asm.li(6, 90)
    asm.li(7, 2)
    asm.li32(8, 0xFFFFE666)  # ABGR luminous cyan-aqua (B=FF, G=E6, R=66)
    asm.bl("draw_string")

    # 6. Draw orbiting glowing diamond orb (autonomous Lissajous + thumbstick offset)
    # cx = 160 + ((sin_lut[(frame*2)&255] - 128) * 110 >> 7) + orb_dx
    asm.slwi(3, 17, 1)
    asm.andi_(3, 3, 0xFF)
    asm.lbzx(3, 21, 3)
    asm.addi(3, 3, -128)
    asm.mulli(3, 3, 110)
    asm.srawi(3, 3, 7)
    asm.addi(3, 3, 160)
    asm.add(4, 3, 19)  # r4 = cx

    # cy = 90 + ((sin_lut[(frame*3 + 64)&255] - 128) * 68 >> 7) + orb_dy
    asm.mulli(3, 17, 3)
    asm.addi(3, 3, 64)
    asm.andi_(3, 3, 0xFF)
    asm.lbzx(3, 21, 3)
    asm.addi(3, 3, -128)
    asm.mulli(3, 3, 68)
    asm.srawi(3, 3, 7)
    asm.addi(3, 3, 90)
    asm.add(5, 3, 20)  # r5 = cy

    # radius = 10 (or 14 if any gamepad button pressed)
    asm.li(6, 10)
    asm.cmpwi(25, 0)
    asm.beq("orb_normal_r")
    asm.li(6, 14)
    asm.label("orb_normal_r")
    asm.mr(3, 24)
    asm.bl("draw_orb")

    # 7. Patch TextureFetch dword_1 base_address = (cur_fb_va & ~0xFFF) | format/endian
    #    format = k_8_8_8_8 (6), endianness = k8in32 (2 << 6 = 0x80) -> low 12 bits = 0x86
    asm.rlwinm(3, 24, 0, 0, 19)  # cur_fb_va & 0xFFFFF000
    asm.ori(3, 3, 0x0086)
    asm.stw(3, (FETCH_BUF_VA - DATA_VA) + 4, 22)
    asm.stw(24, SWAP_FB_VA - DATA_VA, 22)

    # 8. Call VdSwap(ring_slot, &fetch, 0, 0, 0, &fb_va, &fmt, &cs, &w, &h)
    #    Stack args (slot 8 & 9): 0x54(r1) = &w, 0x5C(r1) = &h
    asm.addi(11, 22, SWAP_W_VA - DATA_VA)
    asm.stw(11, 0x54, 1)
    asm.addi(11, 22, SWAP_H_VA - DATA_VA)
    asm.stw(11, 0x5C, 1)

    asm.slwi(3, 16, 2)            # wptr_dwords * 4
    asm.add(3, 14, 3)             # r3 = ring_va + wptr_bytes
    asm.addi(4, 22, FETCH_BUF_VA - DATA_VA)
    asm.li(5, 0)
    asm.li(6, 0)
    asm.li(7, 0)
    asm.addi(8, 22, SWAP_FB_VA - DATA_VA)
    asm.addi(9, 22, SWAP_FMT_VA - DATA_VA)
    asm.addi(10, 22, SWAP_CS_VA - DATA_VA)
    asm.bl("VdSwap")

    # 9. Advance CP_RB_WPTR by 64 dwords (256 bytes) and write GPU MMIO register
    asm.addi(16, 16, 64)
    asm.andi_(16, 16, RING_DWORDS_MASK)
    asm.stw(16, CP_RB_WPTR_OFF, 23)

    # 10. Sleep cleanly (~14 ms) via alertable KeDelayExecutionThread to hit ~60 FPS
    #     without busy-spinning and respond immediately to shutdown.
    asm.li(3, 0)  # KernelMode
    asm.li(4, 1)  # alertable = true
    asm.addi(5, 22, DELAY_INT_VA - DATA_VA)
    asm.bl("KeDelayExecutionThread")

    # Advance frame & gentle color phase
    asm.addi(17, 17, 1)
    asm.addi(18, 18, 1)
    asm.b("frame_loop")

    asm.functions.append((main_start, (asm.pc - main_start) // 4))

    # =======================================================================
    # Function 1: render_plasma(r3=fb_va, r4=frame, r5=pal_phase, r6=sin_lut)
    #
    # Fills 320x180 pixels with a vibrant animated 3-wave plasma gradient.
    # Uses only volatile registers (r3-r12) + CTR so no stack frame needed!
    # =======================================================================
    plasma_start = asm.pc
    asm.label("render_plasma")
    # Save non-volatile registers we touch: r27..r31
    asm.stwu(1, -0x30, 1)
    asm.stw(27, 0x10, 1)
    asm.stw(28, 0x14, 1)
    asm.stw(29, 0x18, 1)
    asm.stw(30, 0x1C, 1)
    asm.stw(31, 0x20, 1)

    # r3 = dst ptr (walks with stwu, starts at fb_va - 4)
    asm.addi(3, 3, -4)
    asm.slwi(27, 4, 1)      # r27 = t2 = frame * 2
    asm.li(28, 0)           # r28 = y = 0

    asm.label("plasma_y_loop")
    # sy = sin_lut[(y*2 + t2) & 255] -> r29
    asm.slwi(7, 28, 1)
    asm.add(7, 7, 27)
    asm.andi_(7, 7, 0xFF)
    asm.lbzx(29, 6, 7)

    # diag_base = y + frame -> r30 (x will be added each pixel)
    asm.add(30, 28, 4)

    # x_phase_base = frame -> r31
    asm.mr(31, 4)

    # Inner loop: 320 pixels via CTR
    asm.li(7, FRAME_W)
    asm.mtctr(7)
    asm.li(8, 0)  # r8 = x = 0

    asm.label("plasma_x_loop")
    # sx = sin_lut[(x*2 + frame) & 255]
    asm.slwi(9, 8, 1)
    asm.add(9, 9, 31)
    asm.andi_(9, 9, 0xFF)
    asm.lbzx(9, 6, 9)

    # sd = sin_lut[(x + y + frame) & 255]
    asm.add(10, 8, 30)
    asm.andi_(10, 10, 0xFF)
    asm.lbzx(10, 6, 10)

    # v = ((sx + sy + sd) >> 2) + pal_phase
    asm.add(9, 9, 29)
    asm.add(9, 9, 10)
    asm.srwi(9, 9, 2)
    asm.add(9, 9, 5)

    # R = sin_lut[(v) & 255]
    asm.andi_(10, 9, 0xFF)
    asm.lbzx(11, 6, 10)  # r11 = R (0..255)

    # G = sin_lut[(v + 85) & 255]
    asm.addi(10, 9, 85)
    asm.andi_(10, 10, 0xFF)
    asm.lbzx(12, 6, 10)  # r12 = G

    # B = sin_lut[(v + 170) & 255]
    asm.addi(10, 9, 170)
    asm.andi_(10, 10, 0xFF)
    asm.lbzx(10, 6, 10)  # r10 = B

    # Pack ABGR8888 (with k8in32 byte-swap -> host RGBA8: byte0=R, byte1=G, byte2=B, byte3=A):
    # word = 0xFF000000 | (B << 16) | (G << 8) | R
    asm.oris(11, 11, 0xFF00)
    asm.rlwimi(11, 12, 8, 16, 23)
    asm.rlwimi(11, 10, 16, 8, 15)

    asm.stwu(11, 4, 3)
    asm.addi(8, 8, 1)
    asm.bdnz("plasma_x_loop")

    asm.addi(28, 28, 1)
    asm.cmpwi(28, FRAME_H)
    asm.blt("plasma_y_loop")

    asm.lwz(27, 0x10, 1)
    asm.lwz(28, 0x14, 1)
    asm.lwz(29, 0x18, 1)
    asm.lwz(30, 0x1C, 1)
    asm.lwz(31, 0x20, 1)
    asm.addi(1, 1, 0x30)
    asm.blr()
    asm.functions.append((plasma_start, (asm.pc - plasma_start) // 4))

    # =======================================================================
    # Function 2: draw_card(r3=fb_va, r4=frame, r5=sin_lut)
    #
    # Darkens a sleek centered card (x=54..265, y=46..133), draws a luminous
    # 2px cyan/violet border, and draws an animated rainbow progress bar!
    # =======================================================================
    card_start = asm.pc
    asm.label("draw_card")
    asm.stwu(1, -0x20, 1)
    asm.stw(27, 0x10, 1)
    asm.stw(28, 0x14, 1)
    asm.stw(29, 0x18, 1)

    # Card bounds: x in [54, 265] (w=212), y in [46, 133] (h=88)
    asm.li(6, 46)  # y = 46
    asm.label("card_y_loop")
    asm.mulli(7, 6, FRAME_STRIDE)
    asm.add(7, 3, 7)       # row_ptr = fb_va + y * 1280
    asm.addi(7, 7, 54 * 4)  # ptr at x=54

    # Check if top/bottom border (y < 48 or y >= 132)
    asm.li(27, 0)
    asm.cmpwi(6, 48)
    asm.blt("card_is_hborder")
    asm.cmpwi(6, 132)
    asm.blt("card_not_hborder")
    asm.label("card_is_hborder")
    asm.li(27, 1)
    asm.label("card_not_hborder")

    asm.li(8, 212)  # width
    asm.mtctr(8)
    asm.li(9, 0)    # dx = 0
    asm.li32(28, 0xFF423018)  # dark navy tint (ABGR: A=FF, B=42, G=30, R=18)
    asm.li32(29, 0xFFFFD840)  # bright cyan border (ABGR: A=FF, B=FF, G=D8, R=40)

    asm.label("card_x_loop")
    # Border if hborder != 0 or dx < 2 or dx >= 210
    asm.cmpwi(27, 0)
    asm.bne("card_draw_border")
    asm.cmpwi(9, 2)
    asm.blt("card_draw_border")
    asm.cmpwi(9, 210)
    asm.bge("card_draw_border")

    # Translucent dark glass: (bg >> 2) & 0x003F3F3F + tint
    asm.lwz(10, 0, 7)
    asm.srwi(10, 10, 2)
    asm.li32(11, 0x003F3F3F)
    asm.and_(10, 10, 11)
    asm.add(10, 10, 28)
    asm.stw(10, 0, 7)
    asm.b("card_next_x")

    asm.label("card_draw_border")
    asm.stw(29, 0, 7)

    asm.label("card_next_x")
    asm.addi(7, 7, 4)
    asm.addi(9, 9, 1)
    asm.bdnz("card_x_loop")

    asm.addi(6, 6, 1)
    asm.cmpwi(6, 134)
    asm.blt("card_y_loop")

    # Animated rainbow pulse bar at x in [72, 247] (w=176), y in [114, 120] (h=7)
    asm.li(6, 114)
    asm.label("bar_y_loop")
    asm.mulli(7, 6, FRAME_STRIDE)
    asm.add(7, 3, 7)
    asm.addi(7, 7, 72 * 4)

    asm.li(8, 176)
    asm.mtctr(8)
    asm.li(9, 0)  # dx = 0
    asm.slwi(27, 4, 2)  # frame * 4 (fast smooth shimmer)

    asm.label("bar_x_loop")
    asm.add(10, 9, 27)
    asm.andi_(11, 10, 0xFF)
    asm.lbzx(11, 5, 11)  # R
    asm.addi(12, 10, 85)
    asm.andi_(12, 12, 0xFF)
    asm.lbzx(12, 5, 12)  # G
    asm.addi(10, 10, 170)
    asm.andi_(10, 10, 0xFF)
    asm.lbzx(10, 5, 10)  # B

    asm.oris(11, 11, 0xFF00)
    asm.rlwimi(11, 12, 8, 16, 23)
    asm.rlwimi(11, 10, 16, 8, 15)
    asm.stw(11, 0, 7)

    asm.addi(7, 7, 4)
    asm.addi(9, 9, 1)
    asm.bdnz("bar_x_loop")

    asm.addi(6, 6, 1)
    asm.cmpwi(6, 121)
    asm.blt("bar_y_loop")

    asm.lwz(27, 0x10, 1)
    asm.lwz(28, 0x14, 1)
    asm.lwz(29, 0x18, 1)
    asm.addi(1, 1, 0x20)
    asm.blr()
    asm.functions.append((card_start, (asm.pc - card_start) // 4))

    # =======================================================================
    # Function 3: draw_string(r3=fb_va, r4=str_va, r5=x, r6=y, r7=scale, r8=color)
    #
    # Draws a 0xFF-terminated string of glyph indices using FONT_DATA_VA (5x7).
    # =======================================================================
    str_start = asm.pc
    asm.label("draw_string")
    asm.stwu(1, -0x30, 1)
    asm.stw(27, 0x10, 1)
    asm.stw(28, 0x14, 1)
    asm.stw(29, 0x18, 1)
    asm.stw(30, 0x1C, 1)
    asm.stw(31, 0x20, 1)

    asm.li32(27, FONT_DATA_VA)  # r27 = font base

    asm.label("str_char_loop")
    asm.lbz(9, 0, 4)        # glyph index
    asm.cmpwi(9, 0xFF)
    asm.beq("str_done")
    asm.addi(4, 4, 1)

    # glyph_ptr = font_base + glyph_idx * 8
    asm.slwi(9, 9, 3)
    asm.add(28, 27, 9)  # r28 = glyph row pointer

    asm.li(29, 0)  # gy = 0..6
    asm.label("str_gy_loop")
    asm.lbzx(30, 28, 29)  # r30 = 5-bit row mask (bit 4 = leftmost pixel)

    asm.li(31, 0)  # gx = 0..4
    asm.label("str_gx_loop")
    # Test bit (4 - gx): shift right by (4 - gx), mask bit 0
    asm.li(9, 4)
    asm.sub(9, 9, 31)
    asm.srw(9, 30, 9)
    asm.andi_(9, 9, 1)
    asm.beq("str_skip_px")

    # Fill scale x scale block at (x + gx*scale, y + gy*scale)
    asm.mullw(9, 31, 7)
    asm.add(9, 5, 9)     # px0 = x + gx * scale
    asm.mullw(10, 29, 7)
    asm.add(10, 6, 10)   # py0 = y + gy * scale

    asm.li(11, 0)  # sy = 0..scale-1
    asm.label("str_sy_loop")
    asm.add(12, 10, 11)
    asm.mulli(12, 12, FRAME_STRIDE)
    asm.add(12, 3, 12)
    asm.slwi(0, 9, 2)
    asm.add(12, 12, 0)  # row ptr at (px0, py0 + sy)

    asm.mtctr(7)
    asm.label("str_sx_loop")
    asm.stw(8, 0, 12)
    asm.addi(12, 12, 4)
    asm.bdnz("str_sx_loop")

    asm.addi(11, 11, 1)
    asm.cmpw(11, 7)
    asm.blt("str_sy_loop")

    asm.label("str_skip_px")
    asm.addi(31, 31, 1)
    asm.cmpwi(31, 5)
    asm.blt("str_gx_loop")

    asm.addi(29, 29, 1)
    asm.cmpwi(29, 7)
    asm.blt("str_gy_loop")

    # Advance x by 6 * scale
    asm.mulli(9, 7, 6)
    asm.add(5, 5, 9)
    asm.b("str_char_loop")

    asm.label("str_done")
    asm.lwz(27, 0x10, 1)
    asm.lwz(28, 0x14, 1)
    asm.lwz(29, 0x18, 1)
    asm.lwz(30, 0x1C, 1)
    asm.lwz(31, 0x20, 1)
    asm.addi(1, 1, 0x30)
    asm.blr()
    asm.functions.append((str_start, (asm.pc - str_start) // 4))

    # =======================================================================
    # Function 4: draw_orb(r3=fb_va, r4=cx, r5=cy, r6=radius)
    #
    # Draws a glowing diamond-star orb with white core and gold-amber halo.
    # =======================================================================
    orb_start = asm.pc
    asm.label("draw_orb")
    asm.stwu(1, -0x20, 1)
    asm.stw(27, 0x10, 1)
    asm.stw(28, 0x14, 1)
    asm.stw(29, 0x18, 1)

    # dy from -radius to +radius
    asm.li(7, 0)
    asm.sub(7, 7, 6)  # r7 = dy = -radius

    asm.label("orb_dy_loop")
    asm.add(8, 5, 7)  # py = cy + dy
    asm.cmpwi(8, 0)
    asm.blt("orb_next_dy")
    asm.cmpwi(8, FRAME_H)
    asm.bge("orb_next_dy")

    # abs(dy) -> r27
    asm.mr(27, 7)
    asm.cmpwi(27, 0)
    asm.bge("orb_dy_pos")
    asm.li(9, 0)
    asm.sub(27, 9, 27)
    asm.label("orb_dy_pos")

    # row_base = fb_va + py * FRAME_STRIDE -> r28
    asm.mulli(28, 8, FRAME_STRIDE)
    asm.add(28, 3, 28)

    # dx from -radius to +radius
    asm.li(9, 0)
    asm.sub(9, 9, 6)  # r9 = dx = -radius

    asm.label("orb_dx_loop")
    asm.add(10, 4, 9)  # px = cx + dx
    asm.cmpwi(10, 0)
    asm.blt("orb_next_dx")
    asm.cmpwi(10, FRAME_W)
    asm.bge("orb_next_dx")

    # abs(dx) -> r11
    asm.mr(11, 9)
    asm.cmpwi(11, 0)
    asm.bge("orb_dx_pos")
    asm.li(12, 0)
    asm.sub(11, 12, 11)
    asm.label("orb_dx_pos")

    # dist = abs(dx) + abs(dy)
    asm.add(11, 11, 27)
    asm.cmpw(11, 6)
    asm.bgt("orb_next_dx")

    # Color by distance: inner core white, mid ring gold, outer rim coral-orange
    asm.srwi(12, 6, 1)
    asm.cmpw(11, 12)
    asm.bgt("orb_outer")
    asm.li32(29, 0xFFFFFFFF)  # white core
    asm.b("orb_plot")
    asm.label("orb_outer")
    asm.addi(12, 6, -2)
    asm.cmpw(11, 12)
    asm.bgt("orb_rim")
    asm.li32(29, 0xFF40D8FF)  # ABGR warm gold (R=FF, G=D8, B=40)
    asm.b("orb_plot")
    asm.label("orb_rim")
    asm.li32(29, 0xFF7058FF)  # ABGR coral-magenta glow (R=FF, G=58, B=70)

    asm.label("orb_plot")
    asm.slwi(10, 10, 2)
    asm.stwx(29, 28, 10)

    asm.label("orb_next_dx")
    asm.addi(9, 9, 1)
    asm.cmpw(9, 6)
    asm.ble("orb_dx_loop")

    asm.label("orb_next_dy")
    asm.addi(7, 7, 1)
    asm.cmpw(7, 6)
    asm.ble("orb_dy_loop")

    asm.lwz(27, 0x10, 1)
    asm.lwz(28, 0x14, 1)
    asm.lwz(29, 0x18, 1)
    asm.addi(1, 1, 0x20)
    asm.blr()
    asm.functions.append((orb_start, (asm.pc - orb_start) // 4))

    code = asm.resolve()
    if len(code) > (THUNK_BASE_VA - TEXT_VA):
        raise RuntimeError(f"demo .text ({len(code)} bytes) overlaps import thunks")
    return code, asm.functions, import_addrs


# ---------------------------------------------------------------------------
# PE32 + XEX2 Builder (Unencrypted, Uncompressed)
# ---------------------------------------------------------------------------


def _build_texture_fetch_dwords(width: int, height: int) -> tuple[int, int, int, int, int, int]:
    """Build the 6 dwords of rex::xenos::TextureFetch for linear 8_8_8_8 swap."""
    # dword_0: type=kTexture(2), sign=0, clamp=kClampToEdge(2,2,2), pitch=width>>5, tiled=0
    pitch = width >> 5
    dword_0 = (2 << 0) | (2 << 10) | (2 << 13) | (2 << 16) | (pitch << 22) | (0 << 31)
    # dword_1: format=k_8_8_8_8(6), endianness=k8in32(2), base_address=0 (patched at runtime)
    dword_1 = (6 << 0) | (2 << 6)
    # dword_2: size_2d.width = width - 1, size_2d.height = height - 1
    dword_2 = ((width - 1) & 0x1FFF) | (((height - 1) & 0x1FFF) << 13)
    # dword_3: num_format=0, swizzle=RGBA(0|1<<3|2<<6|3<<9 = 0x688), mag=1, min=1, mip=2
    swizzle_rgba = (0 << 0) | (1 << 3) | (2 << 6) | (3 << 9)
    dword_3 = (swizzle_rgba << 1) | (1 << 19) | (1 << 21) | (2 << 23)
    # dword_4: mip levels 0
    dword_4 = 0
    # dword_5: dimension=k2DOrStacked(1) << 9
    dword_5 = 1 << 9
    return (dword_0, dword_1, dword_2, dword_3, dword_4, dword_5)


def build_pe_image() -> tuple[bytes, dict[str, list[int]]]:
    """Construct the 16 KiB PowerPC big-endian PE32 image and import record map."""
    code, pdata_fns, import_addrs = build_demo_program()
    image = bytearray(IMAGE_SIZE)

    # --- 1. DOS Header (0x00..0x3F) ---
    struct.pack_into("<H", image, 0x00, 0x5A4D)   # e_magic = "MZ"
    image[0x02] = 0x90                            # matches kExecutableMagic 0x00905A4D
    struct.pack_into("<I", image, 0x3C, 0x80)     # e_lfanew = 0x80

    # --- 2. NT Headers (at 0x80) ---
    nt = 0x80
    struct.pack_into("<I", image, nt + 0x00, 0x00004550)  # Signature = "PE\0\0"
    # IMAGE_FILE_HEADER (20 bytes at nt + 4)
    fh = nt + 4
    struct.pack_into(
        "<HHIIIHH",
        image,
        fh,
        0x01F2,  # Machine = IMAGE_FILE_MACHINE_POWERPCBE
        4,       # NumberOfSections (.text, .rdata, .pdata, .data)
        0,       # TimeDateStamp (deterministic)
        0,       # PointerToSymbolTable
        0,       # NumberOfSymbols
        224,     # SizeOfOptionalHeader = IMAGE_SIZEOF_NT_OPTIONAL_HEADER
        0x0102,  # Characteristics = IMAGE_FILE_EXECUTABLE_IMAGE | IMAGE_FILE_32BIT_MACHINE
    )
    # IMAGE_OPTIONAL_HEADER32 (224 bytes at nt + 24)
    opt = nt + 24
    struct.pack_into("<H", image, opt + 0x00, 0x010B)     # Magic = PE32
    struct.pack_into("<I", image, opt + 0x10, TEXT_RVA)   # AddressOfEntryPoint
    struct.pack_into("<I", image, opt + 0x14, TEXT_RVA)   # BaseOfCode
    struct.pack_into("<I", image, opt + 0x18, DATA_RVA)   # BaseOfData
    struct.pack_into("<I", image, opt + 0x1C, IMAGE_BASE) # ImageBase
    struct.pack_into("<I", image, opt + 0x20, SECTION_ALIGN)  # SectionAlignment
    struct.pack_into("<I", image, opt + 0x24, SECTION_ALIGN)  # FileAlignment
    struct.pack_into("<I", image, opt + 0x38, IMAGE_SIZE)     # SizeOfImage
    struct.pack_into("<I", image, opt + 0x3C, SECTION_ALIGN)  # SizeOfHeaders
    struct.pack_into("<H", image, opt + 0x44, 14)         # Subsystem = IMAGE_SUBSYSTEM_XBOX
    struct.pack_into("<I", image, opt + 0x5C, 16)         # NumberOfRvaAndSizes
    # DataDirectory[3] = IMAGE_DIRECTORY_ENTRY_EXCEPTION (.pdata)
    pdata_size = len(pdata_fns) * 8
    struct.pack_into("<II", image, opt + 0x60 + 3 * 8, PDATA_RVA, pdata_size)

    # --- 3. Section Headers (4 x 40 bytes at opt + 224) ---
    sec_off = opt + 224
    sections = [
        (b".text\x00\x00\x00", 0x1000, TEXT_RVA, 0x1000, TEXT_RVA, 0x60000020),
        (b".rdata\x00\x00", 0x0C00, RDATA_RVA, 0x0C00, RDATA_RVA, 0x40000040),
        (b".pdata\x00\x00", 0x0400, PDATA_RVA, 0x0400, PDATA_RVA, 0x40000040),
        (b".data\x00\x00\x00", 0x1000, DATA_RVA, 0x1000, DATA_RVA, 0xC0000040),
    ]
    for idx, (name, vsize, vaddr, rsize, raddr, chars) in enumerate(sections):
        struct.pack_into(
            "<8sIIIIIIHHI",
            image,
            sec_off + idx * 40,
            name,
            vsize,
            vaddr,
            rsize,
            raddr,
            0,
            0,
            0,
            0,
            chars,
        )

    # --- 4. Populate .text (code + import thunks) ---
    image[TEXT_RVA : TEXT_RVA + len(code)] = code

    import_records_by_lib: dict[str, list[int]] = {}
    for lib_name, ordinal, sym in IMPORTS:
        val_va, thunk_va = import_addrs[sym]
        # Value slot in .data: record_type=0 (bits 31..24) | ordinal
        struct.pack_into(">I", image, val_va - IMAGE_BASE, ordinal & 0xFFFF)
        # Thunk slot in .text: record_type=1 (bits 31..24) | ordinal
        struct.pack_into(">I", image, thunk_va - IMAGE_BASE, (1 << 24) | (ordinal & 0xFFFF))
        import_records_by_lib.setdefault(lib_name, []).extend([val_va, thunk_va])

    # --- 5. Populate .rdata (sin_lut, 5x7 font bitmaps, strings) ---
    sin_off = SIN_LUT_VA - IMAGE_BASE
    for i in range(256):
        val = int(round(127.5 + 127.5 * math.sin(2.0 * math.pi * i / 256.0)))
        image[sin_off + i] = max(0, min(255, val))

    font_off = FONT_DATA_VA - IMAGE_BASE
    for g_idx, ch in enumerate(GLYPH_ORDER):
        rows = FONT_5X7[ch]
        for r_idx, bits in enumerate(rows):
            image[font_off + g_idx * 8 + r_idx] = bits

    def _pack_string(va: int, text: str) -> None:
        off = va - IMAGE_BASE
        for i, ch in enumerate(text):
            image[off + i] = GLYPH_ORDER.index(ch)
        image[off + len(text)] = 0xFF

    _pack_string(STR_TITLE_VA, "METAL360")
    _pack_string(STR_SUB_VA, "CLEAN-ROOM DEMO")

    # --- 6. Populate .pdata ---
    pdata_off = PDATA_RVA
    for i, (fn_va, insn_count) in enumerate(pdata_fns):
        # Standard PPC360 RUNTIME_FUNCTION: BeginAddress, flags|FunctionLength(22 bits at bit 8)
        info_word = ((insn_count & 0x3FFFFF) << 8)
        struct.pack_into(">II", image, pdata_off + i * 8, fn_va, info_word)

    # --- 7. Populate .data (VdSwap params + KeDelayExecutionThread interval) ---
    fetch_dwords = _build_texture_fetch_dwords(FRAME_W, FRAME_H)
    for i, dw in enumerate(fetch_dwords):
        struct.pack_into(">I", image, (FETCH_BUF_VA - IMAGE_BASE) + i * 4, dw)

    struct.pack_into(">I", image, SWAP_FB_VA - IMAGE_BASE, 0)
    struct.pack_into(">I", image, SWAP_FMT_VA - IMAGE_BASE, 6)        # TextureFormat::k_8_8_8_8
    struct.pack_into(">I", image, SWAP_CS_VA - IMAGE_BASE, 0)         # RGB
    struct.pack_into(">I", image, SWAP_W_VA - IMAGE_BASE, FRAME_W)
    struct.pack_into(">I", image, SWAP_H_VA - IMAGE_BASE, FRAME_H)
    # -140,000 * 100ns = -14.0 ms relative delay (~60 FPS with render + swap overhead)
    struct.pack_into(">q", image, DELAY_INT_VA - IMAGE_BASE, -140000)

    return bytes(image), import_records_by_lib


def build_xex2() -> bytes:
    """Wrap the clean-room PE image in a valid unencrypted XEX2 executable.

    Uses XEX2 basic (zero-run) compression so the 2 x 64 KiB virtual pages
    (read-only code + read/write data) stay compact (~17 KiB) on disk with
    zero encryption and zero external decompression complexity.
    """
    pe_bytes, import_records_by_lib = build_pe_image()

    # Optional header 1: File Format Info (0x000003FF)
    # encryption = kXEXEncryptionNone (0), compression = kXEXCompressionBasic (1)
    # 2 runs: (CODE_PAGE_DATA_SIZE, CODE_PAGE_ZERO_SIZE), (DATA_PAGE_DATA_SIZE, DATA_PAGE_ZERO_SIZE)
    fmt_blob = struct.pack(
        ">IHHIIII",
        8 + 2 * 8,
        0,  # kXEXEncryptionNone
        1,  # kXEXCompressionBasic
        CODE_PAGE_DATA_SIZE,
        CODE_PAGE_ZERO_SIZE,
        DATA_PAGE_DATA_SIZE,
        DATA_PAGE_ZERO_SIZE,
    )
    payload_bytes = (
        pe_bytes[0:CODE_PAGE_DATA_SIZE]
        + pe_bytes[DATA_RVA : DATA_RVA + DATA_PAGE_DATA_SIZE]
    )

    # Optional header 2: Execution Info (0x00040006) - 24 bytes
    exec_blob = struct.pack(
        ">4I4BI",
        TITLE_ID_INT,  # media_id
        0x00010000,    # version (1.0)
        0x00010000,    # base_version
        TITLE_ID_INT,  # title_id ("M360")
        0,             # platform
        0,             # executable_type
        1,             # disc_number
        1,             # disc_count
        0,             # savegame_id
    )

    # Optional header 3: Import Libraries (0x000103FF)
    lib_order = list(import_records_by_lib.keys())
    str_table = bytearray()
    for name in lib_order:
        str_table.extend(name.encode("ascii") + b"\x00")
        while len(str_table) % 4:
            str_table.append(0)

    imp_blob = bytearray()
    imp_blob.extend(struct.pack(">III", 0, len(str_table), len(lib_order)))
    imp_blob.extend(str_table)
    for idx, name in enumerate(lib_order):
        recs = import_records_by_lib[name]
        lib_hdr = bytearray(0x28)
        struct.pack_into(">I", lib_hdr, 0x00, 0x28 + 4 * len(recs))
        struct.pack_into(">I", lib_hdr, 0x18, idx + 1)  # library id
        struct.pack_into(">H", lib_hdr, 0x24, idx)      # name_index
        struct.pack_into(">H", lib_hdr, 0x26, len(recs))
        imp_blob.extend(lib_hdr)
        for rec in recs:
            imp_blob.extend(struct.pack(">I", rec))
    struct.pack_into(">I", imp_blob, 0, len(imp_blob))

    opt_entries: list[tuple[int, bytes | None, int]] = [
        (0x000003FF, fmt_blob, 0),         # FileFormatInfo
        (0x00010100, None, TEXT_VA),       # EntryPoint (inline)
        (0x00010201, None, IMAGE_BASE),    # ImageBaseAddress (inline)
        (0x00020200, None, 0x00010000),    # DefaultStackSize = 64 KiB (inline)
        (0x00030000, None, 0),             # SystemFlags (inline)
        (0x00040006, exec_blob, 0),        # ExecutionInfo
        (0x000103FF, bytes(imp_blob), 0),  # ImportLibraries
    ]

    header = bytearray(0x18 + len(opt_entries) * 8)
    header[0:4] = b"XE" + b"X2"
    struct.pack_into(">I", header, 0x04, 0x00000001)  # kXEXModuleTitle
    struct.pack_into(">I", header, 0x14, len(opt_entries))

    for i, (key, blob, val) in enumerate(opt_entries):
        struct.pack_into(">I", header, 0x18 + i * 8, key)
        if blob is None:
            struct.pack_into(">I", header, 0x18 + i * 8 + 4, val)
        else:
            while len(header) % 4:
                header.append(0)
            struct.pack_into(">I", header, 0x18 + i * 8 + 4, len(header))
            header.extend(blob)

    while len(header) % 4:
        header.append(0)

    # XEX2 Security Info: 0x184 bytes fixed + 2 page descriptors (2 * 0x18 = 0x30)
    sec_off = len(header)
    struct.pack_into(">I", header, 0x10, sec_off)
    header.extend(bytes(0x184 + 2 * 0x18))

    struct.pack_into(">I", header, sec_off + 0x004, IMAGE_SIZE)
    struct.pack_into(">I", header, sec_off + 0x10C, 0)           # 64 KiB pages (0x82000000 heap)
    struct.pack_into(">I", header, sec_off + 0x110, IMAGE_BASE)
    struct.pack_into(">I", header, sec_off + 0x160, 0)           # export_table
    struct.pack_into(">I", header, sec_off + 0x180, 2)           # page_descriptor_count = 2
    # Descriptor 0: 1 x 64 KiB page (0x82000000..0x8200FFFF) = kXEXSectionCode (1)
    struct.pack_into(">I", header, sec_off + 0x184, (1 << 4) | 1)
    # Descriptor 1: 1 x 64 KiB page (0x82010000..0x8201FFFF) = kXEXSectionData (2, read/write)
    struct.pack_into(">I", header, sec_off + 0x184 + 0x18, (1 << 4) | 2)

    # Set pe_data_offset (header_size) at offset 0x08
    struct.pack_into(">I", header, 0x08, len(header))

    return bytes(header) + payload_bytes


# ---------------------------------------------------------------------------
# Procedural Clean-Room Cover Artwork PNG (Zero External Dependencies)
# ---------------------------------------------------------------------------


def _png_chunk(tag: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(tag + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)


def build_cover_png(width: int = 240, height: int = 320) -> bytes:
    """Generate clean-room original procedural cover artwork PNG for Metal360 Demo."""
    buf = bytearray(width * height * 3)

    # Background: sleek midnight-indigo -> teal diagonal gradient + subtle concentric rings
    cx, cy = width * 0.5, height * 0.40
    for y in range(height):
        ny = y / height
        row_off = y * width * 3
        for x in range(width):
            nx = x / width
            dx = x - cx
            dy = y - cy
            dist = math.hypot(dx, dy)
            ring = 0.5 + 0.5 * math.cos(dist * 0.14)
            glow = math.exp(-((dist / 88.0) ** 2))
            r = int(14 + 36 * nx * (1.0 - ny) + 95 * glow + 18 * ring * glow)
            g = int(20 + 68 * ny + 145 * glow + 26 * ring * glow)
            b = int(46 + 115 * (0.4 + 0.6 * nx) + 120 * glow)
            # Crisp 3px outer frame
            if x < 4 or x >= width - 4 or y < 4 or y >= height - 4:
                r, g, b = 64, 216, 255
            off = row_off + x * 3
            buf[off] = max(0, min(255, r))
            buf[off + 1] = max(0, min(255, g))
            buf[off + 2] = max(0, min(255, b))

    def _draw_text(text: str, y0: int, scale: int, color: tuple[int, int, int]) -> None:
        total_w = len(text) * 6 * scale - scale
        x0 = (width - total_w) // 2
        cr, cg, cb = color
        for ci, ch in enumerate(text):
            glyph = FONT_5X7[ch]
            gx0 = x0 + ci * 6 * scale
            for gy, row_bits in enumerate(glyph):
                for gx in range(5):
                    if not (row_bits & (1 << (4 - gx))):
                        continue
                    for sy in range(scale):
                        py = y0 + gy * scale + sy
                        if not (0 <= py < height):
                            continue
                        for sx in range(scale):
                            px = gx0 + gx * scale + sx
                            if 0 <= px < width:
                                off = (py * width + px) * 3
                                buf[off] = cr
                                buf[off + 1] = cg
                                buf[off + 2] = cb

    # Crisp centered geometric diamond emblem
    em_cx, em_cy, em_r = width // 2, int(height * 0.40), 42
    for dy in range(-em_r, em_r + 1):
        for dx in range(-em_r, em_r + 1):
            d = abs(dx) + abs(dy)
            if em_r - 5 <= d <= em_r:
                off = ((em_cy + dy) * width + (em_cx + dx)) * 3
                buf[off : off + 3] = bytes((245, 252, 255))
            elif d <= em_r // 3:
                off = ((em_cy + dy) * width + (em_cx + dx)) * 3
                buf[off : off + 3] = bytes((255, 214, 88))

    # Crisp banner text
    _draw_text("METAL360", 206, 4, (248, 252, 255))
    _draw_text("CLEAN-ROOM DEMO", 252, 2, (112, 232, 255))

    # Encode RGB PNG using Sub filter (filter 1) for compact smooth-gradient compression
    raw = bytearray()
    stride = width * 3
    for y in range(height):
        raw.append(1)  # filter type 1 (Sub, bpp=3)
        row = buf[y * stride : (y + 1) * stride]
        raw.extend(row[0:3])
        for i in range(3, stride):
            raw.append((row[i] - row[i - 3]) & 0xFF)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    idat = zlib.compress(bytes(raw), level=9)
    return (
        b"\x89PNG\r\n\x1a\n"
        + _png_chunk(b"IHDR", ihdr)
        + _png_chunk(b"IDAT", idat)
        + _png_chunk(b"IEND", b"")
    )


def build_title_json() -> bytes:
    """Build clean-room metadata payload for ``meta/title.json``."""
    payload = {
        "game_id": GAME_ID,
        "title_id": TITLE_ID_HEX,
        "display_name": DISPLAY_NAME,
        "version": "1.0.0",
        "license": "0BSD",
        "author": "Metal360",
        "description": (
            "Original clean-room PowerPC 360 homebrew visual demo for the "
            "Metal360 Zero-JIT Universal VM."
        ),
    }
    return (json.dumps(payload, indent=2, sort_keys=True) + "\n").encode("utf-8")


# ---------------------------------------------------------------------------
# .m360 v1 Container Writer (Uncompressed, 4096-byte Aligned)
# ---------------------------------------------------------------------------


def _align_up(value: int, align: int) -> int:
    return ((value + align - 1) // align) * align


def build_cleanroom_demo_m360_bytes() -> bytes:
    """Build the complete ``Metal360-Demo.m360`` archive deterministically in memory."""
    xex_bytes = build_xex2()
    cover_bytes = build_cover_png()
    title_json_bytes = build_title_json()

    items: list[tuple[str, str, bytes]] = [
        ("game", "default.xex", xex_bytes),
        ("meta", "cover.png", cover_bytes),
        ("meta", "title.json", title_json_bytes),
    ]

    out = bytearray(M360_ALIGN)  # 64-byte header + zero padding to 4096
    entries: list[dict[str, object]] = []
    mounts_seen: list[str] = []

    for mount, rel_path, data in items:
        if mount not in mounts_seen:
            mounts_seen.append(mount)
        offset = _align_up(len(out), M360_ALIGN)
        if offset > len(out):
            out.extend(bytes(offset - len(out)))
        out.extend(data)
        entries.append(
            {
                "mount": mount,
                "path": rel_path,
                "offset": offset,
                "size": len(data),
                "crc32": zlib.crc32(data) & 0xFFFFFFFF,
            }
        )

    toc_offset = _align_up(len(out), M360_ALIGN)
    if toc_offset > len(out):
        out.extend(bytes(toc_offset - len(out)))

    toc_obj = {
        "version": M360_VERSION,
        "game_id": GAME_ID,
        "title_id": TITLE_ID_HEX,
        "display_name": DISPLAY_NAME,
        "disc_count": 1,
        "mounts": mounts_seen,
        "dlc_count": 0,
        "entries": entries,
    }
    toc_bytes = json.dumps(toc_obj, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    toc_crc32 = zlib.crc32(toc_bytes) & 0xFFFFFFFF
    out.extend(toc_bytes)
    total_size = len(out)

    header = M360_HEADER_STRUCT.pack(
        M360_MAGIC,
        M360_VERSION,
        M360_FLAGS,
        toc_offset,
        len(toc_bytes),
        toc_crc32,
        M360_ALIGN,
        total_size,
        b"\x00" * 24,
    )
    out[0:M360_HEADER_SIZE] = header
    return bytes(out)


def write_cleanroom_demo_m360(output_path: Path) -> Path:
    """Write ``Metal360-Demo.m360`` atomically to ``output_path``."""
    output_path = Path(output_path)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    data = build_cleanroom_demo_m360_bytes()
    tmp_path = output_path.with_suffix(output_path.suffix + ".tmp")
    tmp_path.write_bytes(data)
    tmp_path.replace(output_path)
    return output_path


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Generate the clean-room original homebrew demo archive Metal360-Demo.m360."
    )
    parser.add_argument(
        "-o",
        "--output",
        type=Path,
        default=Path("Metal360-Demo.m360"),
        help="Output .m360 file path (default: ./Metal360-Demo.m360)",
    )
    args = parser.parse_args(argv)
    out_path = write_cleanroom_demo_m360(args.output)
    size = out_path.stat().st_size
    print(f"Wrote {out_path} ({size:,} bytes, Title ID {TITLE_ID_HEX}, {DISPLAY_NAME!r})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
