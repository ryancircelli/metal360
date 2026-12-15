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
    case minimal

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .standardXbox: return "Standard Xbox"
        case .arcadeOneHanded: return "Arcade / Peggle (1-Handed)"
        case .minimal: return "Minimal"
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
    public static func titleKey(_ titleKey: String) -> String { "metal360.touchLayout.title.\(titleKey)" }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load(titleKey: String? = nil, fallback: TouchLayoutProfile = TouchLayoutProfile()) -> TouchLayoutProfile {
        if let titleKey, let profile = decode(Self.titleKey(titleKey)) { return profile }
        return decode(Self.globalKey) ?? fallback
    }

    /// Saves to the title override when `titleKey` is given, otherwise the global layout.
    public func save(_ profile: TouchLayoutProfile, titleKey: String? = nil) {
        guard let data = try? JSONEncoder().encode(profile) else { return }
        defaults.set(data, forKey: titleKey.map(Self.titleKey) ?? Self.globalKey)
    }

    public func hasOverride(titleKey: String) -> Bool {
        defaults.data(forKey: Self.titleKey(titleKey)) != nil
    }

    public func removeOverride(titleKey: String) {
        defaults.removeObject(forKey: Self.titleKey(titleKey))
    }

    public func removeGlobal() {
        defaults.removeObject(forKey: Self.globalKey)
    }

    private func decode(_ key: String) -> TouchLayoutProfile? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(TouchLayoutProfile.self, from: data)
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
