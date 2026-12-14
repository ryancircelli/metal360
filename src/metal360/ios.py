# SPDX-License-Identifier: 0BSD
"""iOS arm64-iphoneos multi-game bundle manifest and entitlements helpers."""

from __future__ import annotations

from dataclasses import dataclass, field
import json
from pathlib import Path
import plistlib
import re
from typing import Any

DEFAULT_MIN_IOS_VERSION = "17.0"
DEFAULT_LGPL_FRAMEWORKS: tuple[str, ...] = ("FFmpeg.framework", "libmspack.framework")

REQUIRED_ENTITLEMENT_KEYS: tuple[str, ...] = (
    "com.apple.developer.kernel.increased-memory-limit",
    "com.apple.developer.kernel.extended-virtual-addressing",
)

_GAME_ID_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,63}$")
_TITLE_ID_RE = re.compile(r"^[0-9A-Fa-f]{8}$")
_SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
_IOS_VER_RE = re.compile(r"^[0-9]+(\.[0-9]+){1,2}$")


class IOSManifestError(ValueError):
    """Raised when an iOS bundle manifest or entitlements file is invalid."""


def validate_game_id(game_id: str) -> str:
    """Validate a lowercase game identifier used for dylib naming and Documents subdirs."""
    if not isinstance(game_id, str) or not _GAME_ID_RE.match(game_id):
        raise IOSManifestError(
            f"invalid iOS game_id {game_id!r}: must match {_GAME_ID_RE.pattern}"
        )
    return game_id


def dylib_name_for_game(game_id: str) -> str:
    """Return the canonical signed embedded dylib filename for a game_id."""
    safe_id = validate_game_id(game_id).replace("-", "_")
    return f"libgame_{safe_id}.dylib"


@dataclass(frozen=True)
class IOSModuleEntry:
    """One ahead-of-time recompiled game dylib embedded inside an iOS .ipa bundle."""

    game_id: str
    display_name: str
    title_id: str
    dylib_name: str = ""
    assets_subdir: str = ""
    sha256: str = ""

    def __post_init__(self) -> None:
        validate_game_id(self.game_id)
        if not self.display_name.strip():
            raise IOSManifestError(f"display_name cannot be empty for {self.game_id!r}")
        if not _TITLE_ID_RE.match(self.title_id):
            raise IOSManifestError(
                f"invalid title_id {self.title_id!r} for {self.game_id!r}: expected 8 hex chars"
            )
        if not self.dylib_name:
            object.__setattr__(self, "dylib_name", dylib_name_for_game(self.game_id))
        if not self.assets_subdir:
            object.__setattr__(self, "assets_subdir", f"Games/{self.game_id}")
        if self.sha256 and not _SHA256_RE.match(self.sha256):
            raise IOSManifestError(
                f"invalid sha256 {self.sha256!r} for {self.game_id!r}: expected 64 lowercase hex chars"
            )

    @property
    def framework_relpath(self) -> str:
        """Path of the signed dylib relative to the .app bundle root."""
        return f"Frameworks/{self.dylib_name}"

    def to_dict(self) -> dict[str, Any]:
        return {
            "game_id": self.game_id,
            "display_name": self.display_name,
            "title_id": self.title_id.upper(),
            "dylib_name": self.dylib_name,
            "framework_relpath": self.framework_relpath,
            "assets_subdir": self.assets_subdir,
            "sha256": self.sha256,
        }

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> IOSModuleEntry:
        return cls(
            game_id=str(data["game_id"]),
            display_name=str(data["display_name"]),
            title_id=str(data["title_id"]),
            dylib_name=str(data.get("dylib_name", "")),
            assets_subdir=str(data.get("assets_subdir", "")),
            sha256=str(data.get("sha256", "")),
        )


@dataclass(frozen=True)
class IOSBundleManifest:
    """Manifest describing an iOS Metal360 multi-game bundle (zero JIT)."""

    bundle_id: str
    app_name: str = "Metal360"
    min_ios_version: str = DEFAULT_MIN_IOS_VERSION
    arch: str = "arm64"
    entitlements_template: str = "templates/ios/Metal360.entitlements"
    lgpl_frameworks: tuple[str, ...] = DEFAULT_LGPL_FRAMEWORKS
    modules: tuple[IOSModuleEntry, ...] = field(default_factory=tuple)

    def __post_init__(self) -> None:
        if not self.bundle_id.strip() or "." not in self.bundle_id:
            raise IOSManifestError(f"invalid iOS bundle_id {self.bundle_id!r}")
        if not _IOS_VER_RE.match(self.min_ios_version):
            raise IOSManifestError(f"invalid min_ios_version {self.min_ios_version!r}")
        if self.arch != "arm64":
            raise IOSManifestError(f"unsupported iOS arch {self.arch!r}: expected 'arm64'")
        seen_ids: set[str] = set()
        seen_dylibs: set[str] = set()
        for mod in self.modules:
            if mod.game_id in seen_ids:
                raise IOSManifestError(f"duplicate game_id in iOS manifest: {mod.game_id!r}")
            if mod.dylib_name in seen_dylibs:
                raise IOSManifestError(f"duplicate dylib_name in iOS manifest: {mod.dylib_name!r}")
            seen_ids.add(mod.game_id)
            seen_dylibs.add(mod.dylib_name)

    def to_dict(self) -> dict[str, Any]:
        return {
            "schema_version": 1,
            "platform": "ios-arm64",
            "jit_required": False,
            "bundle_id": self.bundle_id,
            "app_name": self.app_name,
            "min_ios_version": self.min_ios_version,
            "arch": self.arch,
            "entitlements_template": self.entitlements_template,
            "lgpl_frameworks": list(self.lgpl_frameworks),
            "modules": [m.to_dict() for m in self.modules],
        }

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> IOSBundleManifest:
        if data.get("schema_version", 1) != 1:
            raise IOSManifestError(f"unsupported schema_version: {data.get('schema_version')!r}")
        modules = tuple(IOSModuleEntry.from_dict(m) for m in data.get("modules", ()))
        lgpl = tuple(str(fw) for fw in data.get("lgpl_frameworks", DEFAULT_LGPL_FRAMEWORKS))
        return cls(
            bundle_id=str(data["bundle_id"]),
            app_name=str(data.get("app_name", "Metal360")),
            min_ios_version=str(data.get("min_ios_version", DEFAULT_MIN_IOS_VERSION)),
            arch=str(data.get("arch", "arm64")),
            entitlements_template=str(
                data.get("entitlements_template", "templates/ios/Metal360.entitlements")
            ),
            lgpl_frameworks=lgpl,
            modules=modules,
        )


def save_manifest(manifest: IOSBundleManifest, path: Path) -> Path:
    """Write an IOSBundleManifest to JSON."""
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(manifest.to_dict(), indent=2) + "\n", encoding="utf-8")
    return path


def load_manifest(path: Path) -> IOSBundleManifest:
    """Load and validate an IOSBundleManifest from JSON."""
    raw = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(raw, dict):
        raise IOSManifestError(f"manifest at {path} must be a JSON object")
    return IOSBundleManifest.from_dict(raw)


def validate_entitlements(path: Path) -> dict[str, Any]:
    """Parse an Apple .entitlements plist and verify required kernel memory keys are enabled."""
    with path.open("rb") as fh:
        data = plistlib.load(fh)
    if not isinstance(data, dict):
        raise IOSManifestError(f"entitlements at {path} must be a plist dictionary")
    missing = [key for key in REQUIRED_ENTITLEMENT_KEYS if data.get(key) is not True]
    if missing:
        raise IOSManifestError(
            f"entitlements {path} missing required true keys: {', '.join(missing)}"
        )
    return data
