# SPDX-License-Identifier: 0BSD
"""Stage 6b on synthetic generated code: derivations, determinism, the exit-9 contract."""

import json
import tempfile
import unittest
from pathlib import Path

from metal360.analysis import derive, model, run
from metal360.errors import Exit, Metal360Error
from tests.fixtures import codegen_synth as synth


class Analysis(unittest.TestCase):
    def setUp(self):
        t = tempfile.TemporaryDirectory()
        self.addCleanup(t.cleanup)
        self.tmp = Path(t.name)

    def scan(self, **kw):
        d = synth.write_tree(self.tmp / "cg", **kw)
        return d, model.scan_codegen(d, jobs=1)

    def test_scan_finds_functions(self):
        _, funcs = self.scan()
        self.assertEqual([hex(f.addr) for f in funcs[:3]], ["0x82000100", "0x82000120", "0x82000140"])
        self.assertEqual(funcs[0].loops[0]["loads"], 1)
        self.assertEqual(funcs[0].loops[0]["calls"], 0)

    def test_physalias_detects_compare_against_e0000000(self):
        # rexglue emits `.Compare<u32>(..., xer)`; older codegen emitted `.compare<uint32_t>(..., ctx.xer)`
        compares = ("\tctx.cr6.Compare<u32>(ctx.r11.u32, ctx.r25.u32, xer);\n",
                    "\tctx.cr6.compare<uint32_t>(ctx.r11.u32, ctx.r25.u32, ctx.xer);\n")

        def body(imm, cmp):
            return (f"\t// lis r25,{imm}\n\tctx.r25.s64 = {imm * 65536};\n"
                    f"\t// cmplw cr6,r11,r25\n{cmp}"
                    "\t// blr\n\treturn;\n")
        for cmp in compares:
            for imm, needed in ((-8192, True), (-32768, False)):
                funcs = model.scan_text(synth.fn(0x82000100, body(imm, cmp)))
                r = derive.derive_physalias(funcs, None)
                self.assertEqual(r.data["needed"], needed, (imm, cmp))
        # a bare lis of 0xE0000000 with no compare does not count
        funcs = model.scan_text(synth.fn(0x82000100, "\t// lis r25,-8192\n\tctx.r25.s64 = -536870912;\n\t// blr\n\treturn;\n"))
        self.assertFalse(derive.derive_physalias(funcs, None).data["needed"])

    def test_physalias_tracks_local_register_variables(self):
        def body(assign, cmp="\tcr6.Compare<u32>(r11.u32, ctx.r25.u32, xer);\n"):
            return f"\t// lis r11,-8192\n{assign}\t// cmplw cr6,r11,r25\n{cmp}\t// blr\n\treturn;\n"
        needed = lambda text: derive.derive_physalias(model.scan_text(synth.fn(0x82000100, text)), None).data["needed"]
        for assign in ("\tr11.s64 = -536870912;\n", "\tr11.u32 = 0xE0000000u;\n"):
            self.assertTrue(needed(body(assign)), assign)
        # a bare assignment, a different value, or an overwrite before the compare does not count
        self.assertFalse(needed("\tr11.s64 = -536870912;\n\t// blr\n\treturn;\n"))
        self.assertFalse(needed(body("\tr11.s64 = -2147483648;\n")))
        self.assertFalse(needed(body("\tr11.s64 = -536870912;\n\tr11.u64 = ctx.r3.u64 + 4;\n")))

    def test_call_regex_accepts_v011_tail_calls(self):
        for line in ("\t__imp__KeSetCurrentStackPointers(ctx, base);",
                     "\tREX_MUSTTAIL return __imp__KeSetCurrentStackPointers(ctx, base);"):
            self.assertEqual(model.CALL_RE.match(line).group(2), "KeSetCurrentStackPointers")

    def test_barriers_polling_loop(self):
        d, funcs = self.scan()
        r = derive.derive_barriers(funcs, None)
        self.assertEqual(r.status, "derived")
        why = {(s["function"], s["label"]): s["why"] for s in r.data["sites"]}
        self.assertEqual(why[("0x82000100", "loc_82000100")], "poll")
        self.assertEqual(len(why), 1)

    def test_hooks_need_the_image(self):
        d, funcs = self.scan(with_image=False)
        img = model.read_image(d)
        self.assertEqual(derive.derive_hooks(funcs, img).status, "underivable")

    def test_hooks_with_image(self):
        d, funcs = self.scan()
        r = derive.derive_hooks(funcs, model.read_image(d))
        self.assertEqual(r.status, "derived")
        self.assertIn("0x82000100", r.data["address_taken"])     # a pointer in data and a constant in code
        self.assertEqual(r.data["indirect_call_sites"], ["0x82000158"])

    def test_setjmp_longjmp_and_locals(self):
        _, funcs = self.scan()
        r = derive.derive_setjmp(funcs, None)
        self.assertEqual((r.status, r.data["setjmp"], r.data["longjmp"]), ("derived", "0x82000200", "0x82000300"))
        self.assertEqual(r.data["sites"][0]["locals"], [30])

    def test_setjmp_with_callee_saved_registers_as_locals(self):
        # Codegen that keeps r14-r31/f14-f31 in C++ locals writes `REX_STORE_U64(ctx.r3.u32 + 0, r14.u64)` (BO2's
        # package); the scan found no setjmp there.
        import re
        d = synth.write_tree(self.tmp / "cg")
        for f in model.recomp_sources(d):
            f.write_text(re.sub(r"ctx\.([rf](?:1[4-9]|2\d|3[01]))\.", r"\1.", f.read_text()))
        r = derive.derive_setjmp(model.scan_codegen(d, jobs=1), None)
        self.assertEqual((r.status, r.data["setjmp"], r.data["longjmp"]), ("derived", "0x82000200", "0x82000300"))

    def test_setjmp_ambiguous_is_underivable(self):
        _, funcs = self.scan(two_setjmp=True)
        self.assertEqual(derive.derive_setjmp(funcs, None).status, "underivable")

    def test_setjmp_ignores_fiber_context_restore(self):
        _, funcs = self.scan(fiber_longjmp=True)
        r = derive.derive_setjmp(funcs, None)
        self.assertEqual((r.status, r.data["longjmp"]), ("derived", "0x82000300"))

    def test_stack_thread_size(self):
        _, funcs = self.scan()
        r = derive.derive_stack(funcs, None)
        self.assertEqual(r.data["max_frame"], 96)
        self.assertEqual(r.data["thread_create_sites"][0]["stack_size"], 0)

    def test_run_writes_files_and_is_deterministic(self):
        d, _ = self.scan()
        o1, o2 = self.tmp / "o1", self.tmp / "o2"
        run.analyse(d, o1, jobs=1)
        run.analyse(d, o2, jobs=2)
        names = sorted(p.name for p in o1.iterdir())
        self.assertEqual(names, sorted(p.name for p in o2.iterdir()))
        for n in names:
            self.assertEqual((o1 / n).read_bytes(), (o2 / n).read_bytes(), n)
        self.assertEqual(json.loads((o1 / "setjmp.json").read_text())["status"], "derived")

    def test_required_underivable_exits_9(self):
        d, _ = self.scan(two_setjmp=True)
        with self.assertRaises(Metal360Error) as cm:
            run.analyse(d, self.tmp / "o", title="Synth", log_path="the log", jobs=1)
        self.assertEqual(cm.exception.code, Exit.ANALYSIS)
        self.assertIn("Could not derive setjmp for Synth", cm.exception.message)
        self.assertIn("core recompiler gap", cm.exception.message)

    def test_unoptimised_is_stamped(self):
        d, _ = self.scan()
        run.analyse(d, self.tmp / "o", unoptimised=True, jobs=1)
        self.assertTrue(json.loads((self.tmp / "o" / "summary.json").read_text())["unoptimised"])


if __name__ == "__main__":
    unittest.main()
