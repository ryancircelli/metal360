#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""metal360 App Store readiness scorecard.

  appstore_audit.py [--ipa APP.ipa] [--root REPO] [--json]

Checks the repo (privacy manifest, .m360 document type, entitlements, UI strings) and, when an
IPA is given, what is inside it (no game modules, archives, seed saves, cover art or title
catalogs), that Frameworks/ holds only valid .framework bundles (Info.plist, matching executable and
LC_ID_DYLIB) and that no Mach-O still loads an @rpath/lib*.dylib. An unsigned IPA cannot carry entitlements yet, so that row is SKIP (applied at signing
from the repo file). Exit 0 when nothing fails, 1 when any check fails."""

from __future__ import annotations

import argparse
import json
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
LAUNCHER = Path("apps/launcher")
UTI = "io.metal360.archive"
REQUIRED_ENTITLEMENTS = (
    "com.apple.developer.kernel.extended-virtual-addressing",
    "com.apple.developer.kernel.increased-memory-limit",
)
TRADEMARKS = ("xbox", "microsoft", "kinect")
IMAGE_EXT = (".png", ".jpg", ".jpeg", ".gif", ".webp", ".heic")
# Calls whose first string literal is shown to the user.
UI_LITERAL = re.compile(r'\b(?:Text|Label|Button|Toggle|Section|Picker|TextField|navigationTitle|Link)\(\s*"((?:[^"\\]|\\.)*)"')

MACHO_MAGICS = {b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"}
LOOSE_DEP = re.compile(r"^@rpath/lib[^/]*\.dylib$")

PASS, FAIL, SKIP = "PASS", "FAIL", "SKIP"


@dataclass
class Check:
    name: str
    status: str
    detail: str = ""


def lint_plist(data: bytes) -> str | None:
    """Return an error string, or None when `plutil -lint` (or plistlib off macOS) accepts the data."""
    if shutil.which("plutil"):
        with tempfile.NamedTemporaryFile(suffix=".plist") as f:
            f.write(data)
            f.flush()
            r = subprocess.run(["plutil", "-lint", f.name], capture_output=True, text=True)
            return None if r.returncode == 0 else (r.stdout + r.stderr).strip()
    try:
        plistlib.loads(data)
    except Exception as e:  # noqa: BLE001 - any parse failure is the finding
        return str(e)
    return None


def info_has_m360(info: dict) -> list[str]:
    """Problems with the .m360 UTI export and document-type registration (empty list = fine)."""
    bad = []
    exported = [t for t in info.get("UTExportedTypeDeclarations", []) if t.get("UTTypeIdentifier") == UTI]
    if not exported:
        bad.append(f"{UTI} not exported")
    else:
        t = exported[0]
        if "m360" not in t.get("UTTypeTagSpecification", {}).get("public.filename-extension", []):
            bad.append("m360 extension missing from UTI")
        for parent in ("public.data", "public.archive"):
            if parent not in t.get("UTTypeConformsTo", []):
                bad.append(f"UTI does not conform to {parent}")
    if not any(UTI in d.get("LSItemContentTypes", []) for d in info.get("CFBundleDocumentTypes", [])):
        bad.append("no CFBundleDocumentTypes entry for the UTI")
    for key in ("LSSupportsOpeningDocumentsInPlace", "UIFileSharingEnabled"):
        if info.get(key) is not True:
            bad.append(f"{key} is not true")
    return bad


def check_ats(info: dict, where: str) -> Check:
    """App Transport Security: no blanket NSAllowsArbitraryLoads (LAN push and diagnostics need only local networking)."""
    ats = info.get("NSAppTransportSecurity", {})
    if ats.get("NSAllowsArbitraryLoads") is True:
        return Check(f"App Transport Security ({where})", FAIL, "NSAllowsArbitraryLoads is true; use NSAllowsLocalNetworking")
    return Check(f"App Transport Security ({where})", PASS, "local networking only" if ats.get("NSAllowsLocalNetworking") else "default")


def loose_frameworks_dylibs(inner: list[str]) -> list[str]:
    """Mach-O libraries sitting directly in Frameworks/ instead of inside a .framework bundle (ITMS-90171)."""
    return [n for n in inner if n.startswith("Frameworks/") and n.count("/") == 1 and n.endswith(".dylib")]


def macho_info(data: bytes) -> tuple[str | None, list[str]] | None:
    """(LC_ID_DYLIB or None, dependent libraries) from `otool`, or None when `data` is not a Mach-O / otool is missing."""
    if data[:4] not in MACHO_MAGICS or not shutil.which("otool"):
        return None
    with tempfile.NamedTemporaryFile() as f:
        f.write(data)
        f.flush()
        ident = subprocess.run(["otool", "-D", f.name], capture_output=True, text=True).stdout.splitlines()[1:]
        deps = subprocess.run(["otool", "-L", f.name], capture_output=True, text=True).stdout.splitlines()[1:]
    ident_name = ident[0].strip() if ident else None
    names = [re.sub(r"\s+\(compatibility version.*\)$", "", ln.strip()) for ln in deps if ln.strip()]
    return ident_name, [n for n in names if n != ident_name]


def framework_problems(files: dict[str, bytes]) -> list[str]:
    """Problems with each Frameworks/<stem>.framework in `files` ({path inside the .app: bytes}); empty = valid."""
    bad = []
    bundles = sorted({n.split("/")[1] for n in files if n.startswith("Frameworks/") and n.count("/") >= 2
                      and n.split("/")[1].endswith(".framework")})
    for b in bundles:
        stem = b.removesuffix(".framework")
        raw = files.get(f"Frameworks/{b}/Info.plist")
        if raw is None:
            bad.append(f"{b}: no Info.plist")
            continue
        if (err := lint_plist(raw)):
            bad.append(f"{b}: Info.plist: {err}")
            continue
        info = plistlib.loads(raw)
        exe = info.get("CFBundleExecutable")
        if not exe or f"Frameworks/{b}/{exe}" not in files:
            bad.append(f"{b}: CFBundleExecutable {exe!r} is not in the bundle")
            continue
        for key in ("CFBundleIdentifier", "CFBundleVersion", "CFBundleShortVersionString", "MinimumOSVersion"):
            if not info.get(key):
                bad.append(f"{b}: Info.plist lacks {key}")
        if info.get("CFBundlePackageType") != "FMWK":
            bad.append(f"{b}: CFBundlePackageType is not FMWK")
        data = files[f"Frameworks/{b}/{exe}"]
        if data[:4] not in MACHO_MAGICS:
            bad.append(f"{b}/{exe}: not a Mach-O file")
            continue
        got = macho_info(data)
        if got is not None and got[0] != f"@rpath/{b}/{exe}":
            bad.append(f"{b}/{exe}: LC_ID_DYLIB is {got[0]!r}, expected '@rpath/{b}/{exe}'")
        if exe != stem:
            bad.append(f"{b}: executable {exe!r} should be named {stem!r}")
    return bad


def dangling_rpath_libs(files: dict[str, bytes], app_executable: str | None) -> list[str]:
    """`file: @rpath/lib*.dylib` load commands across the app executable and every framework binary."""
    out = []
    targets = [n for n in files if n.startswith("Frameworks/") and n.count("/") == 2 and n.split("/")[1].endswith(".framework")
               and not n.endswith("/Info.plist")]
    for n in sorted(targets + ([app_executable] if app_executable in files else [])):
        got = macho_info(files[n])
        out += [f"{n}: {d}" for d in (got[1] if got else []) if LOOSE_DEP.match(d)]
    return out


def privacy_problems(data: bytes) -> list[str]:
    err = lint_plist(data)
    if err:
        return [f"plutil -lint: {err}"]
    p = plistlib.loads(data)
    bad = []
    if p.get("NSPrivacyTracking") is not False:
        bad.append("NSPrivacyTracking must be false")
    if not p.get("NSPrivacyAccessedAPITypes"):
        bad.append("no NSPrivacyAccessedAPITypes")
    return bad


def trademark_hits(text: str) -> list[str]:
    low = text.lower()
    return [t for t in TRADEMARKS if t in low]


def ui_string_hits(root: Path) -> list[str]:
    hits = []
    for f in sorted((root / LAUNCHER / "Sources").rglob("*.swift")):
        for n, line in enumerate(f.read_text(errors="replace").splitlines(), 1):
            for lit in UI_LITERAL.findall(line):
                if trademark_hits(lit):
                    hits.append(f"{f.relative_to(root)}:{n}")
    return hits


def entitlement_keys(blobs: list[bytes]) -> set[str]:
    """Entitlements set to true across the given plists."""
    keys: set[str] = set()
    for b in blobs:
        try:
            keys |= {k for k, v in plistlib.loads(b).items() if v is True}
        except Exception:  # noqa: BLE001 - unreadable entitlements simply contribute nothing
            pass
    return keys


def check_entitlements(blobs: list[bytes], where: str) -> Check:
    missing = [e for e in REQUIRED_ENTITLEMENTS if e not in entitlement_keys(blobs)]
    if missing:
        return Check(f"Entitlements ({where})", FAIL, "missing " + ", ".join(m.rsplit(".", 1)[-1] for m in missing))
    return Check(f"Entitlements ({where})", PASS, "extended-virtual-addressing, increased-memory-limit")


def repo_checks(root: Path) -> list[Check]:
    out = []
    ios = root / LAUNCHER / "ios"
    priv = ios / "PrivacyInfo.xcprivacy"
    if not priv.is_file():
        out.append(Check("PrivacyInfo.xcprivacy (repo)", FAIL, "file missing"))
    else:
        bad = privacy_problems(priv.read_bytes())
        proj = (ios / "Metal360Launcher.xcodeproj/project.pbxproj").read_text()
        if "PrivacyInfo.xcprivacy in Resources" not in proj:
            bad.append("not in Copy Bundle Resources")
        out.append(Check("PrivacyInfo.xcprivacy (repo)", FAIL if bad else PASS, "; ".join(bad) or "valid, wired into Resources"))
    info = plistlib.loads((ios / "Info.plist").read_bytes())
    bad = info_has_m360(info)
    out.append(Check(".m360 UTI + document type (repo)", FAIL if bad else PASS, "; ".join(bad) or UTI))
    out.append(check_ats(info, "repo"))
    ents = [p.read_bytes() for p in ios.rglob("*.entitlements")]
    out.append(check_entitlements(ents, "repo"))
    hits = ui_string_hits(root)
    out.append(Check("Clean-room UI strings (repo)", FAIL if hits else PASS,
                     f"{len(hits)} UI string(s) name a console trademark, e.g. {', '.join(hits[:3])}" if hits else "none"))
    return out


def ipa_checks(ipa: Path) -> list[Check]:
    out = []
    with zipfile.ZipFile(ipa) as z:
        names = [n for n in z.namelist() if not n.endswith("/")]
        app = next((n.split("/")[1] for n in names if n.startswith("Payload/") and n.count("/") >= 2), "")
        base = f"Payload/{app}/"
        inner = [n[len(base):] for n in names if n.startswith(base)]
        priv = z.read(base + "PrivacyInfo.xcprivacy") if base + "PrivacyInfo.xcprivacy" in names else None
        if priv is None:
            out.append(Check("PrivacyInfo.xcprivacy (IPA)", FAIL, "not in the app bundle"))
        else:
            bad = privacy_problems(priv)
            out.append(Check("PrivacyInfo.xcprivacy (IPA)", FAIL if bad else PASS, "; ".join(bad) or "present and valid"))
        info = plistlib.loads(z.read(base + "Info.plist"))
        bad = info_has_m360(info)
        out.append(Check(".m360 UTI + document type (IPA)", FAIL if bad else PASS, "; ".join(bad) or UTI))
        out.append(check_ats(info, "IPA"))
        loose = loose_frameworks_dylibs(inner)
        out.append(Check("Frameworks are .framework bundles (IPA)", FAIL if loose else PASS,
                         f"{len(loose)} loose .dylib in Frameworks/ (App Store Connect rejects these, ITMS-90171), "
                         f"e.g. {', '.join(loose[:3])}" if loose else "none loose"))
        files = {n: z.read(base + n) for n in inner if n.startswith("Frameworks/") or n == info.get("CFBundleExecutable")}
        bad = framework_problems(files)
        out.append(Check("Framework bundles valid (IPA)", FAIL if bad else PASS,
                         "; ".join(bad[:3]) + (f" (+{len(bad) - 3} more)" if len(bad) > 3 else "") if bad
                         else "Info.plist, executable and LC_ID_DYLIB ok" if any(n.endswith(".framework/Info.plist") for n in files)
                         else "no frameworks"))
        dangling = dangling_rpath_libs(files, info.get("CFBundleExecutable"))
        out.append(Check("No @rpath/lib*.dylib load commands (IPA)", FAIL if dangling else PASS,
                         f"{len(dangling)} found, e.g. {', '.join(dangling[:2])}" if dangling else "none"))
        mods = [n for n in inner if re.search(r"(^|/)libgame_[^/]*\.dylib$", n) or n.endswith(".m360")
                or n.startswith("SeedSupport/") or n.startswith("GameData/") or n.startswith("GameModules/")]
        out.append(Check("No game modules / .m360 / SeedSupport (IPA)", FAIL if mods else PASS,
                         f"{len(mods)} found: {', '.join(mods[:4])}" if mods else "none"))
        art = [n for n in inner if n.lower().endswith(IMAGE_EXT) and not Path(n).name.startswith(("AppIcon", "LaunchImage"))]
        cats = [n for n in inner if re.search(r"catalog[^/]*\.json$", n, re.I)]
        out.append(Check("No cover art / title catalog (IPA)", FAIL if art or cats else PASS,
                         "; ".join(filter(None, [f"cover art: {', '.join(art[:3])}" if art else "",
                                                 f"catalog: {', '.join(cats[:3])}" if cats else ""])) or "none"))
        ents = [z.read(n) for n in names if n.endswith((".xcent", ".entitlements"))]
        if not ents and any("/_CodeSignature/" in n for n in names):
            # Signed Apple Distribution IPAs embed entitlements in the Mach-O LC_CODE_SIGNATURE
            # (and embedded.mobileprovision) rather than a loose .xcent file.
            exe_name = info.get("CFBundleExecutable", "")
            if exe_name and (base + exe_name) in names:
                with tempfile.TemporaryDirectory() as td:
                    tmp_exe = Path(td) / exe_name
                    tmp_exe.write_bytes(z.read(base + exe_name))
                    proc = subprocess.run(
                        ["codesign", "-d", "--entitlements", "-", "--xml", str(tmp_exe)],
                        capture_output=True,
                        check=False,
                    )
                    if proc.returncode == 0 and b"<plist" in proc.stdout:
                        ents.append(proc.stdout[proc.stdout.index(b"<?xml") if b"<?xml" in proc.stdout else proc.stdout.index(b"<plist"):])
        if not ents and not any("/_CodeSignature/" in n for n in names):
            out.append(Check("Entitlements (IPA)", SKIP, "unsigned IPA: applied at signing from Metal360Launcher.entitlements"))
        else:
            out.append(check_entitlements(ents, "IPA"))
        shown = " ".join(str(info.get(k, "")) for k in ("CFBundleDisplayName", "CFBundleName", "NSLocalNetworkUsageDescription"))
        hits = trademark_hits(shown)
        out.append(Check("Clean-room Info.plist strings (IPA)", FAIL if hits else PASS, ", ".join(hits) or "none"))
    return out


def render(checks: list[Check]) -> str:
    w = max(len(c.name) for c in checks)
    lines = [f"{c.status:<4}  {c.name:<{w}}  {c.detail}" for c in checks]
    n = sum(c.status == PASS for c in checks)
    skipped = sum(c.status == SKIP for c in checks)
    verdict = "NOT READY" if any(c.status == FAIL for c in checks) else "READY" if not skipped else "READY TO SIGN"
    tail = f", {skipped} skipped until signing" if skipped else ""
    lines.append(f"\nApp Store readiness: {n}/{len(checks)} checks pass{tail} -> {verdict}")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--ipa", type=Path, help="IPA to inspect")
    ap.add_argument("--root", type=Path, default=ROOT)
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)
    checks = repo_checks(a.root) + (ipa_checks(a.ipa) if a.ipa else [])
    print(json.dumps([c.__dict__ for c in checks], indent=2) if a.json else render(checks))
    return 0 if all(c.status != FAIL for c in checks) else 1


if __name__ == "__main__":
    sys.exit(main())
