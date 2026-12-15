# SPDX-License-Identifier: 0BSD
"""Offline Title Update / DLC catalog and the installed-vs-missing audit for .m360 archives."""

from __future__ import annotations

import json
import re
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Callable

from metal360 import m360, titleid
from metal360.errors import Exit, Metal360Error

CATALOG_PATH = Path(__file__).resolve().parents[2] / "catalog" / "content-catalog.json"
XBOXUNITY_URL = "http://xboxunity.net/Resources/Lib/TitleUpdate.php?titleid={}"


def _norm(text: str) -> str:
    return re.sub(r"[^a-z0-9]", "", text.lower())


def load_catalog(path: Path | None = None) -> dict[str, dict[str, Any]]:
    """Returns {TITLE_ID: entry}."""
    p = path or CATALOG_PATH
    try:
        data = json.loads(p.read_text(encoding="utf-8"))
        titles = data["titles"]
    except (OSError, ValueError, KeyError) as e:
        raise Metal360Error(f"cannot read content catalog {p}: {e}", Exit.INPUT_REFUSED) from e
    return {k.upper(): v for k, v in titles.items()}


def installed_packages(info: m360.M360Info) -> list[str]:
    """Marketplace content package folder names in the archive TOC."""
    names: set[str] = set()
    for e in info.toc.entries:
        if e.mount.lower() != "content":
            continue
        parts = [p for p in e.path.split("/") if p]
        if len(parts) >= 5:
            names.add(parts[3])
        elif len(parts) > 1:
            names.add(parts[0])
    return sorted(names)


def installed_tu_version(info: m360.M360Info) -> tuple[bool, int | None]:
    """(has update mount/label, version number if the label carries one)."""
    label = info.toc.update_label or ""
    m = re.search(r"(\d+)", label)
    return (bool(label) or "update" in info.toc.mounts), (int(m.group(1)) if m else None)


def compare_m360_against_catalog(info: m360.M360Info, catalog: dict[str, dict[str, Any]]) -> dict[str, Any]:
    tid = info.toc.title_id.upper()
    entry = catalog.get(tid)
    if entry is None:
        return {"title_id": tid, "name": info.toc.display_name, "in_catalog": False, "tu_status": "unknown",
                "installed_version": None, "latest_version": None, "installed_dlcs": [], "missing_dlcs": [], "warnings": []}
    packages = installed_packages(info)
    claimed: set[str] = set()
    installed: list[dict[str, Any]] = []
    missing: list[dict[str, Any]] = []
    for dlc in entry.get("dlcs", []):
        ids = {c.upper() for c in dlc.get("contentIds", [])}
        hit = next((p for p in packages if p.upper() in ids or _norm(p) == _norm(dlc["name"])), None)
        if hit:
            claimed.add(hit)
            installed.append({**dlc, "package": hit})
        else:
            missing.append(dlc)
    has_update, version = installed_tu_version(info)
    tu = entry.get("titleUpdate") or {}
    latest, rec = tu.get("latestVersion"), tu.get("recommendedVersion")
    target = rec if rec is not None else latest
    needs = [d for d in installed if d.get("requiresTU")]
    required = max((d["requiresTU"] for d in needs), default=None)
    warnings: list[str] = []
    if latest == 0:
        status = "not_needed"
    elif not has_update:
        status = "missing" if (target is not None or required is not None) else "unknown"
    elif version is None or target is None:
        status = "unknown"
    else:
        status = "outdated" if version < target else "up_to_date"
    if required is not None and (not has_update or (version is not None and version < required)):
        who = next(d["name"] for d in needs if d["requiresTU"] == required)
        state = "is missing" if not has_update else f"v{version} is installed"
        warnings.append(f"{who} installed, but Title Update v{required} {state}!")
        if status in ("up_to_date", "unknown") and has_update:
            status = "outdated"
    return {"title_id": tid, "name": entry["name"], "in_catalog": True, "tu_status": status,
            "installed_version": version, "latest_version": latest, "recommended_version": rec,
            "tu_notes": tu.get("notes", ""), "installed_dlcs": installed, "missing_dlcs": missing,
            "unmatched_packages": [p for p in packages if p not in claimed], "warnings": warnings}


def format_check(result: dict[str, Any]) -> str:
    if not result["in_catalog"]:
        return "Catalog Check: title not in catalog"
    iv, lv = result["installed_version"], result["latest_version"]
    tu = {"up_to_date": f"TU{iv} (latest)", "outdated": f"TU{iv} installed, TU{lv} available" if iv else f"outdated (latest TU{lv})",
          "missing": "no Title Update installed" + (f" (latest TU{lv})" if lv else ""),
          "not_needed": "not needed", "unknown": "unknown"}[result["tu_status"]]
    n_in, n_miss = len(result["installed_dlcs"]), len(result["missing_dlcs"])
    lines = ["Catalog Check:", f"  Title Update: {result['tu_status']} - {tu}"]
    lines += [f"  WARNING: {w}" for w in result["warnings"]]
    lines.append(f"  DLC: {n_in} of {n_in + n_miss} installed")
    lines += [f"    [x] {d['name']}" for d in result["installed_dlcs"]]
    lines += [f"    [ ] {d['name']} (missing)" for d in result["missing_dlcs"]]
    return "\n".join(lines)


def format_entry(entry: dict[str, Any]) -> str:
    tu = entry["titleUpdate"]
    lines = [f"{entry['titleId']} [{entry['name']}]",
             f"  Title Update: latest={tu['latestVersion']} recommended={tu['recommendedVersion']}",
             f"  Notes: {tu['notes']}", f"  DLC ({len(entry['dlcs'])}):"]
    lines += [f"    {d['name']} ({d['category']})" + (f" requires TU{d['requiresTU']}" if d["requiresTU"] else "") for d in entry["dlcs"]]
    return "\n".join(lines)


def fetch_online_updates(title_id: str, urlopen: Callable[..., Any] = urllib.request.urlopen) -> list[dict[str, Any]]:
    """Metadata-only lookup of Title Update versions; never downloads update files."""
    try:
        with urlopen(XBOXUNITY_URL.format(title_id.upper()), timeout=5) as r:
            data = json.loads(r.read().decode("utf-8", "replace"))
    except (urllib.error.URLError, OSError, ValueError) as e:
        raise Metal360Error(f"online lookup failed ({e}); offline catalog is still valid", Exit.INPUT_REFUSED) from e
    items = data.get("Updates", []) if isinstance(data, dict) else data
    out = []
    for it in items if isinstance(items, list) else []:
        if not isinstance(it, dict):
            continue
        try:
            out.append({"version": int(str(it.get("Version", it.get("version", ""))).strip()), "name": str(it.get("Name", ""))})
        except ValueError:
            continue
    return sorted(out, key=lambda u: u["version"])


def check_target(target: str, online: bool = False, as_json: bool = False, urlopen: Callable[..., Any] = urllib.request.urlopen) -> str:
    catalog = load_catalog()
    p = Path(target)
    if p.is_file():
        info = m360.inspect_m360(p)
        result = compare_m360_against_catalog(info, catalog)
        tid = result["title_id"]
        text = format_check(result)
    else:
        tid = titleid.parse(target) or ""
        if tid not in catalog:
            raise Metal360Error(f"'{target}' is neither an .m360 file nor a catalog title id", Exit.INPUT_REFUSED)
        result = catalog[tid]
        text = format_entry(result)
    if online:
        updates = fetch_online_updates(tid, urlopen)
        result = {**result, "online_updates": updates}
        text += "\n  Online (XboxUnity metadata): " + (", ".join(f"v{u['version']}" for u in updates) or "no updates listed")
    return json.dumps(result, indent=2) if as_json else text
