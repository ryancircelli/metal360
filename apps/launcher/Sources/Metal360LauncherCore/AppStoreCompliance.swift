// SPDX-License-Identifier: 0BSD

import Foundation

/// Compile-time policy for the App Store flavour of the app (`-DMETAL360_APP_STORE`).
///
/// An App Store build ships the engine only: an empty library until the user imports their own `.m360`,
/// no bundled cover art / seed saves / title catalog, no `dlopen` of game modules (the Zero-JIT VM runs the
/// imported archive), and shaders compiled on the device from the archive's `meta/shader_seed/` through the public
/// Metal API. Policy only; the call sites that honour these flags are owned by their own files.
public enum AppStoreCompliance {
    #if METAL360_APP_STORE
    public static let isAppStoreBuild = true
    #else
    public static let isAppStoreBuild = false
    #endif

    /// Bundled commercial title catalog and cover art are shown only outside the App Store build.
    public static var allowsBundledCatalogAndCoverArt: Bool { !isAppStoreBuild }
    /// `<App>.app/SeedSupport/` first-launch save seeds.
    public static var allowsSeedSupport: Bool { !isAppStoreBuild }
    /// `dlopen` of `libgame_*.dylib`; the App Store build runs only the Universal Zero-JIT VM.
    public static var allowsExternalGameModules: Bool { !isAppStoreBuild }
    /// `REX_CVAR_GPU_METAL_ALLOW_EXTERNAL_PREBUILD`: false means shaders are compiled on the device.
    public static var allowsExternalShaderPrebuild: Bool { !isAppStoreBuild }

    /// Environment the engine must be launched with so these policies reach the C++ side.
    public static var engineEnvironment: [String: String] {
        ["REX_CVAR_GPU_METAL_ALLOW_EXTERNAL_PREBUILD": allowsExternalShaderPrebuild ? "true" : "false"]
    }

    /// Clean-room UI strings: no console-maker trademarks in anything the user sees.
    public enum DisplayString: CaseIterable, Sendable {
        case guide, systemLink, onlineRelay

        public var text: String {
            switch self {
            case .guide: return "Console Guide"
            case .systemLink: return "System Link"
            case .onlineRelay: return "Online Relay"
            }
        }
    }

    /// Words that must not appear in App Store UI strings (lowercase).
    public static let trademarkedTerms = ["xbox", "microsoft", "xbox 360", "xbox live", "kinect"]

    /// Terms from `trademarkedTerms` found in `text`, case-insensitively.
    public static func trademarkHits(in text: String) -> [String] {
        let lower = text.lowercased()
        return trademarkedTerms.filter { lower.contains($0) }
    }
}
