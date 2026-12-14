# SPDX-License-Identifier: 0BSD
"""Game packages: the index, manifest validation and title-id matching.

A package is data (metal360-package.toml, optional overrides.toml) plus an
optional native component. This module implements the manifest rules that
schema/game-package.schema.json documents; the unit tests keep the two in step.
See docs/DESIGN.md section 3 and docs/package-interface.md."""

from __future__ import annotations

import re
import tomllib
from dataclasses import dataclass, field
from pathlib import Path

from metal360 import PACKAGE_API
from metal360.errors import Exit, Metal360Error

TITLE_ID_RE = re.compile(r"^[0-9A-F]{8}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
SHA1_RE = re.compile(r"^[0-9a-f]{40}$")
ID_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,31}$")
SEMVER_RE = re.compile(r"^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$")
RANGE_RE = re.compile(r"^\s*(>=|>|<=|<|==)\s*(\d+)\s*$")
# Owner ruling (2026-11-15): optimisations and their safety inputs are derived
# by the core for every game, never configured per game. A manifest naming any
# of these is refused.
FORBIDDEN_TUNING_KEYS = {
    "passes", "lto", "pgo", "optimise", "optimize", "optimisation", "optimization", "fast_paths",
    "fastpath", "barriers", "barrier_set", "hooks", "hook_set", "stack_range", "hot_functions",
    "setjmp_address", "longjmp_address",
}
INDEX_STATUSES = {"available", "planned"}

MANIFEST_SECTIONS = {"package", "title", "codegen", "runtime", "app", "dlc", "native", "guide", "guest", "migrate", "test"}


MODULE_SUFFIXES = (".xex", ".dll")


def _module_path_ok(file) -> bool:
    """Extra modules are XEX-format images under the game data folder; real titles name them *.xex, *.xex.DLL or
    *.dll, sometimes in a subfolder. The path stays relative and inside the data folder."""
    if not isinstance(file, str) or not file or "\\" in file or file.startswith("/"):
        return False
    parts = file.split("/")
    if any(p in ("", ".", "..") for p in parts):
        return False
    return file.lower().endswith(MODULE_SUFFIXES)


def api_in_range(spec: str, version: int) -> bool:
    """True if `version` satisfies a comma-separated range like '>=1,<2'."""
    for part in spec.split(","):
        m = RANGE_RE.match(part)
        if not m:
            raise ValueError(f"bad range '{spec}'")
        op, n = m.group(1), int(m.group(2))
        ok = {">=": version >= n, ">": version > n, "<=": version <= n, "<": version < n, "==": version == n}[op]
        if not ok:
            return False
    return True


@dataclass
class Manifest:
    id: str
    name: str
    version: str
    core_api: str
    licence: str
    title_ids: list[str]
    executable: str
    accepted_sha256: dict[str, str]
    overrides: str = ""
    gpu_plugin: str = "metal"
    modules: list[dict] = field(default_factory=list)
    launch_modules: list[dict] = field(default_factory=list)   # other title executables: each its own binary
    native_game_api: int | None = None
    debt: list[str] = field(default_factory=list)
    migrate: dict = field(default_factory=dict)
    test: dict = field(default_factory=dict)
    raw: dict = field(default_factory=dict, repr=False)


def _err(origin: str, msg: str) -> Metal360Error:
    return Metal360Error(f"{origin}: {msg}", Exit.INPUT_REFUSED)


def _validate_preset(origin, where, row):
    """A preset row: labels[i] names presets[i], a table of setting = value; every preset names the same settings."""
    if set(row) - {"label", "type", "labels", "presets", "description"} or not isinstance(row.get("label"), str) \
            or not row["label"]:
        raise _err(origin, f"{where}: preset rows take label, labels, presets and description.")
    labels, presets = row.get("labels"), row.get("presets")
    if not isinstance(labels, list) or not isinstance(presets, list) or not labels or len(labels) != len(presets) \
            or not all(isinstance(v, str) and v for v in labels):
        raise _err(origin, f"{where}: preset rows need one label per preset.")
    for preset in presets:
        if not isinstance(preset, dict) or not preset or not all(isinstance(v, str) for v in preset.values()):
            raise _err(origin, f"{where}: each preset is a non-empty table of setting = \"value\".")
        if set(preset) != set(presets[0]):
            raise _err(origin, f"{where}: every preset must name the same settings.")
    if "description" in row and not isinstance(row["description"], str):
        raise _err(origin, f"{where}.description must be a string.")


def validate_manifest(data: dict, origin: str = "metal360-package.toml") -> Manifest:
    if data.get("schema") != 1:
        raise _err(origin, f"schema must be 1, found {data.get('schema')!r}.")
    unknown = set(data) - MANIFEST_SECTIONS - {"schema"}
    if unknown:
        raise _err(origin, f"unknown section(s) {', '.join(sorted(unknown))}.")
    pkg = data.get("package") or {}
    title = data.get("title") or {}
    for key in ("id", "name", "version", "core_api", "licence"):
        if not isinstance(pkg.get(key), str) or not pkg.get(key):
            raise _err(origin, f"[package].{key} is required.")
    if not ID_RE.match(pkg["id"]):
        raise _err(origin, "[package].id must be a lowercase slug (a-z, 0-9, '-'), at most 32 characters.")
    if not SEMVER_RE.match(pkg["version"]):
        raise _err(origin, "[package].version must be semver (e.g. 1.0.0).")
    try:
        api_in_range(pkg["core_api"], PACKAGE_API)
    except ValueError:
        raise _err(origin, "[package].core_api must look like '>=1,<2'.") from None
    ids = title.get("title_ids")
    if not isinstance(ids, list) or not ids or not all(isinstance(t, str) and TITLE_ID_RE.match(t) for t in ids):
        raise _err(origin, "[title].title_ids must be a non-empty list of 8-digit uppercase hex title ids.")
    exe = title.get("executable", "default.xex")
    if not isinstance(exe, str) or "/" in exe or "\\" in exe or not exe.endswith(".xex"):
        raise _err(origin, "[title].executable must be a bare .xex file name.")
    accepted: dict[str, str] = {}
    for i, e in enumerate(title.get("accepted_executables") or []):
        sha = (e or {}).get("sha256", "")
        if not SHA256_RE.match(sha):
            raise _err(origin, f"[title].accepted_executables[{i}].sha256 must be 64 lowercase hex digits.")
        accepted[sha] = (e or {}).get("label", "")
    if not accepted:
        raise _err(origin, "[title].accepted_executables needs at least one SHA-256.")
    app = data.get("app") or {}
    app_keys = {"bundle_name", "bundle_id", "bundle_id_suffix", "support_name", "microphone", "identities"}
    if not isinstance(app, dict) or set(app) - app_keys:
        raise _err(origin, "[app] has unsupported fields.")
    for key in app_keys - {"identities"}:
        if key in app and (not isinstance(app[key], str) or not app[key]):
            raise _err(origin, f"[app].{key} must be a non-empty string.")
    identities = app.get("identities", {})
    if not isinstance(identities, dict):
        raise _err(origin, "[app.identities] must be a table of named app identity tables.")
    for identity_name, identity in identities.items():
        if not ID_RE.match(identity_name) or not isinstance(identity, dict) or not identity:
            raise _err(origin, f"[app.identities.{identity_name}] must be a non-empty named table.")
        if set(identity) - (app_keys - {"identities"}):
            raise _err(origin, f"[app.identities.{identity_name}] has unsupported fields.")
        for key, value in identity.items():
            if not isinstance(value, str) or not value:
                raise _err(origin, f"[app.identities.{identity_name}].{key} must be a non-empty string.")
    tuning = sorted(_find_keys(data, FORBIDDEN_TUNING_KEYS))
    if tuning:
        raise _err(origin, f"per-game tuning key(s) {', '.join(tuning)} are not allowed; the core derives "
                           "optimisations and their safety inputs for every game.")
    guide = data.get("guide") or {}
    if set(guide) - {"pages"}:
        raise _err(origin, "[guide] may only contain pages.")
    pages = guide.get("pages") or []
    if not isinstance(pages, list):
        raise _err(origin, "[guide].pages must be an array of tables.")
    for pi, page in enumerate(pages):
        where = f"[guide.pages][{pi}]"
        if not isinstance(page, dict) or set(page) - {"title", "description", "settings", "type", "source"}:
            raise _err(origin, f"{where} may contain title, description, type, source and settings.")
        if not isinstance(page.get("title"), str) or not page["title"]:
            raise _err(origin, f"{where}.title is required.")
        if "description" in page and not isinstance(page["description"], str):
            raise _err(origin, f"{where}.description must be a string.")
        page_type = page.get("type", "settings")
        if page_type not in ("settings", "list"):
            raise _err(origin, f"{where}.type must be settings or list.")
        if page_type == "list":
            if not isinstance(page.get("source"), str) or not page["source"]:
                raise _err(origin, f"{where}: list pages need a source string.")
            if page.get("settings"):
                raise _err(origin, f"{where}: list pages cannot declare settings.")
            continue
        if "source" in page:
            raise _err(origin, f"{where}.source is only valid for list pages.")
        rows = page.get("settings") or []
        if not isinstance(rows, list):
            raise _err(origin, f"{where}.settings must be an array of tables.")
        for si, row in enumerate(rows):
            row_where = f"{where}.settings[{si}]"
            if not isinstance(row, dict) or set(row) - {"label", "cvar", "command", "type", "choices", "labels",
                                                        "description", "presets"}:
                raise _err(origin, f"{row_where} has unsupported fields.")
            if row.get("type") == "preset":
                _validate_preset(origin, row_where, row)
                continue
            if row.get("type") == "action":
                if not all(isinstance(row.get(k), str) and row[k] for k in ("label", "command")):
                    raise _err(origin, f"{row_where}: action rows need label and command strings.")
                if set(row) - {"label", "type", "command", "description"}:
                    raise _err(origin, f"{row_where}: action rows only take label, type, command and description.")
                if "description" in row and not isinstance(row["description"], str):
                    raise _err(origin, f"{row_where}.description must be a string.")
                continue
            if not all(isinstance(row.get(k), str) and row[k] for k in ("label", "cvar", "type")):
                raise _err(origin, f"{row_where} needs label, cvar and type strings.")
            if "description" in row and not isinstance(row["description"], str):
                raise _err(origin, f"{row_where}.description must be a string.")
            if row["type"] == "toggle":
                if "choices" in row or "labels" in row:
                    raise _err(origin, f"{row_where}: toggle settings cannot have choices or labels.")
            elif row["type"] == "choice":
                if not isinstance(row.get("choices"), list) or not row["choices"] or not all(
                    isinstance(v, str) and v for v in row["choices"]
                ):
                    raise _err(origin, f"{row_where}: choice settings need non-empty string choices.")
                labels = row.get("labels")
                if labels is not None and (not isinstance(labels, list) or len(labels) != len(row["choices"])
                                           or not all(isinstance(v, str) and v for v in labels)):
                    raise _err(origin, f"{row_where}.labels needs one non-empty string per choice.")
            else:
                raise _err(origin, f"{row_where}.type must be toggle, choice, preset or action.")
    guest = data.get("guest") or {}
    if set(guest) - {"variables"} or not isinstance(guest.get("variables", []), list):
        raise _err(origin, "[guest] may only contain a variables array of tables.")
    for gi, var in enumerate(guest.get("variables", [])):
        where = f"[guest.variables][{gi}]"
        if not isinstance(var, dict) or set(var) - {"name", "type", "address", "pointer", "module_hash", "description"}:
            raise _err(origin, f"{where} may contain name, type, address, pointer, module_hash and description.")
        if not isinstance(var.get("name"), str) or not re.fullmatch(r"[a-z0-9_]+", var["name"]):
            raise _err(origin, f"{where}.name must be lowercase letters, digits and underscores (setting guest.<name>).")
        if var.get("type") not in ("f32", "i32", "u32", "u8"):
            raise _err(origin, f"{where}.type must be f32, i32, u32 or u8.")
        for key in ("address", "pointer"):
            if key in var and (not isinstance(var[key], int) or isinstance(var[key], bool) or not 0 <= var[key] < 2**32):
                raise _err(origin, f"{where}.{key} must be a 32-bit guest address.")
        if "address" not in var:
            raise _err(origin, f"{where}.address is required (with pointer: the offset into the pointed-to block).")
        if "module_hash" in var and not (isinstance(var["module_hash"], str) and re.fullmatch(r"[0-9A-Fa-f]{16}", var["module_hash"])):
            raise _err(origin, f"{where}.module_hash must be the 16 hex digits of the module's patch-file hash.")
        if "description" in var and not isinstance(var["description"], str):
            raise _err(origin, f"{where}.description must be a string.")
    codegen = data.get("codegen") or {}
    if set(codegen) - {"overrides", "modules", "launch_modules"}:
        raise _err(origin, "[codegen] may only name an overrides file, additional modules and launch modules.")
    modules = codegen.get("modules") or []
    if not isinstance(modules, list):
        raise _err(origin, "[codegen].modules must be an array of module tables.")
    seen_modules = set()
    for i, module in enumerate(modules):
        where = f"[codegen].modules[{i}]"
        if not isinstance(module, dict) or set(module) - {"file", "guest_path", "sha256", "overrides"}:
            raise _err(origin, f"{where} may only contain file, guest_path, sha256, and overrides.")
        file = module.get("file", "")
        if not _module_path_ok(file):
            raise _err(origin, f"{where}.file must be a safe relative path ending in .xex, .xex.dll or .dll "
                               "(case-insensitive, no '..', no backslash).")
        if file == exe or file in seen_modules:
            raise _err(origin, f"{where}.file duplicates another module or the entrypoint.")
        if not SHA256_RE.match(module.get("sha256", "")):
            raise _err(origin, f"{where}.sha256 must be 64 lowercase hex digits.")
        guest_path = module.get("guest_path", file)
        if not isinstance(guest_path, str) or not guest_path:
            raise _err(origin, f"{where}.guest_path must be a non-empty string.")
        if not isinstance(module.get("overrides", ""), str):
            raise _err(origin, f"{where}.overrides must be a relative file name.")
        seen_modules.add(file)
    launch = codegen.get("launch_modules") or []
    if not isinstance(launch, list):
        raise _err(origin, "[codegen].launch_modules must be an array of tables.")
    seen_bins = {pkg["id"]}
    for i, module in enumerate(launch):
        where = f"[codegen].launch_modules[{i}]"
        if not isinstance(module, dict) or set(module) - {"file", "sha256", "binary", "overrides"}:
            raise _err(origin, f"{where} may only contain file, sha256, binary and overrides.")
        file = module.get("file", "")
        if not isinstance(file, str) or "/" in file or "\\" in file or not file.endswith(".xex"):
            raise _err(origin, f"{where}.file must be a bare .xex file name.")
        if file == exe or file in seen_modules:
            raise _err(origin, f"{where}.file duplicates another module or the entrypoint.")
        if not SHA256_RE.match(module.get("sha256", "")):
            raise _err(origin, f"{where}.sha256 must be 64 lowercase hex digits.")
        binary = module.get("binary", "")
        if not isinstance(binary, str) or not re.fullmatch(r"[a-z][a-z0-9_]*", binary) or binary in seen_bins:
            raise _err(origin, f"{where}.binary must be a unique lowercase name such as {pkg['id']}_mp.")
        if not isinstance(module.get("overrides", ""), str):
            raise _err(origin, f"{where}.overrides must be a relative file name.")
        seen_modules.add(file)
        seen_bins.add(binary)
    native = data.get("native")
    native_api = None
    debt: list[str] = []
    if native is not None:
        if native.get("entry", "RegisterPackage") != "RegisterPackage":
            raise _err(origin, "[native].entry must be RegisterPackage.")
        native_api = native.get("game_api")
        if not isinstance(native_api, int):
            raise _err(origin, "[native].game_api (integer) is required when a native component is present.")
        debt = list(native.get("debt") or [])
        if not debt:
            raise _err(origin, "[native].debt must list why each per-game hook exists (core-fix-first rule).")
    migrate = data.get("migrate") or {}
    if not isinstance(migrate, dict) or set(migrate) - {"allow_preserve_update", "preserve_update_identities", "legacy_support_names"}:
        raise _err(origin, "[migrate] may only contain allow_preserve_update, preserve_update_identities and legacy_support_names.")
    if "allow_preserve_update" in migrate and not isinstance(migrate["allow_preserve_update"], bool):
        raise _err(origin, "[migrate].allow_preserve_update must be a boolean.")
    if "preserve_update_identities" in migrate:
        p_ids = migrate["preserve_update_identities"]
        if not isinstance(p_ids, list) or not all(isinstance(v, str) and ID_RE.match(v) for v in p_ids):
            raise _err(origin, "[migrate].preserve_update_identities must be a list of identity slugs.")
        unknown_ids = [v for v in p_ids if v not in identities]
        if unknown_ids:
            raise _err(origin, f"[migrate].preserve_update_identities names unknown [app.identities] entry: {', '.join(unknown_ids)}.")
    if "legacy_support_names" in migrate:
        legacy = migrate["legacy_support_names"]
        if not isinstance(legacy, list) or not all(isinstance(v, str) and re.fullmatch(r"[A-Za-z0-9._ -]+", v) for v in legacy):
            raise _err(origin, "[migrate].legacy_support_names must be a list of non-empty support folder names.")
    test_cfg = data.get("test") or {}
    test_keys = {"drive", "scene_s", "settle_s", "seed", "menu_seed", "guide_after", "legacy_apps"}
    if not isinstance(test_cfg, dict) or set(test_cfg) - test_keys:
        raise _err(origin, f"[test] may only contain {', '.join(sorted(test_keys))}.")
    for key in ("drive", "seed", "menu_seed", "guide_after"):
        if key in test_cfg and (not isinstance(test_cfg[key], str) or not test_cfg[key]):
            raise _err(origin, f"[test].{key} must be a non-empty string.")
    for key in ("scene_s", "settle_s"):
        if key in test_cfg:
            val = test_cfg[key]
            if isinstance(val, bool) or not isinstance(val, (int, float)) or val <= 0:
                raise _err(origin, f"[test].{key} must be a positive number.")
    if "legacy_apps" in test_cfg:
        lapps = test_cfg["legacy_apps"]
        if not isinstance(lapps, list) or not all(isinstance(v, str) and v.endswith(".app") and "/" not in v for v in lapps):
            raise _err(origin, "[test].legacy_apps must be a list of bare .app bundle names.")
    runtime = data.get("runtime") or {}
    if not isinstance(runtime, dict):
        raise _err(origin, "[runtime] must be a table.")
    gpu_plugin = runtime.get("gpu_plugin", "metal")
    if gpu_plugin != "metal":
        raise _err(origin, "[runtime].gpu_plugin must be 'metal'.")
    return Manifest(
        id=pkg["id"], name=pkg["name"], version=pkg["version"], core_api=pkg["core_api"], licence=pkg["licence"],
        title_ids=list(ids), executable=exe, accepted_sha256=accepted,
        overrides=codegen.get("overrides", ""), gpu_plugin=gpu_plugin, modules=[dict(m) for m in modules],
        launch_modules=[dict(m) for m in launch],
        native_game_api=native_api, debt=debt, migrate=dict(migrate), test=dict(test_cfg), raw=data,
    )


def _find_keys(node, names: set[str], prefix: str = "") -> set[str]:
    found: set[str] = set()
    if isinstance(node, dict):
        for k, v in node.items():
            path = f"{prefix}{k}"
            if k.lower() in names:
                found.add(path)
            found |= _find_keys(v, names, path + ".")
    elif isinstance(node, list):
        for v in node:
            found |= _find_keys(v, names, prefix)
    return found


def check_compatible(m: Manifest, sdk_game_api: int | None) -> None:
    if not api_in_range(m.core_api, PACKAGE_API):
        raise Metal360Error(
            f"Package {m.id} {m.version} needs package API {m.core_api}; this metal360 provides {PACKAGE_API}.",
            Exit.INPUT_REFUSED)
    if m.native_game_api is not None and m.native_game_api != sdk_game_api:
        raise Metal360Error(
            f"Package {m.id} {m.version} was written for SDK game API {m.native_game_api}; "
            f"the pinned SDK provides {sdk_game_api}. Update the package or the pin.", Exit.INPUT_REFUSED)


def load_manifest(path: Path) -> Manifest:
    try:
        data = tomllib.loads(path.read_text(encoding="utf-8"))
    except OSError as e:
        raise Metal360Error(f"Cannot read {path}: {e.strerror}.", Exit.INPUT_REFUSED) from e
    except tomllib.TOMLDecodeError as e:
        raise _err(str(path), f"not valid TOML ({e}).") from e
    return validate_manifest(data, str(path))


def resolve_app_identity(manifest: Manifest, identity: str | None = None) -> dict[str, str]:
    """Return the package's default app identity or one named identity override."""
    app = manifest.raw.get("app") or {}
    base = {key: value for key, value in app.items() if key != "identities"}
    if identity is not None:
        choices = app.get("identities", {})
        override = choices.get(identity) if isinstance(choices, dict) else None
        if not isinstance(override, dict):
            names = ", ".join(sorted(choices)) if isinstance(choices, dict) else ""
            suffix = f" Available: {names}." if names else ""
            raise Metal360Error(f"Package {manifest.id} has no app identity named '{identity}'.{suffix}", Exit.USAGE)
        merged = dict(base)
        if "bundle_id_suffix" in override and "bundle_id" not in override:
            merged.pop("bundle_id", None)
        merged.update(override)
        base = merged
    bundle_name = base.get("bundle_name") or manifest.name
    base.setdefault("bundle_id_suffix", manifest.id)
    base.setdefault("microphone", f"{bundle_name} uses the microphone if requested by the game.")
    return base


def effective_bundle_id(manifest: Manifest, app_identity: dict[str, str] | None = None) -> str:
    """Return the concrete CFBundleIdentifier for a manifest and resolved app identity."""
    cfg = app_identity if app_identity is not None else resolve_app_identity(manifest)
    return cfg.get("bundle_id") or f"io.metal360.{cfg.get('bundle_id_suffix', manifest.id)}"


def effective_support_name(manifest: Manifest, app_identity: dict[str, str] | None = None) -> str:
    """Return the concrete Application Support / Logs folder name for a manifest and resolved app identity."""
    cfg = app_identity if app_identity is not None else resolve_app_identity(manifest)
    return cfg.get("support_name") or manifest.id


@dataclass
class IndexEntry:
    id: str
    title_ids: list[str]
    status: str
    path: str = ""          # in-repo package directory
    repo: str = ""          # external package
    commit: str = ""
    subdir: str = ""
    licence: str = ""


def load_index(path: Path) -> list[IndexEntry]:
    origin = str(path)
    try:
        data = tomllib.loads(path.read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError) as e:
        raise Metal360Error(f"Cannot read package index {origin}: {e}.", Exit.INTERNAL) from e
    if data.get("schema") != 1:
        raise Metal360Error(f"{origin}: schema must be 1.", Exit.INTERNAL)
    entries: list[IndexEntry] = []
    seen_ids: set[str] = set()
    seen_titles: dict[str, str] = {}
    for i, raw in enumerate(data.get("package", [])):
        e = IndexEntry(
            id=raw.get("id", ""), title_ids=list(raw.get("title_ids", [])), status=raw.get("status", ""),
            path=raw.get("path", ""), repo=raw.get("repo", ""), commit=raw.get("commit", ""),
            subdir=raw.get("subdir", ""), licence=raw.get("licence", ""),
        )
        where = f"{origin}: package[{i}]"
        if not ID_RE.match(e.id) or e.id in seen_ids:
            raise Metal360Error(f"{where} id '{e.id}' is invalid or duplicated.", Exit.INTERNAL)
        if e.status not in INDEX_STATUSES:
            raise Metal360Error(f"{where} status must be one of {sorted(INDEX_STATUSES)}.", Exit.INTERNAL)
        if bool(e.path) == bool(e.repo):
            raise Metal360Error(f"{where} needs exactly one of path (in-repo) or repo (external).", Exit.INTERNAL)
        if e.repo and not SHA1_RE.match(e.commit):
            raise Metal360Error(f"{where} external packages need a full 40-character commit.", Exit.INTERNAL)
        for t in e.title_ids:
            if not TITLE_ID_RE.match(t):
                raise Metal360Error(f"{where} title id '{t}' is not 8 uppercase hex digits.", Exit.INTERNAL)
            if t in seen_titles:
                raise Metal360Error(f"{where} title {t} is already claimed by {seen_titles[t]}.", Exit.INTERNAL)
            seen_titles[t] = e.id
        seen_ids.add(e.id)
        entries.append(e)
    return entries


def fetch_external(entry: IndexEntry, cache_root: Path) -> Path:
    """Fetch an external package at its pinned commit (same cache and checks as deps/pins.toml) and return the
    package folder (the commit's `subdir`). Raises Metal360Error (exit 5) when it cannot be fetched."""
    from metal360 import pins
    pin = pins.Pin(name=f"package-{entry.id}", repo=entry.repo, commit=entry.commit, status=entry.status,
                   licence=entry.licence, notice="")
    pins.fetch(pin, cache_root)
    return pin.cache_dir(cache_root) / entry.subdir


def match_title(entries: list[IndexEntry], title_id: str) -> IndexEntry | None:
    title_id = title_id.upper()
    for e in entries:
        if title_id in e.title_ids:
            return e
    return None
