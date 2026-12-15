// SPDX-License-Identifier: 0BSD

import Foundation

/// How a game session should be launched.
public enum LaunchMode: Equatable, Sendable {
    case solo(saveState: SaveStateEntry? = nil)
    case splitScreen(SplitScreenConfig)
}

/// Errors raised while constructing or executing a launch specification.
public enum LaunchSpecError: Error, Equatable, LocalizedError, Sendable {
    case invalidSplitScreenCopies(Int)
    case missingExecutable(URL)
    case missingIOSAssets(gameID: String)
    case splitScreenUnsupportedOnIOS

    public var errorDescription: String? {
        switch self {
        case .invalidSplitScreenCopies(let n):
            return "Split Screen requires 2 to 4 copies (requested \(n))."
        case .missingExecutable(let url):
            return "Game executable is missing: \(url.path)"
        case .missingIOSAssets(let gameID):
            return "Import retail game assets for '\(gameID)' before launching on iOS."
        case .splitScreenUnsupportedOnIOS:
            return "Split Screen multi-instance launch is only available on macOS."
        }
    }
}

/// Deterministic launch payload for a Metal360 game session.
public struct LaunchSpec: Equatable, Sendable {
    public let executableURL: URL
    public let arguments: [String]
    public let workingDirectoryURL: URL
    public let environment: [String: String]
    public let game: GameEntry
    public let mode: LaunchMode

    public init(
        executableURL: URL,
        arguments: [String] = [],
        workingDirectoryURL: URL,
        environment: [String: String],
        game: GameEntry,
        mode: LaunchMode
    ) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.workingDirectoryURL = workingDirectoryURL
        self.environment = environment
        self.game = game
        self.mode = mode
    }
}

/// Builds deterministic `LaunchSpec` instances for Solo and Split Screen launches.
public struct LaunchSpecBuilder: Sendable {
    public init() {}

    /// CLI flag that makes the engine restore a `.rexsp` on boot.
    public static func loadSavepointArgument(_ url: URL) -> String { "--kernel.load_savepoint=\(url.path)" }

    public func build(
        game: GameEntry,
        mode: LaunchMode,
        settings: LauncherSettings,
        forcePrecompileShaders: Bool = false,
        baseEnvironment: [String: String] = [:],
        loadSavepointURL: URL? = nil
    ) throws -> LaunchSpec {
        let effectiveVideo = settings.effectiveVideo(for: game, forcePrecompileShaders: forcePrecompileShaders)
        var env = baseEnvironment
        env["METAL360_NO_DIALOG"] = "1"
        env["REX_GPU_VSYNC"] = effectiveVideo.vsync ? "true" : "false"
        env["REX_RENDER_SCALE"] = String(format: "%.2f", effectiveVideo.renderScale)
        let showFPSValue = effectiveVideo.showFPS ? "true" : "false"
        env["REX_METAL_FRAME_GEN"] = settings.effectiveFrameGeneration(for: game.titleKey) ? "true" : "false"
        env.merge(settings.upscaleEnvironment(for: game.titleKey)) { _, new in new }
        env[LauncherSettings.refreshRateEnvKey] = String(settings.effectiveGuestRefreshRate(for: game.titleKey).rawValue)
        env.merge(MultiplayerSessionState.shared.launchEnvironmentOverrides()) { _, new in new }
        for key in LauncherSettings.gamertagEnvKeys { env.removeValue(forKey: key) }
        env.merge(settings.gamertagEnvironment) { _, new in new }
        if case .iOSModule(_, _, let assetsURL?, _) = game.source {
            // Only patches whose header hash matches this executable are exported (iOS builds reach here too).
            env.merge(GamePatchStore.shared.launchEnvironmentOverrides(
                for: game.titleKey, xexSha256: GamePatchStore.executableSha256(dataURL: assetsURL))) { _, new in new }
        }
        env["REX_CVAR_UI_SHOW_FPS"] = showFPSValue
        env["REX_UI_SHOW_FPS"] = showFPSValue
        env["REX_CVAR_METAL_SHADER_SEED_PRECOMPILE_BLOCKING"] =
            effectiveVideo.precompileShadersBeforePlay ? "true" : "false"
        if AppStoreCompliance.isAppStoreBuild {
            env.merge(AppStoreCompliance.engineEnvironment) { _, new in new }
        }

        switch settings.performanceProfile {
        case .quiet:
            env["METAL360_QUIET_MODE"] = "1"
        case .balanced:
            env.removeValue(forKey: "METAL360_QUIET_MODE")
        case .performance:
            env["METAL360_QUIET_MODE"] = "0"
            env["METAL360_PERF_MODE"] = "1"
        }

        switch mode {
        case .solo(let saveState):
            env["REX_UI_FULLSCREEN"] = effectiveVideo.fullscreen ? "true" : "false"
            env.removeValue(forKey: "REX_SPLIT_SCREEN_COPIES")
            env.removeValue(forKey: "REX_UI_SPLIT_SCREEN_AUDIO")
            if let saveState {
                env["REX_KERNEL_LOAD_SAVEPOINT"] = saveState.fileURL.path
            } else {
                env.removeValue(forKey: "REX_KERNEL_LOAD_SAVEPOINT")
            }

        case .splitScreen(let splitConfig):
            guard (SplitScreenConfig.minCopies...SplitScreenConfig.maxCopies).contains(splitConfig.copies) else {
                throw LaunchSpecError.invalidSplitScreenCopies(splitConfig.copies)
            }
            env["REX_SPLIT_SCREEN_COPIES"] = "\(splitConfig.copies)"
            env["REX_UI_SPLIT_SCREEN_AUDIO"] = splitConfig.audioMode.rawValue
            env["REX_UI_FULLSCREEN"] = "false"
            env.removeValue(forKey: "REX_KERNEL_LOAD_SAVEPOINT")
        }

        switch game.source {
        case .macOSBundle(_, let executableURL, _):
            var args: [String] = []
            if let loadSavepointURL, case .solo = mode {
                args.append(Self.loadSavepointArgument(loadSavepointURL))
            }
            if effectiveVideo.showFPS {
                args.append("--ui.show_fps=true")
            }
            if effectiveVideo.precompileShadersBeforePlay {
                args.append("--gpu.metal.shader_seed_precompile_blocking=true")
            }
            return LaunchSpec(
                executableURL: executableURL,
                arguments: args,
                workingDirectoryURL: executableURL.deletingLastPathComponent(),
                environment: env,
                game: game,
                mode: mode
            )

        case .iOSModule(_, let dylibURL, let assetsURL, let assetsImported):
            if case .splitScreen = mode {
                throw LaunchSpecError.splitScreenUnsupportedOnIOS
            }
            guard assetsImported, let assetsURL else {
                throw LaunchSpecError.missingIOSAssets(gameID: game.gameID)
            }
            env["METAL360_IOS_MODULE_DYLIB"] = dylibURL.path
            env["METAL360_IOS_ASSETS_DIR"] = assetsURL.path
            return LaunchSpec(
                executableURL: dylibURL,
                arguments: [],
                workingDirectoryURL: assetsURL,
                environment: env,
                game: game,
                mode: mode
            )
        }
    }
}

/// Abstraction for executing a `LaunchSpec` so UI and tests can swap in dry-run runners.
public protocol GameLaunching: Sendable {
    func launch(_ spec: LaunchSpec) throws
}

#if os(macOS)
/// Spawns macOS `.app` bundle executables using `Foundation.Process`.
public struct MacOSProcessLauncher: GameLaunching {
    public init() {}

    public func launch(_ spec: LaunchSpec) throws {
        guard FileManager.default.isExecutableFile(atPath: spec.executableURL.path) else {
            throw LaunchSpecError.missingExecutable(spec.executableURL)
        }
        let process = Process()
        process.executableURL = spec.executableURL
        process.arguments = spec.arguments
        process.currentDirectoryURL = spec.workingDirectoryURL
        var merged = ProcessInfo.processInfo.environment
        for (key, value) in spec.environment {
            merged[key] = value
        }
        process.environment = merged
        try process.run()
    }
}
#endif

/// Safe no-op launcher for SwiftUI previews, iOS runtime handoff stubs, and tests.
public struct DryRunGameLauncher: GameLaunching {
    public init() {}
    public func launch(_ spec: LaunchSpec) throws {}
}
