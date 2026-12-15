#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""One-command App Store / TestFlight archive for the Metal360 launcher.

  archive_appstore.py [--unsigned-dry-run | --team-id TEAMID] [--method app-store-connect|development] [--upload]

Steps: `xcodebuild archive` -> wrap the engine dylibs from --sdk-lib-dir into Frameworks/<stem>.framework (the exact
code `pack_ios_game_ipa.py --universal-vm --app-store` runs) -> verify the bundle -> then either
  * --unsigned-dry-run: write an unsigned .ipa from the archive, or
  * signed: re-sign every framework inside-out and the app with its entitlements, `xcodebuild -exportArchive`, check the
    signatures and the two kernel entitlements on the exported .ipa.
Finally it runs the appstore_audit.py scorecard on the .ipa. A signed run must score every check PASS (no FAIL, no SKIP).

Signing needs a paid Apple Developer team signed in to Xcode (Settings -> Accounts); the team id is detected from the
keychain or Xcode when --team-id is omitted. --upload runs `xcrun altool --upload-app` using ASC_API_KEY_ID and
ASC_API_ISSUER_ID (AuthKey_<id>.p8 in ~/.appstoreconnect/private_keys); without it the script prints the exact commands."""

from __future__ import annotations

import argparse
import importlib.util
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def _load(name: str, rel: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


pack = _load("pack_ios_game_ipa", "apps/launcher/scripts/pack_ios_game_ipa.py")
audit = _load("appstore_audit", "tools/safety/appstore_audit.py")

PROJECT = ROOT / "apps/launcher/ios/Metal360Launcher.xcodeproj"
SCHEME = "Metal360Launcher"
ENTITLEMENTS = "Metal360Launcher.entitlements"  # relative to the project dir, as in project.pbxproj
SDK_LIB_ENV = "METAL360_IOS_SDK_LIB"  # no checked-in default path: the arm64-iphoneos engine libs live outside the repo
DEFAULT_OUT = str(Path(tempfile.gettempdir()) / "metal360" / "appstore-export")
METHODS = ("app-store-connect", "development")
SIGNING_IDENTITY_PREFIXES = ("Apple Development", "Apple Distribution", "iPhone Developer", "iPhone Distribution")
NESTED_SUFFIXES = (".framework", ".appex", ".xpc", ".dylib")

IDENTITY_RE = re.compile(r'^\s*\d+\)\s+([0-9A-F]{40})\s+"(.+)"', re.M)
TEAM_OU_RE = re.compile(r"OU=([A-Z0-9]{10})\b")


class ArchiveError(Exception):
    """Any failed step; the message is the whole explanation."""


def run(cmd, *, check: bool = True, input: str | None = None, log: Path | None = None) -> subprocess.CompletedProcess:
    cmd = [str(c) for c in cmd]
    proc = subprocess.run(cmd, capture_output=True, text=True, input=input)
    if log is not None:
        log.write_text(proc.stdout + proc.stderr)
    if check and proc.returncode != 0:
        tail = "\n".join((proc.stderr.strip() or proc.stdout.strip()).splitlines()[-15:])
        raise ArchiveError(f"{' '.join(cmd[:3])} failed ({proc.returncode})" + (f" [full log: {log}]" if log else "") + f":\n{tail}")
    return proc


# ---- team / identity detection -------------------------------------------------------------------

def parse_identities(text: str) -> list[tuple[str, str]]:
    """[(sha1, "Apple Distribution: Name (ID)")] from `security find-identity -v -p codesigning`."""
    return IDENTITY_RE.findall(text)


def team_from_subject(subject: str) -> str | None:
    """Team id (the certificate's OU) from an `openssl x509 -subject` line, e.g. `UID=..,CN=Apple Development: x,OU=ABCDE12345`."""
    m = TEAM_OU_RE.search(subject)
    return m.group(1) if m else None


def teams_from_xcode_prefs(prefs: dict) -> set[str]:
    """Paid team ids of the accounts signed in to Xcode (`IDEProvisioningTeams` in com.apple.dt.Xcode)."""
    teams = set()
    for account_teams in (prefs.get("IDEProvisioningTeams") or {}).values():
        for t in account_teams:
            if t.get("teamID") and not t.get("isFreeProvisioningTeam"):
                teams.add(t["teamID"])
    return teams


def detect_team() -> str:
    """The one Apple Developer team on this Mac (keychain certificates plus Xcode accounts); error if none or several."""
    teams: set[str] = set()
    listing = run(["security", "find-identity", "-v", "-p", "codesigning"], check=False).stdout
    for _, name in parse_identities(listing):
        if not name.startswith(SIGNING_IDENTITY_PREFIXES):
            continue
        pem = run(["security", "find-certificate", "-c", name, "-p"], check=False).stdout
        subject = run(["openssl", "x509", "-noout", "-subject", "-nameopt", "RFC2253"], check=False, input=pem).stdout
        if (team := team_from_subject(subject)):
            teams.add(team)
    exported = run(["defaults", "export", "com.apple.dt.Xcode", "-"], check=False).stdout
    if exported.strip():
        try:
            teams |= teams_from_xcode_prefs(plistlib.loads(exported.encode()))
        except Exception:  # noqa: BLE001 - unreadable Xcode prefs just mean no extra teams
            pass
    if not teams:
        raise ArchiveError("no Apple Developer team found: sign in to Xcode (Settings -> Accounts), pass --team-id, "
                           "or use --unsigned-dry-run")
    if len(teams) > 1:
        raise ArchiveError(f"several teams found ({', '.join(sorted(teams))}): pass --team-id")
    return next(iter(teams))


# ---- commands ------------------------------------------------------------------------------------

def archive_command(*, archive: Path, derived: Path, bundle_id: str, team_id: str | None) -> list[str]:
    """`xcodebuild archive`. The project disables signing, so a signed run overrides that on the command line."""
    if team_id:
        signing = ["CODE_SIGN_STYLE=Automatic", f"DEVELOPMENT_TEAM={team_id}", "CODE_SIGN_IDENTITY=Apple Development",
                   "CODE_SIGNING_ALLOWED=YES", "CODE_SIGNING_REQUIRED=YES"]
    else:
        signing = ["CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO", "CODE_SIGN_IDENTITY=", "DEVELOPMENT_TEAM="]
    return ["xcodebuild", "-project", str(PROJECT), "-scheme", SCHEME, "-configuration", "Release",
            "-destination", "generic/platform=iOS", "-archivePath", str(archive), "-derivedDataPath", str(derived),
            *(["-allowProvisioningUpdates"] if team_id else []), "archive",
            "SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) METAL360_APP_STORE",
            f"CODE_SIGN_ENTITLEMENTS={ENTITLEMENTS}", f"PRODUCT_BUNDLE_IDENTIFIER={bundle_id}", "ARCHS=arm64", *signing]


def export_options(method: str, team_id: str) -> bytes:
    return plistlib.dumps({"method": method, "teamID": team_id, "signingStyle": "automatic",
                           "manageAppVersionAndBuildNumber": False, "uploadSymbols": True, "destination": "export"},
                          sort_keys=True)


def upload_command(ipa: Path, env: dict[str, str]) -> list[str]:
    key, issuer = env.get("ASC_API_KEY_ID"), env.get("ASC_API_ISSUER_ID")
    if not key or not issuer:
        raise ArchiveError("--upload needs ASC_API_KEY_ID and ASC_API_ISSUER_ID in the environment "
                           "(App Store Connect API key; AuthKey_<id>.p8 in ~/.appstoreconnect/private_keys)")
    return ["xcrun", "altool", "--upload-app", "-f", str(ipa), "-t", "ios", "--apiKey", key, "--apiIssuer", issuer]


# ---- embedding (all the work is pack_ios_game_ipa.Packer's) ----------------------------------------

def embed_engine(app: Path, sdk_lib_dir: Path, packer=None) -> list[str]:
    """Wraps the engine dylibs into app/Frameworks/<stem>.framework exactly as `pack_ios_game_ipa.py --universal-vm
    --app-store` does and rewrites Info.plist. Returns the framework stems."""
    packer = packer or pack.Packer()
    info_path = app / "Info.plist"
    with info_path.open("rb") as fh:
        info = plistlib.load(fh)
    executable = app / info.get("CFBundleExecutable", app.stem)
    packer.check_ios_arm64(executable, "app executable")
    for sig in app.rglob("_CodeSignature"):
        shutil.rmtree(sig, ignore_errors=True)
    packer.embed_engine(app, info, executable, sdk_lib_dir, [], universal_vm=True, keep_fallback_backends=False, app_store=True)
    frameworks = app / "Frameworks"
    packer.verify_embedded(frameworks, executable, universal_vm=True, app_store=True)
    packer.finalize_app_store(app, info)
    info["Metal360EmbeddedGames"] = []
    with info_path.open("wb") as fh:
        plistlib.dump(info, fh, fmt=plistlib.FMT_XML, sort_keys=True)
    packer.tools.plutil_lint(info_path)
    return sorted(p.stem for p in frameworks.glob("*.framework"))


def app_files(app: Path) -> dict[str, bytes]:
    """{path inside the .app: bytes} for Frameworks/ and the main executable, the shape appstore_audit expects."""
    info = plistlib.loads((app / "Info.plist").read_bytes())
    files = {p.relative_to(app).as_posix(): p.read_bytes() for p in (app / "Frameworks").rglob("*") if p.is_file()}
    exe = info.get("CFBundleExecutable", app.stem)
    files[exe] = (app / exe).read_bytes()
    return files


def verify_app(app: Path, expected_frameworks: int) -> None:
    """Info.plist, privacy manifest, app icon, no loose dylib, no @rpath/lib*.dylib, valid framework bundles + LC_ID_DYLIB."""
    bad: list[str] = []
    info_path = app / "Info.plist"
    if not info_path.is_file():
        raise ArchiveError(f"{app.name}: no Info.plist")
    if (err := audit.lint_plist(info_path.read_bytes())):
        bad.append(f"Info.plist: {err}")
    info = plistlib.loads(info_path.read_bytes())
    priv = app / "PrivacyInfo.xcprivacy"
    bad += [f"PrivacyInfo.xcprivacy: {p}" for p in (audit.privacy_problems(priv.read_bytes()) if priv.is_file() else ["missing"])]
    if not (app / "Assets.car").is_file() or "AppIcon" not in repr(info.get("CFBundleIcons", "")):
        bad.append("AppIcon: Assets.car or CFBundleIcons/AppIcon missing")
    files = app_files(app)
    inner = list(files)
    bad += [f"loose dylib {n}" for n in audit.loose_frameworks_dylibs(inner)]
    bad += audit.framework_problems(files)
    bad += [f"loads {d}" for d in audit.dangling_rpath_libs(files, info.get("CFBundleExecutable"))]
    count = len(list((app / "Frameworks").glob("*.framework")))
    if count != expected_frameworks:
        bad.append(f"{count} framework bundle(s), expected {expected_frameworks}")
    if bad:
        raise ArchiveError(f"{app.name} failed verification:\n  " + "\n  ".join(bad[:15]))


# ---- signing -------------------------------------------------------------------------------------

def signing_order(app: Path) -> list[Path]:
    """Every nested bundle / library deepest first, then the app: codesign must see children signed before their parent."""
    nested = [p for p in app.rglob("*") if p.suffix in NESTED_SUFFIXES and (p.is_dir() or p.suffix == ".dylib")]
    nested.sort(key=lambda p: (-len(p.relative_to(app).parts), p.as_posix()))
    return nested + [app]


def archive_signature(app: Path) -> tuple[str, bytes]:
    """(sha1 of the certificate that signed the archive's app, its entitlements plist) read before the app is modified."""
    detail = run(["codesign", "-dvv", app], check=False)
    authority = re.search(r"^Authority=(.+)$", detail.stdout + detail.stderr, re.M)
    if not authority:
        raise ArchiveError("the archived app is not signed: check the Apple Developer team and Xcode account")
    listing = run(["security", "find-identity", "-v", "-p", "codesigning"], check=False).stdout
    sha = next((h for h, n in parse_identities(listing) if n == authority.group(1).strip()), None)
    if sha is None:
        raise ArchiveError(f"signing certificate '{authority.group(1)}' is not a valid identity in the keychain")
    ents = run(["codesign", "-d", "--entitlements", ":-", app], check=False).stdout.strip()
    missing = [e for e in audit.REQUIRED_ENTITLEMENTS if e not in audit.entitlement_keys([ents.encode()])]
    if missing:
        raise ArchiveError("the signed archive lacks " + ", ".join(missing) + ": enable Extended Virtual Addressing and "
                           "Increased Memory Limit for this bundle id on developer.apple.com, then re-run")
    return sha, ents.encode()


def resign(app: Path, identity: str, entitlements: bytes) -> list[Path]:
    """Signs frameworks inside-out, then the app with its entitlements. Returns the paths in the order signed."""
    order = signing_order(app)
    with tempfile.TemporaryDirectory(prefix="metal360-ents-") as tmp:
        ents = Path(tmp) / "app.entitlements"
        ents.write_bytes(entitlements)
        for path in order:
            extra = ["--entitlements", str(ents), "--generate-entitlement-der"] if path == app else []
            run(["codesign", "--force", "--timestamp", "--sign", identity, *extra, path])
    return order


def verify_signed_ipa(ipa: Path) -> None:
    """Every framework and the app verify, and the exported app still carries both kernel entitlements."""
    with tempfile.TemporaryDirectory(prefix="metal360-verify-") as tmp:
        app = pack.extract_ipa(ipa, Path(tmp))
        for path in signing_order(app):
            run(["codesign", "--verify", "--strict", *(["--deep"] if path == app else []), path])
        ents = run(["codesign", "-d", "--entitlements", ":-", app], check=False).stdout.strip().encode()
        if audit.check_entitlements([ents], "exported IPA").status != audit.PASS:
            raise ArchiveError(f"{ipa.name}: the exported app lost the kernel entitlements: {audit.check_entitlements([ents], '').detail}")


# ---- orchestration -------------------------------------------------------------------------------

def write_unsigned_ipa(app: Path, ipa: Path) -> None:
    with tempfile.TemporaryDirectory(prefix="metal360-ipa-") as tmp:
        stage = Path(tmp)
        (stage / "Payload").mkdir()
        shutil.copytree(app, stage / "Payload" / app.name, symlinks=True)
        pack.write_ipa(stage, ipa)


def run_audit(ipa: Path, *, signed: bool) -> bool:
    checks = audit.repo_checks(ROOT) + audit.ipa_checks(ipa)
    print(audit.render(checks))
    failed = any(c.status == audit.FAIL for c in checks)
    skipped = any(c.status == audit.SKIP for c in checks)
    return not failed and not (signed and skipped)


def next_steps(archive: Path, ipa: Path, *, signed: bool, method: str) -> str:
    if not signed:
        return ("Unsigned dry run done. After signing in to Xcode (Settings -> Accounts), re-run without --unsigned-dry-run "
                "for the signed .xcarchive and .ipa.")
    if method == "development":
        return f"Install on a USB-connected iPhone:\n  xcrun devicectl device install app --device <UDID> {ipa}"
    return (f"Upload to TestFlight, either in Xcode Organizer (Distribute App -> App Store Connect -> Upload):\n"
            f"  open {archive}\nor from the shell (or re-run with --upload and the ASC_API_* variables):\n"
            f"  xcrun altool --upload-app -f {ipa} -t ios --apiKey <KEY_ID> --apiIssuer <ISSUER_ID>")


def build(args: argparse.Namespace) -> int:
    signed = not args.unsigned_dry_run
    if args.upload and (not signed or args.method != "app-store-connect"):
        raise ArchiveError("--upload needs a signed --method app-store-connect build")
    if not args.sdk_lib_dir:
        raise ArchiveError(f"pass --sdk-lib-dir or set {SDK_LIB_ENV} (directory of arm64-iphoneos lib*.dylib engine libraries)")
    sdk_lib = Path(args.sdk_lib_dir).expanduser()
    if not sdk_lib.is_dir():
        raise ArchiveError(f"--sdk-lib-dir not found: {sdk_lib}")
    team = (args.team_id or detect_team()) if signed else None
    upload = upload_command(Path("-"), dict(os.environ)) if args.upload else None  # fail on missing API key before building

    out = Path(args.out_dir).expanduser()
    archive, derived, export = out / "Metal360Launcher.xcarchive", out / "DerivedData", out / "export"
    out.mkdir(parents=True, exist_ok=True)
    for stale in (archive, derived, export):  # only this script's own outputs
        shutil.rmtree(stale, ignore_errors=True)
    print(f"==> xcodebuild archive ({'team ' + team if team else 'unsigned dry run'}, {args.bundle_id})")
    try:
        run(archive_command(archive=archive, derived=derived, bundle_id=args.bundle_id, team_id=team), log=out / "xcodebuild-archive.log")
        app = archive / "Products/Applications/Metal360Launcher.app"
        if not app.is_dir():
            raise ArchiveError(f"archive has no {app.relative_to(archive)}")
        identity, ents = archive_signature(app) if signed else ("", b"")
        stems = embed_engine(app, sdk_lib)
        verify_app(app, len(stems))
        print(f"==> verified {len(stems)} framework bundles, Info.plist, privacy manifest, icon")
        if signed:
            print("==> re-signing frameworks inside-out, then the app")
            resign(app, identity, ents)
            plist = out / "ExportOptions.plist"
            plist.write_bytes(export_options(args.method, team))
            run(["xcodebuild", "-exportArchive", "-archivePath", archive, "-exportOptionsPlist", plist,
                 "-exportPath", export, "-allowProvisioningUpdates"], log=out / "xcodebuild-export.log")
            ipas = sorted(export.glob("*.ipa"))
            if len(ipas) != 1:
                raise ArchiveError(f"expected one .ipa in {export}, found {len(ipas)}")
            ipa = ipas[0]
            verify_signed_ipa(ipa)
        else:
            ipa = out / "Metal360Launcher-unsigned.ipa"
            write_unsigned_ipa(app, ipa)
    finally:
        shutil.rmtree(derived, ignore_errors=True)
    print(f"==> archive: {archive}\n==> ipa:     {ipa}\n")
    ok = run_audit(ipa, signed=signed)
    print("\n" + next_steps(archive, ipa, signed=signed, method=args.method))
    if ok and upload:
        run(upload_command(ipa, dict(os.environ)), log=out / "altool-upload.log")
        print("==> uploaded to App Store Connect")
    return 0 if ok else 1


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--sdk-lib-dir", default=os.environ.get(SDK_LIB_ENV), help=f"arm64-iphoneos engine lib*.dylib directory (default ${SDK_LIB_ENV})")
    ap.add_argument("--team-id", help="Apple Developer team id (default: detect from keychain / Xcode)")
    ap.add_argument("--bundle-id", default="io.metal360.launcher")
    ap.add_argument("--out-dir", default=DEFAULT_OUT, help="default %(default)s")
    ap.add_argument("--method", choices=METHODS, default="app-store-connect",
                    help="development = direct USB iPhone install, app-store-connect = TestFlight / App Store")
    ap.add_argument("--unsigned-dry-run", action="store_true", help="no Apple account needed: unsigned archive + .ipa, same audit")
    ap.add_argument("--upload", action="store_true", help="after a clean signed build, `altool --upload-app` to App Store Connect")
    return ap.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    try:
        return build(args)
    except (ArchiveError, pack.PackError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
