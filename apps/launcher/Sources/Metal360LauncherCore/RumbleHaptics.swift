// SPDX-License-Identifier: 0BSD

import Foundation
#if os(iOS)
import CoreHaptics
import UIKit
#endif

/// CoreHaptics-style continuous haptic parameters derived from Xbox 360 rumble motors.
public struct RumbleHapticParameters: Equatable, Sendable {
    public static let idle = RumbleHapticParameters(intensity: 0, sharpness: 0)
    /// Sharpness of the low-frequency (left) motor alone.
    public static let leftSharpness: Float = 0.25
    /// Sharpness of the high-frequency (right) motor alone.
    public static let rightSharpness: Float = 0.80

    public var intensity: Float
    public var sharpness: Float

    public init(intensity: Float, sharpness: Float) {
        self.intensity = intensity
        self.sharpness = sharpness
    }

    /// Maps the engine's 16-bit motor speeds (`0...65535`) to intensity (strongest motor) and a
    /// sharpness blended between the heavy left and buzzy right motors by their strengths.
    public init(left: UInt16, right: UInt16) {
        let l = Float(left) / 65535
        let r = Float(right) / 65535
        let total = l + r
        guard total > 0 else {
            self = .idle
            return
        }
        intensity = min(max(l, r), 1)
        sharpness = (l * Self.leftSharpness + r * Self.rightSharpness) / total
    }
}

/// Destination for rumble haptics (CoreHaptics on iOS, a fake in tests).
public protocol RumbleHapticOutput: AnyObject {
    func apply(_ parameters: RumbleHapticParameters)
    func silence()
}

/// Gates and maps engine rumble callbacks onto a haptic output.
///
/// Rule: slot 0 only (the virtual pad), and only while `isEnabled` — the host sets it to the haptics
/// setting AND the virtual pad being connected, so a physical controller that hides the touch overlay
/// never makes the phone buzz.
public final class RumbleHapticsRouter: @unchecked Sendable {
    private let lock = NSLock()
    private let output: RumbleHapticOutput
    private var enabled = false

    public init(output: RumbleHapticOutput) {
        self.output = output
    }

    public var isEnabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return enabled }
        set {
            lock.lock()
            let changed = enabled != newValue
            enabled = newValue
            lock.unlock()
            if changed && !newValue { output.silence() }
        }
    }

    public func handle(userIndex: UInt32, left: UInt16, right: UInt16) {
        guard userIndex == 0, isEnabled else {
            if userIndex == 0 { output.silence() }
            return
        }
        output.apply(RumbleHapticParameters(left: left, right: right))
    }

    public func silence() { output.silence() }
}

#if os(iOS)
/// One continuous looping CoreHaptics player, retuned with `sendParameters` (coalesced) as rumble changes.
public final class CoreHapticsRumbleOutput: RumbleHapticOutput {
    /// Minimum spacing between parameter sends; the newest value wins when updates arrive faster.
    private static let minInterval: TimeInterval = 0.03
    /// Base event sharpness; the dynamic sharpness control is additive (-1...1) around it.
    private static let baseSharpness: Float = 0.5

    private let queue = DispatchQueue(label: "metal360.rumble.haptics")
    private var engine: CHHapticEngine?
    private var player: CHHapticAdvancedPatternPlayer?
    private var pending: RumbleHapticParameters = .idle
    private var lastSend = Date.distantPast
    private var trailingScheduled = false
    private var resignObserver: NSObjectProtocol?

    public static var isSupported: Bool { CHHapticEngine.capabilitiesForHardware().supportsHaptics }

    public init() {
        resignObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.silence() }
    }

    deinit {
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        player = nil
        engine?.stop()
    }

    public func apply(_ parameters: RumbleHapticParameters) {
        guard Self.isSupported else { return }
        queue.async { [self] in
            pending = parameters
            flush()
        }
    }

    public func silence() {
        queue.async { [self] in
            pending = .idle
            stopPlayer()
        }
    }

    private func flush() {
        guard pending.intensity > 0 else { return stopPlayer() }
        let wait = Self.minInterval - Date().timeIntervalSince(lastSend)
        if wait > 0 {
            guard !trailingScheduled else { return }
            trailingScheduled = true
            queue.asyncAfter(deadline: .now() + wait) { [self] in
                trailingScheduled = false
                flush()
            }
            return
        }
        send(pending)
    }

    private func send(_ p: RumbleHapticParameters) {
        do {
            let player = try ensurePlayer()
            try player.sendParameters([
                CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: p.intensity, relativeTime: 0),
                CHHapticDynamicParameter(
                    parameterID: .hapticSharpnessControl, value: p.sharpness - Self.baseSharpness, relativeTime: 0),
            ], atTime: CHHapticTimeImmediate)
            lastSend = Date()
        } catch {
            stopPlayer()  // drop the stale player; the next update rebuilds it
        }
    }

    private func ensurePlayer() throws -> CHHapticAdvancedPatternPlayer {
        if let player { return player }
        let engine = try self.engine ?? makeEngine()
        let event = CHHapticEvent(
            eventType: .hapticContinuous,
            parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: Self.baseSharpness),
            ],
            relativeTime: 0, duration: 30)
        let player = try engine.makeAdvancedPlayer(with: CHHapticPattern(events: [event], parameters: []))
        player.loopEnabled = true
        try player.start(atTime: CHHapticTimeImmediate)
        self.player = player
        return player
    }

    private func makeEngine() throws -> CHHapticEngine {
        let engine = try CHHapticEngine()
        engine.isAutoShutdownEnabled = true
        engine.stoppedHandler = { [weak self] _ in self?.queue.async { self?.player = nil } }
        engine.resetHandler = { [weak self] in
            self?.queue.async {
                guard let self else { return }
                self.player = nil
                try? self.engine?.start()
                if self.pending.intensity > 0 { self.flush() }
            }
        }
        try engine.start()
        self.engine = engine
        return engine
    }

    private func stopPlayer() {
        try? player?.stop(atTime: CHHapticTimeImmediate)
        player = nil
    }
}
#endif
