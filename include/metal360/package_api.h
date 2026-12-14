// SPDX-License-Identifier: 0BSD
//
// metal360 game package: native component contract (package API 2).
//
// A game package's native/ directory may hold C++ sources compiled into the
// game's app. This header is the only metal360 header such a component
// includes. It pulls in the hook interface from the pinned rexglue-sdk
// (rex/game_api.h, BSD-3-Clause), which metal360 does not copy.
//
// Rules (docs/package-interface.md):
//   1. Define exactly one function:  void metal360::RegisterPackage(rex::GameApi& api);
//      (declared by the generated shell, which defines the binary's one
//      rex::RegisterGame and calls this after applying the manifest).
//      Register hooks on `api` and nothing else. Do not define rex::RegisterGame.
//   2. Use only the GameApi hooks: OnConfigurePaths, OnConfigLoaded,
//      OnPostInitLogging, OnPreSetup, OnLoadXexImage, OnPostSetup,
//      OnHoldModuleLaunch, OnShutdown, plus the guest-memory helpers.
//      Anything else is a request for a new core hook, not a private reach
//      into the SDK.
//   3. Every hook is per-game debt. List it in the manifest's [native].debt
//      with the core fix that would remove it.
//   4. Never embed game bytes, addresses copied with disassembly, keys, or
//      generated recompiler output.
//
// Packages with no native/ directory get the shell's RegisterGame alone,
// which only applies the compiled-in manifest built from [runtime].
//
// Package API 2 (SDK game API 2): GameApp registers the game itself, so the
// shell owns rex::RegisterGame; packages moved from RegisterGame to RegisterPackage.

#ifndef METAL360_PACKAGE_API_H_
#define METAL360_PACKAGE_API_H_

#include <rex/game_api.h>

namespace metal360 {
void RegisterPackage(rex::GameApi& api);
}  // namespace metal360

// Package API this header describes. Must satisfy the manifest's core_api range.
#define METAL360_PACKAGE_API 2

// The SDK GameApi contract version this component was written against. The
// build passes the pinned SDK's value (deps/pins.toml game_api) as
// METAL360_SDK_GAME_API; a component declares the one it expects with
// METAL360_REQUIRE_GAME_API(n) and fails to compile on a mismatch.
#ifndef METAL360_SDK_GAME_API
#error "METAL360_SDK_GAME_API is set by the metal360 build; do not compile packages by hand."
#endif

#define METAL360_REQUIRE_GAME_API(n)                                            \
  static_assert((n) == METAL360_SDK_GAME_API,                                   \
                "This package was written for a different SDK GameApi "         \
                "version; update the package or the deps/pins.toml pin.")

#endif  // METAL360_PACKAGE_API_H_
