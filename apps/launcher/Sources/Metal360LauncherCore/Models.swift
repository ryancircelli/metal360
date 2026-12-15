// SPDX-License-Identifier: 0BSD

import Foundation

/// The five console channels in the Metal360 launcher.
public enum BladeTab: Int, CaseIterable, Identifiable, Hashable, Codable, Sendable {
    case home = 0
    case games = 1
    case saveStates = 2
    case splitScreen = 3
    case settings = 4

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .home: return "My Metal360"
        case .games: return "Games"
        case .saveStates: return "Save States"
        case .splitScreen: return "Split Screen"
        case .settings: return "Settings"
        }
    }

    public var subtitle: String {
        switch self {
        case .home: return "Console Home"
        case .games: return "Metal360 Library"
        case .saveStates: return "Snapshots (.rexsp)"
        case .splitScreen: return "Local Multi-Instance"
        case .settings: return "Video, Audio & Input"
        }
    }

    public var systemImage: String {
        switch self {
        case .home: return "sparkles"
        case .games: return "gamecontroller.fill"
        case .saveStates: return "tray.full.fill"
        case .splitScreen: return "rectangle.split.2x2.fill"
        case .settings: return "slider.horizontal.3"
        }
    }

    public func previous() -> BladeTab {
        BladeTab(rawValue: max(0, rawValue - 1)) ?? .home
    }

    public func next() -> BladeTab {
        BladeTab(rawValue: min(Self.allCases.count - 1, rawValue + 1)) ?? .settings
    }
}

/// Platform-specific origin of a discovered Metal360 game.
public enum GameSource: Equatable, Hashable, Codable, Sendable {
    case macOSBundle(bundleURL: URL, executableURL: URL, iconURL: URL?)
    case iOSModule(manifestURL: URL, dylibURL: URL, assetsURL: URL?, assetsImported: Bool)

    public var isReadyToLaunch: Bool {
        switch self {
        case .macOSBundle:
            return true
        case .iOSModule(_, _, let assetsURL, let assetsImported):
            return assetsImported && assetsURL != nil
        }
    }
}

/// A `.rexsp` save state snapshot belonging to a Metal360 game.
public struct SaveStateEntry: Identifiable, Equatable, Hashable, Codable, Sendable {
    public let id: String
    public let gameID: String
    /// Canonical title id (or the game id for a title without one): the `Support/<titleKey>/` folder.
    public let titleKey: String
    public let name: String
    public let fileURL: URL
    public let sizeBytes: Int64
    public let modifiedAt: Date
    public let sceneLabel: String?

    public init(
        id: String? = nil,
        gameID: String,
        titleKey: String,
        name: String,
        fileURL: URL,
        sizeBytes: Int64,
        modifiedAt: Date,
        sceneLabel: String? = nil
    ) {
        self.id = id ?? fileURL.path
        self.gameID = gameID
        self.titleKey = titleKey
        self.name = name
        self.fileURL = fileURL
        self.sizeBytes = sizeBytes
        self.modifiedAt = modifiedAt
        self.sceneLabel = sceneLabel
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

/// A discovered Metal360 title ready for display and launch.
public struct GameEntry: Identifiable, Equatable, Hashable, Codable, Sendable {
    /// The one key for this title's support folder, caches, saves and per-game settings: the canonical title id
    /// (`415608C3`), or the game id for a title that carries none.
    public var titleKey: String { titleId ?? gameID }

    public let id: String
    public let gameID: String
    public let titleId: String?
    public let displayName: String
    public let bundleIdentifier: String
    public let version: String
    public let buildStamp: [String: String]
    public let source: GameSource
    public var saveStates: [SaveStateEntry]
    public let m360Metadata: M360ArchiveMetadata?
    public let artworkURL: URL?
    /// `true` for a discovered `.m360` with no bundled `libgame_<id>.dylib`: it can only run on the Universal Zero-JIT VM.
    /// (Optional so older encoded entries without the key still decode.)
    public let universalVMOnly: Bool?
    public var isUniversalVMOnly: Bool { universalVMOnly == true }

    public init(
        id: String? = nil,
        gameID: String,
        titleId: String? = nil,
        displayName: String,
        bundleIdentifier: String,
        version: String,
        buildStamp: [String: String] = [:],
        source: GameSource,
        saveStates: [SaveStateEntry] = [],
        m360Metadata: M360ArchiveMetadata? = nil,
        artworkURL: URL? = nil,
        universalVMOnly: Bool = false
    ) {
        self.universalVMOnly = universalVMOnly ? true : nil
        self.id = id ?? "\(bundleIdentifier)::\(gameID)"
        self.gameID = gameID
        self.titleId = titleId.flatMap { TitleID.parse($0) }
        self.displayName = displayName
        self.bundleIdentifier = bundleIdentifier
        self.version = version
        self.buildStamp = buildStamp
        self.source = source
        self.saveStates = saveStates
        self.m360Metadata = m360Metadata
        self.artworkURL = artworkURL
    }
}

/// Audio routing mode for multi-instance Split Screen sessions.
public enum SplitScreenAudioMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case firstCopyOnly = "first_only"
    case allCopies = "all"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .firstCopyOnly: return "First Copy Only"
        case .allCopies: return "All Copies"
        }
    }

    public var detail: String {
        switch self {
        case .firstCopyOnly: return "Mutes copies 2–4 to prevent overlapping audio."
        case .allCopies: return "Mixes audio from every running instance."
        }
    }
}

/// Split Screen launch configuration (macOS 2–4 copies).
public struct SplitScreenConfig: Equatable, Codable, Sendable {
    public static let minCopies = 2
    public static let maxCopies = 4

    public var copies: Int {
        didSet {
            copies = Self.clampCopies(copies)
        }
    }
    public var audioMode: SplitScreenAudioMode

    public init(copies: Int = 2, audioMode: SplitScreenAudioMode = .firstCopyOnly) {
        self.copies = Self.clampCopies(copies)
        self.audioMode = audioMode
    }

    public static func clampCopies(_ value: Int) -> Int {
        min(max(value, minCopies), maxCopies)
    }
}

/// Thermal & CPU scheduling preference.
public enum PerformanceProfile: String, CaseIterable, Identifiable, Codable, Sendable {
    case quiet
    case balanced
    case performance

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .quiet: return "Quiet Mode"
        case .balanced: return "Balanced"
        case .performance: return "Performance"
        }
    }

    public var detail: String {
        switch self {
        case .quiet: return "Prefers efficiency cores and lower fan noise."
        case .balanced: return "Default scheduling for everyday play."
        case .performance: return "Maximum sustained throughput for demanding scenes."
        }
    }
}

/// Default video configuration passed to launched games.
public struct VideoDefaults: Equatable, Codable, Sendable {
    public var fullscreen: Bool
    public var vsync: Bool
    public var renderScale: Double
    public var showFPS: Bool
    public var precompileShadersBeforePlay: Bool

    public init(
        fullscreen: Bool = false,
        vsync: Bool = true,
        renderScale: Double = 1.0,
        showFPS: Bool = false,
        precompileShadersBeforePlay: Bool = false
    ) {
        self.fullscreen = fullscreen
        self.vsync = vsync
        self.renderScale = min(max(renderScale, 0.5), 2.0)
        self.showFPS = showFPS
        self.precompileShadersBeforePlay = precompileShadersBeforePlay
    }

    private enum CodingKeys: String, CodingKey {
        case fullscreen, vsync, renderScale, showFPS, precompileShadersBeforePlay
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.fullscreen = try container.decodeIfPresent(Bool.self, forKey: .fullscreen) ?? false
        self.vsync = try container.decodeIfPresent(Bool.self, forKey: .vsync) ?? true
        let rawScale = try container.decodeIfPresent(Double.self, forKey: .renderScale) ?? 1.0
        self.renderScale = min(max(rawScale, 0.5), 2.0)
        self.showFPS = try container.decodeIfPresent(Bool.self, forKey: .showFPS) ?? false
        self.precompileShadersBeforePlay =
            try container.decodeIfPresent(Bool.self, forKey: .precompileShadersBeforePlay) ?? false
    }
}

/// Thumbstick anchor behavior for the iOS virtual touch gamepad.
public enum TouchStickMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case floating
    case fixed

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .floating: return "Floating"
        case .fixed: return "Fixed"
        }
    }
}

/// Normalized offset in [-0.25, 0.25] relative to a cluster's default anchor.
public struct NormalizedOffset: Equatable, Hashable, Codable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double = 0, y: Double = 0) {
        self.x = min(max(x, -0.25), 0.25)
        self.y = min(max(y, -0.25), 0.25)
    }

    public static let zero = NormalizedOffset(x: 0, y: 0)
}

/// Movable clusters on the virtual touch gamepad overlay.
public enum TouchControlCluster: String, CaseIterable, Identifiable, Codable, Sendable {
    case leftStick
    case dpad
    case rightStick
    case faceButtons
    case leftShoulders
    case rightShoulders
    case centerCluster

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .leftStick: return "Left Stick"
        case .dpad: return "D-Pad"
        case .rightStick: return "Right Stick"
        case .faceButtons: return "Face Buttons"
        case .leftShoulders: return "LT / LB"
        case .rightShoulders: return "RB / RT"
        case .centerCluster: return "Back / Guide / Start"
        }
    }
}

/// Persisted configuration for the iOS virtual touch gamepad overlay.
public struct TouchPadLayout: Equatable, Codable, Sendable {
    public static let opacityRange: ClosedRange<Double> = 0.15...0.95
    public static let scaleRange: ClosedRange<Double> = 0.75...1.35

    public var opacity: Double
    public var controlScale: Double
    public var thumbstickMode: TouchStickMode
    public var hapticFeedbackEnabled: Bool
    public var autoHideWithHardwareController: Bool
    public var clusterOffsets: [String: NormalizedOffset]

    public init(
        opacity: Double = 0.62,
        controlScale: Double = 1.0,
        thumbstickMode: TouchStickMode = .floating,
        hapticFeedbackEnabled: Bool = true,
        autoHideWithHardwareController: Bool = true,
        clusterOffsets: [String: NormalizedOffset] = [:]
    ) {
        self.opacity = Self.clamp(opacity, to: Self.opacityRange)
        self.controlScale = Self.clamp(controlScale, to: Self.scaleRange)
        self.thumbstickMode = thumbstickMode
        self.hapticFeedbackEnabled = hapticFeedbackEnabled
        self.autoHideWithHardwareController = autoHideWithHardwareController
        self.clusterOffsets = clusterOffsets
    }

    public func offset(for cluster: TouchControlCluster) -> NormalizedOffset {
        clusterOffsets[cluster.rawValue] ?? .zero
    }

    public mutating func setOffset(_ offset: NormalizedOffset, for cluster: TouchControlCluster) {
        clusterOffsets[cluster.rawValue] = offset
    }

    /// Returns whether the virtual touch overlay should be shown given physical controller state.
    public func shouldDisplayOverlay(hardwareControllerConnected: Bool) -> Bool {
        if autoHideWithHardwareController && hardwareControllerConnected {
            return false
        }
        return true
    }

    public mutating func resetToDefaults() {
        self = TouchPadLayout()
    }

    public func clamped() -> TouchPadLayout {
        TouchPadLayout(
            opacity: opacity,
            controlScale: controlScale,
            thumbstickMode: thumbstickMode,
            hapticFeedbackEnabled: hapticFeedbackEnabled,
            autoHideWithHardwareController: autoHideWithHardwareController,
            clusterOffsets: clusterOffsets.mapValues { NormalizedOffset(x: $0.x, y: $0.y) }
        )
    }

    private static func clamp(_ value: Double, to range: ClosedRange<Double>) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }
}

/// Live virtual gamepad input state ready to forward to `rexhid` on iOS.
public struct VirtualGamepadSnapshot: Equatable, Sendable {
    public struct Buttons: OptionSet, Sendable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }

        public static let dpadUp = Buttons(rawValue: 1 << 0)
        public static let dpadDown = Buttons(rawValue: 1 << 1)
        public static let dpadLeft = Buttons(rawValue: 1 << 2)
        public static let dpadRight = Buttons(rawValue: 1 << 3)
        public static let start = Buttons(rawValue: 1 << 4)
        public static let back = Buttons(rawValue: 1 << 5)
        public static let leftThumb = Buttons(rawValue: 1 << 6)
        public static let rightThumb = Buttons(rawValue: 1 << 7)
        public static let leftShoulder = Buttons(rawValue: 1 << 8)
        public static let rightShoulder = Buttons(rawValue: 1 << 9)
        public static let guide = Buttons(rawValue: 1 << 10)
        public static let a = Buttons(rawValue: 1 << 12)
        public static let b = Buttons(rawValue: 1 << 13)
        public static let x = Buttons(rawValue: 1 << 14)
        public static let y = Buttons(rawValue: 1 << 15)
    }

    public var leftX: Float
    public var leftY: Float
    public var rightX: Float
    public var rightY: Float
    public var leftTrigger: Float
    public var rightTrigger: Float
    public var buttons: Buttons

    public init(
        leftX: Float = 0,
        leftY: Float = 0,
        rightX: Float = 0,
        rightY: Float = 0,
        leftTrigger: Float = 0,
        rightTrigger: Float = 0,
        buttons: Buttons = []
    ) {
        self.leftX = leftX
        self.leftY = leftY
        self.rightX = rightX
        self.rightY = rightY
        self.leftTrigger = leftTrigger
        self.rightTrigger = rightTrigger
        self.buttons = buttons
    }
}

/// Manifest schema for embedded signed iOS game modules (`GameModule.json`).
public struct IOSGameModuleManifest: Equatable, Codable, Sendable {
    public let id: String
    /// Canonical Xbox 360 title id (e.g. `"415608C3"` for BO2, `"454107D9"` for NFSMW): routes `.m360` archives and
    /// names the game's `Support/<titleId>/` folder. A trailing ` [name]` in the JSON is ignored.
    public let titleId: String
    public let displayName: String
    public let dylibName: String
    public let version: String
    public let requiredAssetMarker: String?
    /// Exported C entry symbol (defaults to `rex_ios_run_title` from `REX_TITLE_DYLIB`).
    public let entrySymbol: String?
    /// `gpu.driver` setting passed on the command line (defaults to `metal`).
    public let gpuDriver: String?
    /// Extra `--flag=value` arguments appended after the standard root flags.
    public let extraArguments: [String]?
    /// Run the title entry on the main thread instead of a dedicated large-stack thread.
    public let runOnMainThread: Bool?
    /// Optional map of XEX basename (e.g. `"default.xex"`, `"default_mp.xex"`) to companion dylib filename in `Frameworks/`
    /// for seamless in-host `XamLoaderLaunchTitle` switching (e.g. BO2 Campaign <-> Multiplayer <-> Zombies).
    public let launchModules: [String: String]?

    public init(
        id: String,
        titleId: String,
        displayName: String,
        dylibName: String,
        version: String = "0.1.0",
        requiredAssetMarker: String? = nil,
        entrySymbol: String? = nil,
        gpuDriver: String? = nil,
        extraArguments: [String]? = nil,
        runOnMainThread: Bool? = nil,
        launchModules: [String: String]? = nil
    ) {
        self.id = id
        self.titleId = TitleID.parse(titleId) ?? titleId.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        self.displayName = displayName
        self.dylibName = dylibName
        self.version = version
        self.requiredAssetMarker = requiredAssetMarker
        self.entrySymbol = entrySymbol
        self.gpuDriver = gpuDriver
        self.extraArguments = extraArguments
        self.runOnMainThread = runOnMainThread
        self.launchModules = launchModules
    }

    private enum CodingKeys: String, CodingKey {
        case id, titleId, displayName, dylibName, version
        case requiredAssetMarker, entrySymbol, gpuDriver, extraArguments
        case runOnMainThread, launchModules
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        let rawTitleId = try container.decode(String.self, forKey: .titleId)
        guard let titleId = TitleID.parse(rawTitleId) else {
            throw DecodingError.dataCorruptedError(forKey: .titleId, in: container, debugDescription: "not a title id: \(rawTitleId)")
        }
        self.titleId = titleId
        self.displayName = try container.decode(String.self, forKey: .displayName)
        self.dylibName = try container.decode(String.self, forKey: .dylibName)
        let rawVersion = try container.decodeIfPresent(String.self, forKey: .version)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.version = (rawVersion?.isEmpty == false) ? rawVersion! : "0.1.0"
        self.requiredAssetMarker = try container.decodeIfPresent(String.self, forKey: .requiredAssetMarker)
        self.entrySymbol = try container.decodeIfPresent(String.self, forKey: .entrySymbol)
        self.gpuDriver = try container.decodeIfPresent(String.self, forKey: .gpuDriver)
        self.extraArguments = try container.decodeIfPresent([String].self, forKey: .extraArguments)
        self.runOnMainThread = try container.decodeIfPresent(Bool.self, forKey: .runOnMainThread)
        self.launchModules = try container.decodeIfPresent([String: String].self, forKey: .launchModules)
    }
}

/// MetalFX upscaling mode (`REX_METAL_UPSCALE_MODE`).
public enum UpscaleMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    case metalFX = "metalfx"

    public var id: String { rawValue }
    public var label: String { self == .off ? "Off" : "MetalFX" }
}

/// Internal render-scale preset for the Metal backend (`REX_METAL_RENDER_SCALE`).
public enum RenderScalePreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case s075 = "0.75"
    case s100 = "1.0"
    case s150 = "1.5"

    public var id: String { rawValue }
    public var label: String { rawValue + "x" }
}

/// Refresh rate the guest title sees (`ui.video_mode_refresh_rate`). 120 Hz unlocks 60 FPS in titles that pace to it.
public enum GuestRefreshRate: Int, Codable, CaseIterable, Identifiable, Sendable {
    case hz60 = 60
    case hz120 = 120

    public var id: Int { rawValue }
    public var label: String { self == .hz60 ? "60 Hz (Console Default)" : "120 Hz (60 FPS Unlock)" }
    public var shortLabel: String { "\(rawValue) Hz" }
}

/// How an iOS title is executed: the bundled per-game AOT dylib, or the universal zero-JIT interpreter.
public enum ExecutionMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Native AOT when a game dylib is bundled, else Universal VM.
    case auto
    case nativeAOT
    case universalVM

    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .auto: return "Auto"
        case .nativeAOT: return "Native AOT"
        case .universalVM: return "Zero-JIT VM"
        }
    }
}

/// Global engine choice. `.forceUniversalVM` runs every title, even ones with a bundled AOT dylib,
/// on the Universal Zero-JIT VM (`librexppc-vm.dylib`). A per-game `ExecutionMode` still wins.
public enum ExecutionEngineMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto
    case forceUniversalVM

    public var id: String { rawValue }
    public var label: String { self == .auto ? "Auto (AOT + VM Fallback)" : "Force Zero-JIT VM" }
}

/// Per-game settings overrides stored inside `LauncherSettings.gameOverrides`.
/// Every field is optional (`nil` = inherit global `LauncherSettings` value).
public struct PerGameSettingsOverride: Equatable, Codable, Sendable {
    public static let touchControlsAlways = "always"
    public static let touchControlsHidden = "hidden"

    public var showFPS: Bool?
    public var precompileShadersBeforePlay: Bool?
    public var renderScale: Double?
    /// iOS virtual gamepad override: `nil` = Auto/Global, `"always"` = Always On, `"hidden"` = Hidden.
    public var touchControlsOverride: String?
    /// iPhone rumble haptics override: `nil` = inherit global `LauncherSettings.hapticsEnabled`.
    public var hapticsEnabled: Bool?
    /// GPU frame generation (2x) override: `nil` = inherit global `LauncherSettings.frameGeneration`.
    public var frameGeneration: Bool?
    /// MetalFX upscaling override: `nil` = inherit global `LauncherSettings.upscaleMode`.
    public var upscaleMode: UpscaleMode?
    /// Metal render-scale override: `nil` = inherit global `LauncherSettings.metalRenderScale`.
    public var metalRenderScale: RenderScalePreset?
    /// Execution mode override: `nil` = `.auto`.
    public var executionMode: ExecutionMode?
    /// Guest refresh rate override: `nil` = inherit global `LauncherSettings.guestRefreshRate`.
    public var guestRefreshRate: GuestRefreshRate?

    public init(
        showFPS: Bool? = nil,
        precompileShadersBeforePlay: Bool? = nil,
        renderScale: Double? = nil,
        touchControlsOverride: String? = nil,
        hapticsEnabled: Bool? = nil,
        frameGeneration: Bool? = nil,
        upscaleMode: UpscaleMode? = nil,
        metalRenderScale: RenderScalePreset? = nil,
        executionMode: ExecutionMode? = nil,
        guestRefreshRate: GuestRefreshRate? = nil
    ) {
        self.executionMode = executionMode
        self.guestRefreshRate = guestRefreshRate
        self.upscaleMode = upscaleMode
        self.metalRenderScale = metalRenderScale
        self.hapticsEnabled = hapticsEnabled
        self.frameGeneration = frameGeneration
        self.showFPS = showFPS
        self.precompileShadersBeforePlay = precompileShadersBeforePlay
        self.renderScale = renderScale.map { min(max($0, 0.5), 2.0) }
        self.touchControlsOverride = Self.normalizedTouchControlsOverride(touchControlsOverride)
    }

    private enum CodingKeys: String, CodingKey {
        case showFPS, precompileShadersBeforePlay, renderScale, touchControlsOverride, hapticsEnabled, frameGeneration, upscaleMode, metalRenderScale, executionMode, guestRefreshRate
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.showFPS = try container.decodeIfPresent(Bool.self, forKey: .showFPS)
        self.precompileShadersBeforePlay = try container.decodeIfPresent(Bool.self, forKey: .precompileShadersBeforePlay)
        if let rawScale = try container.decodeIfPresent(Double.self, forKey: .renderScale) {
            self.renderScale = min(max(rawScale, 0.5), 2.0)
        } else {
            self.renderScale = nil
        }
        let rawTouch = try container.decodeIfPresent(String.self, forKey: .touchControlsOverride)
        self.touchControlsOverride = Self.normalizedTouchControlsOverride(rawTouch)
        self.hapticsEnabled = try container.decodeIfPresent(Bool.self, forKey: .hapticsEnabled)
        self.frameGeneration = try container.decodeIfPresent(Bool.self, forKey: .frameGeneration)
        // Unknown raw values (older/newer builds) fall back to inherit rather than failing the whole file.
        self.upscaleMode = (try? container.decodeIfPresent(UpscaleMode.self, forKey: .upscaleMode)) ?? nil
        self.metalRenderScale = (try? container.decodeIfPresent(RenderScalePreset.self, forKey: .metalRenderScale)) ?? nil
        self.executionMode = (try? container.decodeIfPresent(ExecutionMode.self, forKey: .executionMode)) ?? nil
        self.guestRefreshRate = (try? container.decodeIfPresent(GuestRefreshRate.self, forKey: .guestRefreshRate)) ?? nil
    }

    public var isEmpty: Bool {
        showFPS == nil
            && precompileShadersBeforePlay == nil
            && renderScale == nil
            && touchControlsOverride == nil
            && hapticsEnabled == nil
            && frameGeneration == nil
            && upscaleMode == nil
            && metalRenderScale == nil
            && executionMode == nil
            && guestRefreshRate == nil
    }

    /// Maps `touchControlsOverride` (`"always"` / `"hidden"` / `nil`) to an optional in-game visibility override.
    public var resolvedTouchOverlayOverride: Bool? {
        switch touchControlsOverride?.lowercased() {
        case Self.touchControlsAlways:
            return true
        case Self.touchControlsHidden:
            return false
        default:
            return nil
        }
    }

    private static func normalizedTouchControlsOverride(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty
        else {
            return nil
        }
        if trimmed == touchControlsAlways || trimmed == touchControlsHidden {
            return trimmed
        }
        return nil
    }
}

/// Top-level persisted launcher settings.
public struct LauncherSettings: Equatable, Codable, Sendable {
    public var launchersDirectoryPath: String
    public var applicationSupportDirectoryPath: String
    public var video: VideoDefaults
    public var performanceProfile: PerformanceProfile
    public var splitScreen: SplitScreenConfig
    public var touchPad: TouchPadLayout
    public var gameOverrides: [String: PerGameSettingsOverride]
    /// Drive iPhone Taptic haptics from game controller rumble (virtual pad only).
    public var hapticsEnabled: Bool
    /// GPU frame generation (2x, e.g. 30 to 60 FPS). Opt-in.
    public var frameGeneration: Bool
    /// MetalFX spatial upscaling. Default off.
    public var upscaleMode: UpscaleMode
    /// Metal internal render scale. Default 1.0x.
    public var metalRenderScale: RenderScalePreset
    /// Global execution engine; per-game `executionMode` overrides take precedence.
    public var executionEngine: ExecutionEngineMode
    /// Refresh rate the guest sees. Default 60 Hz (console default).
    public var guestRefreshRate: GuestRefreshRate
    /// iOS: save the running game when the app goes to the background so the next launch can resume it. Default on.
    public var quickResumeEnabled: Bool
    /// Player 1's gamertag as typed (see `sanitizeGamertag`). Empty keeps the engine default, "User".
    public var gamertag: String

    public init(
        launchersDirectoryPath: String = LauncherSettings.defaultLaunchersDirectoryPath(),
        applicationSupportDirectoryPath: String = LauncherSettings.defaultApplicationSupportDirectoryPath(),
        video: VideoDefaults = VideoDefaults(),
        performanceProfile: PerformanceProfile = .balanced,
        splitScreen: SplitScreenConfig = SplitScreenConfig(),
        touchPad: TouchPadLayout = TouchPadLayout(),
        gameOverrides: [String: PerGameSettingsOverride] = [:],
        hapticsEnabled: Bool = true,
        frameGeneration: Bool = false,
        upscaleMode: UpscaleMode = .off,
        metalRenderScale: RenderScalePreset = .s100,
        executionEngine: ExecutionEngineMode = .auto,
        guestRefreshRate: GuestRefreshRate = .hz60,
        quickResumeEnabled: Bool = true,
        gamertag: String = ""
    ) {
        self.executionEngine = executionEngine
        self.guestRefreshRate = guestRefreshRate
        self.quickResumeEnabled = quickResumeEnabled
        self.gamertag = gamertag
        self.upscaleMode = upscaleMode
        self.metalRenderScale = metalRenderScale
        self.hapticsEnabled = hapticsEnabled
        self.frameGeneration = frameGeneration
        self.launchersDirectoryPath = launchersDirectoryPath
        self.applicationSupportDirectoryPath = applicationSupportDirectoryPath
        self.video = video
        self.performanceProfile = performanceProfile
        self.splitScreen = splitScreen
        self.touchPad = touchPad
        self.gameOverrides = gameOverrides
    }

    private enum CodingKeys: String, CodingKey {
        case launchersDirectoryPath
        case applicationSupportDirectoryPath
        case video
        case performanceProfile
        case splitScreen
        case touchPad
        case gameOverrides
        case hapticsEnabled
        case frameGeneration
        case upscaleMode
        case metalRenderScale
        case executionEngine
        case guestRefreshRate
        case quickResumeEnabled
        case gamertag
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.launchersDirectoryPath =
            try container.decodeIfPresent(String.self, forKey: .launchersDirectoryPath)
            ?? Self.defaultLaunchersDirectoryPath()
        self.applicationSupportDirectoryPath =
            try container.decodeIfPresent(String.self, forKey: .applicationSupportDirectoryPath)
            ?? Self.defaultApplicationSupportDirectoryPath()
        self.video = try container.decodeIfPresent(VideoDefaults.self, forKey: .video) ?? VideoDefaults()
        self.performanceProfile =
            try container.decodeIfPresent(PerformanceProfile.self, forKey: .performanceProfile) ?? .balanced
        self.splitScreen =
            try container.decodeIfPresent(SplitScreenConfig.self, forKey: .splitScreen) ?? SplitScreenConfig()
        self.touchPad = try container.decodeIfPresent(TouchPadLayout.self, forKey: .touchPad) ?? TouchPadLayout()
        self.gameOverrides =
            LegacySupportMigration.normalizeKeys(
                try container.decodeIfPresent([String: PerGameSettingsOverride].self, forKey: .gameOverrides) ?? [:])
        self.hapticsEnabled = try container.decodeIfPresent(Bool.self, forKey: .hapticsEnabled) ?? true
        self.frameGeneration = try container.decodeIfPresent(Bool.self, forKey: .frameGeneration) ?? false
        self.upscaleMode = (try? container.decodeIfPresent(UpscaleMode.self, forKey: .upscaleMode)) ?? .off
        self.metalRenderScale = (try? container.decodeIfPresent(RenderScalePreset.self, forKey: .metalRenderScale)) ?? .s100
        self.executionEngine = (try? container.decodeIfPresent(ExecutionEngineMode.self, forKey: .executionEngine)) ?? .auto
        self.guestRefreshRate = (try? container.decodeIfPresent(GuestRefreshRate.self, forKey: .guestRefreshRate)) ?? .hz60
        self.quickResumeEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .quickResumeEnabled)) ?? true
        self.gamertag = (try? container.decodeIfPresent(String.self, forKey: .gamertag)) ?? ""
    }

    /// Xbox 360 gamertag limit, matching the engine's `UserProfile::SanitizeName`.
    public static let gamertagMaxLength = 15
    /// `REX_USER_GAMERTAG` and the `xam.gamertag` setting (`REX_CVAR_XAM_GAMERTAG`) both name player 1.
    public static let gamertagEnvKeys = ["REX_USER_GAMERTAG", "REX_CVAR_XAM_GAMERTAG"]

    /// Same rules as the engine: leading whitespace dropped, printable ASCII only, at most 15 characters, trailing
    /// spaces dropped. `trimming: false` keeps the trailing space so a text field can still type "Big Boss".
    public static func sanitizeGamertag(_ raw: String, trimming: Bool = true) -> String {
        let start = trimming ? raw.drop(while: { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" }) : Substring(raw)
        var clean = String(start.filter { $0.isASCII && (0x20...0x7E).contains($0.asciiValue ?? 0) }.prefix(gamertagMaxLength))
        if trimming { while clean.hasSuffix(" ") { clean.removeLast() } }
        return clean
    }

    /// Env that names player 1, or nothing when the gamertag is empty (the engine then uses "User").
    public var gamertagEnvironment: [String: String] {
        let tag = Self.sanitizeGamertag(gamertag)
        guard !tag.isEmpty else { return [:] }
        return Dictionary(uniqueKeysWithValues: Self.gamertagEnvKeys.map { ($0, tag) })
    }

    /// Effective frame-generation setting for the game keyed by `titleKey` (per-game override, else global).
    public func effectiveFrameGeneration(for titleKey: String) -> Bool {
        gameOverrides[titleKey]?.frameGeneration ?? frameGeneration
    }

    public func effectiveUpscaleMode(for titleKey: String) -> UpscaleMode {
        gameOverrides[titleKey]?.upscaleMode ?? upscaleMode
    }

    public func effectiveMetalRenderScale(for titleKey: String) -> RenderScalePreset {
        gameOverrides[titleKey]?.metalRenderScale ?? metalRenderScale
    }

    /// Engine cvar `ui.video_mode_refresh_rate` (rexglue reads `REX_CVAR_<SECTION>_<NAME>`).
    public static let refreshRateEnvKey = "REX_CVAR_UI_VIDEO_MODE_REFRESH_RATE"

    public func effectiveGuestRefreshRate(for titleKey: String) -> GuestRefreshRate {
        gameOverrides[titleKey]?.guestRefreshRate ?? guestRefreshRate
    }

    /// Engine env for MetalFX upscaling + Metal render scale (always set so per-game switches take effect).
    public func upscaleEnvironment(for titleKey: String) -> [String: String] {
        [
            "REX_METAL_UPSCALE_MODE": effectiveUpscaleMode(for: titleKey).rawValue,
            "REX_METAL_RENDER_SCALE": effectiveMetalRenderScale(for: titleKey).rawValue,
        ]
    }

    /// Effective rumble-haptics setting for `game` (per-game override, else global).
    public func effectiveHapticsEnabled(for game: GameEntry) -> Bool {
        override(for: game).hapticsEnabled ?? hapticsEnabled
    }

    /// Returns the stored per-game override for `game`, keyed by its title id (`gameOverrides["415608C3"]`).
    public func override(for game: GameEntry) -> PerGameSettingsOverride {
        gameOverrides[game.titleKey] ?? PerGameSettingsOverride()
    }

    /// Computes effective `VideoDefaults` for `game` by layering per-game overrides over global defaults.
    public func effectiveVideo(for game: GameEntry, forcePrecompileShaders: Bool = false) -> VideoDefaults {
        let perGame = override(for: game)
        return VideoDefaults(
            fullscreen: video.fullscreen,
            vsync: video.vsync,
            renderScale: perGame.renderScale ?? video.renderScale,
            showFPS: perGame.showFPS ?? video.showFPS,
            precompileShadersBeforePlay: forcePrecompileShaders
                || (perGame.precompileShadersBeforePlay ?? video.precompileShadersBeforePlay)
        )
    }

    /// Computes the optional in-game virtual gamepad visibility override (`true` = always, `false` = hidden, `nil` = auto).
    public func effectiveTouchControlsOverride(for game: GameEntry) -> Bool? {
        override(for: game).resolvedTouchOverlayOverride
    }

    public var launchersDirectoryURL: URL {
        URL(fileURLWithPath: (launchersDirectoryPath as NSString).expandingTildeInPath, isDirectory: true)
    }

    public var applicationSupportDirectoryURL: URL {
        URL(fileURLWithPath: (applicationSupportDirectoryPath as NSString).expandingTildeInPath, isDirectory: true)
    }

    public static func defaultLaunchersDirectoryPath() -> String {
        "~/Games/Launchers"
    }

    public static func defaultApplicationSupportDirectoryPath() -> String {
        "~/Library/Application Support"
    }
}
