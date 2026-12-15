// SPDX-License-Identifier: 0BSD

import CoreGraphics
import Foundation

/// Stable ids for individually hideable touch controls (match the geometry control labels).
public enum TouchControlID {
    public static let dpad = "DPAD"
    public static let leftStick = "LS"
    public static let rightStick = "RS"
}

/// Built-in touch layout presets.
public enum TouchLayoutPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case standardXbox
    case arcadeOneHanded
    case racing
    case minimal

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .standardXbox: return "Standard Xbox"
        case .arcadeOneHanded: return "Arcade / Peggle (1-Handed)"
        case .racing: return "Racing"
        case .minimal: return "Minimal"
        }
    }
}

/// Whether edits in the touch layout editor apply to the active game or the global default.
public enum TouchLayoutEditScope: String, CaseIterable, Identifiable, Equatable, Sendable {
    case thisGame
    case globalDefault

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .thisGame: return "This Game"
        case .globalDefault: return "Global Default"
        }
    }
}

/// Normalized cluster center inside the touch canvas (`0...1` on both axes).
public struct TouchControlPlacement: Equatable, Codable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = min(max(x, 0), 1)
        self.y = min(max(y, 0), 1)
    }

    private enum CodingKeys: String, CodingKey {
        case x
        case y
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let x = try container.decodeIfPresent(Double.self, forKey: .x) ?? 0.5
        let y = try container.decodeIfPresent(Double.self, forKey: .y) ?? 0.5
        self.init(x: x, y: y)
    }
}

/// User-customized touch layout, motion aiming, and auto-hide preferences.
public struct TouchLayoutProfile: Equatable, Codable, Sendable {
    public static let scaleRange: ClosedRange<Double> = 0.6...1.5
    public static let opacityRange: ClosedRange<Double> = 0.15...1.0

    public var preset: TouchLayoutPreset
    /// Cluster raw value -> normalized center. Missing clusters use the preset/base anchor.
    public var placements: [String: TouchControlPlacement]
    /// Control labels (`"X"`, `"LT"`, `TouchControlID.dpad`, ...) that are not drawn or hit-tested.
    public var hiddenControls: Set<String>
    public var scale: Double { didSet { scale = Self.clamp(scale, Self.scaleRange) } }
    public var opacity: Double { didSet { opacity = Self.clamp(opacity, Self.opacityRange) } }
    public var autoHideWhenControllerConnected: Bool
    public var gyroMode: GyroAimMode
    public var gyroSensitivity: Double { didSet { gyroSensitivity = Self.clamp(gyroSensitivity, GyroAimProcessor.sensitivityRange) } }
    public var gyroInvertY: Bool

    private enum CodingKeys: String, CodingKey {
        case preset
        case placements
        case hiddenControls
        case scale
        case opacity
        case autoHideWhenControllerConnected
        case gyroMode
        case gyroSensitivity
        case gyroInvertY
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case controlScale
        case autoHideWithHardwareController
        case clusterOffsets
    }

    public init(
        preset: TouchLayoutPreset = .standardXbox,
        placements: [String: TouchControlPlacement] = [:],
        hiddenControls: Set<String> = [],
        scale: Double = 1.0,
        opacity: Double = 0.62,
        autoHideWhenControllerConnected: Bool = true,
        gyroMode: GyroAimMode = .off,
        gyroSensitivity: Double = 1.0,
        gyroInvertY: Bool = false
    ) {
        self.preset = preset
        self.placements = placements
        self.hiddenControls = hiddenControls
        self.scale = Self.clamp(scale, Self.scaleRange)
        self.opacity = Self.clamp(opacity, Self.opacityRange)
        self.autoHideWhenControllerConnected = autoHideWhenControllerConnected
        self.gyroMode = gyroMode
        self.gyroSensitivity = Self.clamp(gyroSensitivity, GyroAimProcessor.sensitivityRange)
        self.gyroInvertY = gyroInvertY
    }

    /// Backward-compatible decode: tolerates missing fields from older global-only JSON,
    /// unknown future enum values, out-of-range numbers, and legacy `TouchPadLayout` keys.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)

        let rawPreset = try container.decodeIfPresent(String.self, forKey: .preset)
        let preset = rawPreset.flatMap(TouchLayoutPreset.init(rawValue:)) ?? .standardXbox

        let placements: [String: TouchControlPlacement]
        if let decoded = try container.decodeIfPresent([String: TouchControlPlacement].self, forKey: .placements) {
            placements = decoded
        } else if let offsets = try legacy.decodeIfPresent([String: NormalizedOffset].self, forKey: .clusterOffsets) {
            var converted: [String: TouchControlPlacement] = [:]
            for cluster in TouchControlCluster.allCases {
                if let offset = offsets[cluster.rawValue] {
                    let base = MultiTouchGamepadGeometry.baseAnchor(for: cluster)
                    converted[cluster.rawValue] = TouchControlPlacement(x: base.x + offset.x, y: base.y + offset.y)
                }
            }
            placements = converted
        } else {
            placements = [:]
        }

        let hiddenControls = try container.decodeIfPresent(Set<String>.self, forKey: .hiddenControls) ?? []
        let scale = try container.decodeIfPresent(Double.self, forKey: .scale)
            ?? legacy.decodeIfPresent(Double.self, forKey: .controlScale)
            ?? 1.0
        let opacity = try container.decodeIfPresent(Double.self, forKey: .opacity) ?? 0.62
        let autoHide = try container.decodeIfPresent(Bool.self, forKey: .autoHideWhenControllerConnected)
            ?? legacy.decodeIfPresent(Bool.self, forKey: .autoHideWithHardwareController)
            ?? true
        let rawGyro = try container.decodeIfPresent(String.self, forKey: .gyroMode)
        let gyroMode = rawGyro.flatMap(GyroAimMode.init(rawValue:)) ?? .off
        let gyroSensitivity = try container.decodeIfPresent(Double.self, forKey: .gyroSensitivity) ?? 1.0
        let gyroInvertY = try container.decodeIfPresent(Bool.self, forKey: .gyroInvertY) ?? false

        self.init(
            preset: preset,
            placements: placements,
            hiddenControls: hiddenControls,
            scale: scale,
            opacity: opacity,
            autoHideWhenControllerConnected: autoHide,
            gyroMode: gyroMode,
            gyroSensitivity: gyroSensitivity,
            gyroInvertY: gyroInvertY
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(preset, forKey: .preset)
        try container.encode(placements, forKey: .placements)
        try container.encode(hiddenControls, forKey: .hiddenControls)
        try container.encode(scale, forKey: .scale)
        try container.encode(opacity, forKey: .opacity)
        try container.encode(autoHideWhenControllerConnected, forKey: .autoHideWhenControllerConnected)
        try container.encode(gyroMode, forKey: .gyroMode)
        try container.encode(gyroSensitivity, forKey: .gyroSensitivity)
        try container.encode(gyroInvertY, forKey: .gyroInvertY)
    }

    /// Seeds a profile from the legacy Settings touch layout so existing users keep their tweaks.
    public init(legacy layout: TouchPadLayout) {
        var placements: [String: TouchControlPlacement] = [:]
        for cluster in TouchControlCluster.allCases where layout.clusterOffsets[cluster.rawValue] != nil {
            let base = MultiTouchGamepadGeometry.baseAnchor(for: cluster)
            let offset = layout.offset(for: cluster)
            placements[cluster.rawValue] = TouchControlPlacement(x: base.x + offset.x, y: base.y + offset.y)
        }
        self.init(
            placements: placements,
            scale: layout.controlScale,
            opacity: layout.opacity,
            autoHideWhenControllerConnected: layout.autoHideWithHardwareController
        )
    }

    /// Layout values for a built-in preset; keeps the caller's gyro/auto-hide choices.
    public static func preset(_ preset: TouchLayoutPreset) -> TouchLayoutProfile {
        switch preset {
        case .standardXbox:
            return TouchLayoutProfile()
        case .arcadeOneHanded:
            // Right-hand cluster: big A/B over the stick, both bumpers along the top-right edge.
            return TouchLayoutProfile(
                preset: .arcadeOneHanded,
                placements: [
                    TouchControlCluster.leftStick.rawValue: TouchControlPlacement(x: 0.80, y: 0.72),
                    TouchControlCluster.faceButtons.rawValue: TouchControlPlacement(x: 0.88, y: 0.36),
                    TouchControlCluster.leftShoulders.rawValue: TouchControlPlacement(x: 0.64, y: 0.16),
                    TouchControlCluster.rightShoulders.rawValue: TouchControlPlacement(x: 0.88, y: 0.16),
                ],
                hiddenControls: ["X", "Y", "LT", "RT", "BACK", TouchControlID.dpad, TouchControlID.rightStick],
                scale: 1.35,
                opacity: 0.7
            )
        case .racing:
            // Oversized LT/RT brake & throttle triggers, left steering stick, and clean ABXY above RT.
            return TouchLayoutProfile(
                preset: .racing,
                placements: [
                    TouchControlCluster.leftShoulders.rawValue: TouchControlPlacement(x: 0.12, y: 0.24),
                    TouchControlCluster.leftStick.rawValue: TouchControlPlacement(x: 0.12, y: 0.68),
                    TouchControlCluster.faceButtons.rawValue: TouchControlPlacement(x: 0.88, y: 0.32),
                    TouchControlCluster.rightShoulders.rawValue: TouchControlPlacement(x: 0.88, y: 0.78),
                ],
                hiddenControls: ["LB", "RB", "BACK", TouchControlID.dpad, TouchControlID.rightStick],
                scale: 1.25,
                opacity: 0.68
            )
        case .minimal:
            return TouchLayoutProfile(
                preset: .minimal,
                hiddenControls: ["X", "Y", "LT", "RT", "BACK", "M360", "START", TouchControlID.dpad]
            )
        }
    }

    /// Replaces layout fields with `preset` while keeping motion and auto-hide settings.
    public mutating func apply(preset: TouchLayoutPreset) {
        var next = Self.preset(preset)
        next.autoHideWhenControllerConnected = autoHideWhenControllerConnected
        next.gyroMode = gyroMode
        next.gyroSensitivity = gyroSensitivity
        next.gyroInvertY = gyroInvertY
        self = next
    }

    public func placement(for cluster: TouchControlCluster) -> TouchControlPlacement {
        if let stored = placements[cluster.rawValue] { return stored }
        let base = MultiTouchGamepadGeometry.baseAnchor(for: cluster)
        return TouchControlPlacement(x: base.x, y: base.y)
    }

    public mutating func setPlacement(_ placement: TouchControlPlacement, for cluster: TouchControlCluster) {
        placements[cluster.rawValue] = placement
    }

    /// Whether any control of `cluster` is still visible.
    public func isClusterVisible(_ cluster: TouchControlCluster) -> Bool {
        let ids: [String]
        switch cluster {
        case .leftShoulders: ids = ["LT", "LB"]
        case .rightShoulders: ids = ["RB", "RT"]
        case .centerCluster: ids = ["BACK", "M360", "START"]
        case .leftStick: ids = [TouchControlID.leftStick]
        case .dpad: ids = [TouchControlID.dpad]
        case .rightStick: ids = [TouchControlID.rightStick]
        case .faceButtons: ids = ["A", "B", "X", "Y"]
        }
        return ids.contains { !hiddenControls.contains($0) }
    }

    /// Projects opacity/scale onto `base` (sticks/haptics stay); positions travel separately as
    /// `placements` because legacy offsets are clamped to ±0.25 around the default anchors.
    public func applied(to base: TouchPadLayout) -> TouchPadLayout {
        var layout = base
        layout.opacity = opacity
        layout.controlScale = scale
        layout.autoHideWithHardwareController = autoHideWhenControllerConnected
        layout.clusterOffsets = [:]
        return layout
    }

    /// Geometry for this profile on a canvas.
    public func geometry(
        canvasSize: CGSize,
        safeInsets: TouchEdgeInsets = .zero,
        base: TouchPadLayout = TouchPadLayout()
    ) -> MultiTouchGamepadGeometry {
        MultiTouchGamepadGeometry(
            canvasSize: canvasSize,
            safeInsets: safeInsets,
            layout: applied(to: base),
            hiddenControls: hiddenControls,
            placements: placements
        )
    }

    private static func clamp(_ value: Double, _ range: ClosedRange<Double>) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }
}

/// `UserDefaults` persistence for touch layouts: per-title override, then global, then caller fallback.
public struct TouchLayoutStore {
    public static let globalKey = "metal360.touchLayout.global"
    public static let titleKeyPrefix = "metal360.touchLayout.title."

    /// Normalizes a game/title identifier to the canonical storage key:
    /// trims whitespace, upper-cases 8-digit hex Xbox 360 title IDs (stripping display suffixes),
    /// preserves non-hex slugs, and returns `nil` for empty/whitespace-only inputs.
    public static func canonicalTitleKey(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return TitleID.parse(trimmed) ?? trimmed
    }

    public static func titleKey(_ titleKey: String) -> String {
        let canonical = canonicalTitleKey(titleKey) ?? titleKey
        return "\(titleKeyPrefix)\(canonical)"
    }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load(titleKey: String? = nil, fallback: TouchLayoutProfile = TouchLayoutProfile()) -> TouchLayoutProfile {
        if let canonical = Self.canonicalTitleKey(titleKey) {
            if let profile = decode(Self.titleKey(canonical)) { return profile }
            if let raw = titleKey, raw != canonical, let legacy = decode("\(Self.titleKeyPrefix)\(raw)") {
                return legacy
            }
        }
        return loadGlobal(fallback: fallback)
    }

    public func loadGlobal(fallback: TouchLayoutProfile = TouchLayoutProfile()) -> TouchLayoutProfile {
        decode(Self.globalKey) ?? fallback
    }

    public func hasGlobal() -> Bool {
        defaults.data(forKey: Self.globalKey) != nil
    }

    /// Saves to the title override when a non-empty `titleKey` is given, otherwise the global layout.
    public func save(_ profile: TouchLayoutProfile, titleKey: String? = nil) {
        guard let data = try? JSONEncoder().encode(profile) else { return }
        if let canonical = Self.canonicalTitleKey(titleKey) {
            defaults.set(data, forKey: Self.titleKey(canonical))
            if let raw = titleKey, raw != canonical {
                defaults.removeObject(forKey: "\(Self.titleKeyPrefix)\(raw)")
            }
        } else {
            defaults.set(data, forKey: Self.globalKey)
        }
    }

    public func hasOverride(titleKey: String) -> Bool {
        guard let canonical = Self.canonicalTitleKey(titleKey) else { return false }
        if defaults.data(forKey: Self.titleKey(canonical)) != nil { return true }
        return titleKey != canonical && defaults.data(forKey: "\(Self.titleKeyPrefix)\(titleKey)") != nil
    }

    public func removeOverride(titleKey: String) {
        guard let canonical = Self.canonicalTitleKey(titleKey) else { return }
        defaults.removeObject(forKey: Self.titleKey(canonical))
        if titleKey != canonical {
            defaults.removeObject(forKey: "\(Self.titleKeyPrefix)\(titleKey)")
        }
    }

    /// Removes the per-game override for `titleKey` and returns the effective global/fallback layout.
    @discardableResult
    public func resetOverride(titleKey: String, fallback: TouchLayoutProfile = TouchLayoutProfile()) -> TouchLayoutProfile {
        removeOverride(titleKey: titleKey)
        return loadGlobal(fallback: fallback)
    }

    /// Sorted list of canonical title keys that currently have a saved per-game layout override.
    public func overriddenTitleKeys() -> [String] {
        defaults.dictionaryRepresentation().keys
            .compactMap { key -> String? in
                guard key.hasPrefix(Self.titleKeyPrefix) else { return nil }
                let suffix = String(key.dropFirst(Self.titleKeyPrefix.count))
                return suffix.isEmpty ? nil : suffix
            }
            .sorted()
    }

    public func removeGlobal() {
        defaults.removeObject(forKey: Self.globalKey)
    }

    private func decode(_ key: String) -> TouchLayoutProfile? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(TouchLayoutProfile.self, from: data)
    }
}

/// Pure state machine for the in-game touch layout editor's scope, reset, and save behavior.
public struct TouchLayoutEditorState: Equatable, Sendable {
    public let canonicalTitleKey: String?
    public let fallback: TouchLayoutProfile
    public private(set) var scope: TouchLayoutEditScope
    public private(set) var initialProfile: TouchLayoutProfile
    public private(set) var hasSavedOverride: Bool
    public private(set) var didClearOverride: Bool

    public init(
        titleKey: String?,
        currentProfile: TouchLayoutProfile,
        fallback: TouchLayoutProfile = TouchLayoutProfile(),
        store: TouchLayoutStore
    ) {
        let canonical = TouchLayoutStore.canonicalTitleKey(titleKey)
        self.canonicalTitleKey = canonical
        self.fallback = fallback
        self.scope = canonical != nil ? .thisGame : .globalDefault
        self.initialProfile = currentProfile
        self.hasSavedOverride = canonical.map { store.hasOverride(titleKey: $0) } ?? false
        self.didClearOverride = false
    }

    public func hasUnsavedChanges(currentProfile: TouchLayoutProfile) -> Bool {
        currentProfile != initialProfile
    }

    public func isUsingPerGameOverride(currentProfile: TouchLayoutProfile) -> Bool {
        guard canonicalTitleKey != nil, scope == .thisGame else { return false }
        if didClearOverride && !hasUnsavedChanges(currentProfile: currentProfile) {
            return false
        }
        return hasSavedOverride || hasUnsavedChanges(currentProfile: currentProfile)
    }

    public func canResetToDefault(currentProfile: TouchLayoutProfile, store: TouchLayoutStore) -> Bool {
        switch scope {
        case .thisGame:
            guard canonicalTitleKey != nil else { return false }
            let global = store.loadGlobal(fallback: fallback)
            return hasSavedOverride || currentProfile != global
        case .globalDefault:
            return store.hasGlobal() || currentProfile != TouchLayoutProfile.preset(.standardXbox)
        }
    }

    /// Switches editing scope. If there are no unsaved edits, loads the target scope's saved profile.
    public mutating func selectScope(
        _ newScope: TouchLayoutEditScope,
        currentProfile: inout TouchLayoutProfile,
        store: TouchLayoutStore
    ) {
        let effectiveScope: TouchLayoutEditScope = canonicalTitleKey != nil ? newScope : .globalDefault
        guard effectiveScope != scope else { return }
        let dirty = hasUnsavedChanges(currentProfile: currentProfile)
        scope = effectiveScope
        if !dirty {
            let loaded: TouchLayoutProfile
            switch effectiveScope {
            case .thisGame:
                loaded = store.load(titleKey: canonicalTitleKey, fallback: fallback)
            case .globalDefault:
                loaded = store.loadGlobal(fallback: fallback)
            }
            currentProfile = loaded
            initialProfile = loaded
            didClearOverride = false
        }
    }

    /// Resets the current scope to its default (Global Default for `.thisGame`, Standard Xbox for `.globalDefault`).
    public mutating func resetToDefault(
        currentProfile: inout TouchLayoutProfile,
        store: TouchLayoutStore
    ) {
        switch scope {
        case .thisGame:
            if let canonicalTitleKey {
                store.removeOverride(titleKey: canonicalTitleKey)
            }
            let global = store.loadGlobal(fallback: fallback)
            currentProfile = global
            initialProfile = global
            hasSavedOverride = false
            didClearOverride = true
        case .globalDefault:
            store.removeGlobal()
            let factory = TouchLayoutProfile.preset(.standardXbox)
            currentProfile = factory
            initialProfile = factory
            didClearOverride = false
        }
    }

    /// Commits changes to `store` when the user taps Done.
    public mutating func commit(
        currentProfile: TouchLayoutProfile,
        store: TouchLayoutStore
    ) {
        let dirty = hasUnsavedChanges(currentProfile: currentProfile)
        switch scope {
        case .thisGame:
            guard let canonicalTitleKey else {
                if dirty || store.hasGlobal() {
                    store.save(currentProfile)
                }
                return
            }
            if didClearOverride && !dirty {
                store.removeOverride(titleKey: canonicalTitleKey)
                hasSavedOverride = false
                return
            }
            if dirty || hasSavedOverride {
                store.save(currentProfile, titleKey: canonicalTitleKey)
                hasSavedOverride = true
                didClearOverride = false
                initialProfile = currentProfile
            }
        case .globalDefault:
            if dirty {
                store.save(currentProfile)
                initialProfile = currentProfile
            }
        }
    }
}

/// Tracks physical controllers and decides whether the touch overlay fades out.
public struct TouchOverlayAutoHideState: Equatable, Sendable {
    public var autoHideEnabled: Bool
    public private(set) var physicalControllerCount: Int = 0

    public init(autoHideEnabled: Bool = true, physicalControllerCount: Int = 0) {
        self.autoHideEnabled = autoHideEnabled
        self.physicalControllerCount = max(0, physicalControllerCount)
    }

    /// Re-syncs from the current controller list (connect/disconnect notifications both call this).
    public mutating func controllersChanged(count: Int) {
        physicalControllerCount = max(0, count)
    }

    public var isHidden: Bool { autoHideEnabled && physicalControllerCount > 0 }
    public var allowsHitTesting: Bool { !isHidden }

    public func overlayOpacity(base: Double) -> Double { isHidden ? 0 : base }
}
