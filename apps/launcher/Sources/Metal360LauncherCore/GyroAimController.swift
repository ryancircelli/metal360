// SPDX-License-Identifier: 0BSD

import Foundation
#if os(iOS)
import CoreMotion
import UIKit
#endif

/// When device motion steers the right stick.
public enum GyroAimMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case off
    case whileAiming
    case alwaysOn

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off: return "Off"
        case .whileAiming: return "While Aiming (LT Held)"
        case .alwaysOn: return "Always On"
        }
    }
}

/// Pure gyro -> right-stick math so aiming feel is testable off-device.
public struct GyroAimProcessor: Equatable, Sendable {
    public static let sensitivityRange: ClosedRange<Double> = 0.2...3.0
    /// Screen-space rotation (rad/s) that gives full stick deflection at sensitivity 1.
    public static let fullDeflectionRate: Double = 2.0
    /// Samples older than this are treated as stale (app resumed, sensor hiccup) and ignored.
    public static let maxSampleInterval: Double = 0.25

    public var mode: GyroAimMode
    public var sensitivity: Double
    public var invertY: Bool
    /// Per-axis rate (rad/s) under which hand tremor is ignored.
    public var deadzone: Double

    public init(mode: GyroAimMode = .off, sensitivity: Double = 1.0, invertY: Bool = false, deadzone: Double = 0.05) {
        self.mode = mode
        self.sensitivity = min(max(sensitivity, Self.sensitivityRange.lowerBound), Self.sensitivityRange.upperBound)
        self.invertY = invertY
        self.deadzone = max(0, deadzone)
    }

    public init(profile: TouchLayoutProfile) {
        self.init(mode: profile.gyroMode, sensitivity: profile.gyroSensitivity, invertY: profile.gyroInvertY)
    }

    public func isActive(leftTrigger: Float) -> Bool {
        switch mode {
        case .off: return false
        case .alwaysOn: return true
        case .whileAiming: return leftTrigger > 0.5
        }
    }

    /// Converts screen-space rates (+yaw = turn right, +pitch = look up) into right-stick deflection
    /// (+X right, +Y up), clamped to `[-1, 1]`.
    public func stickDelta(pitchRate: Double, yawRate: Double, dt: Double, leftTrigger: Float) -> (rx: Float, ry: Float) {
        guard isActive(leftTrigger: leftTrigger), dt > 0, dt <= Self.maxSampleInterval else { return (0, 0) }
        let gain = sensitivity / Self.fullDeflectionRate
        let rx = shaped(yawRate) * gain
        let ry = shaped(pitchRate) * gain * (invertY ? -1 : 1)
        return (Float(min(max(rx, -1), 1)), Float(min(max(ry, -1), 1)))
    }

    private func shaped(_ rate: Double) -> Double {
        let magnitude = abs(rate)
        guard rate.isFinite, magnitude > deadzone else { return 0 }
        return (magnitude - deadzone) * (rate < 0 ? -1 : 1)
    }
}

#if os(iOS)
/// 60 Hz CoreMotion driver delivering screen-space `(pitchRate, yawRate, dt)` on the main queue.
@MainActor
public final class GyroAimMotionDriver {
    private let manager = CMMotionManager()
    private var lastTimestamp: TimeInterval?

    public init() {}

    public var isAvailable: Bool { manager.isDeviceMotionAvailable }
    public var isRunning: Bool { manager.isDeviceMotionActive }

    public func start(handler: @escaping @MainActor (_ pitchRate: Double, _ yawRate: Double, _ dt: Double) -> Void) {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        lastTimestamp = nil
        manager.deviceMotionUpdateInterval = 1.0 / 60.0
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let motion else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                let dt = self.lastTimestamp.map { motion.timestamp - $0 } ?? 0
                self.lastTimestamp = motion.timestamp
                let rates = Self.screenRates(motion.rotationRate, orientation: Self.interfaceOrientation())
                handler(rates.pitch, rates.yaw, dt)
            }
        }
    }

    public func stop() {
        manager.stopDeviceMotionUpdates()
        lastTimestamp = nil
    }

    /// Maps device-frame rotation (right-handed, +z out of the screen) to screen yaw-right / pitch-up.
    static func screenRates(_ r: CMRotationRate, orientation: UIInterfaceOrientation) -> (pitch: Double, yaw: Double) {
        switch orientation {
        case .landscapeRight: return (pitch: -r.y, yaw: -r.x) // device top points left
        case .landscapeLeft: return (pitch: r.y, yaw: r.x) // device top points right
        case .portraitUpsideDown: return (pitch: -r.x, yaw: r.y)
        default: return (pitch: r.x, yaw: -r.y)
        }
    }

    private static func interfaceOrientation() -> UIInterfaceOrientation {
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.effectiveGeometry.interfaceOrientation }
            .first ?? .landscapeRight
    }
}
#endif
