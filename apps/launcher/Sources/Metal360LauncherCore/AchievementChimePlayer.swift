// SPDX-License-Identifier: 0BSD

import AVFoundation
import Foundation

/// Plays the short E6→B6 "achievement unlocked" bell when a toast appears.
///
/// Samples come from the engine's `rex_achievement_chime_render` (found with `dlsym`, so it is optional);
/// without it a small built-in synthesizer makes the same two-note bell. Honors `REX_AUDIO_MUTE` / `REX_APU_MUTE`.
public final class AchievementChimePlayer: @unchecked Sendable {
    public static let shared = AchievementChimePlayer()
    public static let sampleRate: UInt32 = 44_100
    public static let duration = 0.45

    /// `size_t rex_achievement_chime_render(float* out, size_t max_frames, uint32_t sample_rate)`; 0 frames = muted.
    public typealias EngineRender = @convention(c) (UnsafeMutablePointer<Float>?, Int, UInt32) -> Int

    private var player: AVAudioPlayer?
    private let lock = NSLock()

    public init() {}

    // MARK: - Mute

    public static func isMuted(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        ["REX_AUDIO_MUTE", "REX_APU_MUTE"].contains { key in
            guard let v = environment[key]?.lowercased() else { return false }
            return !["", "0", "false", "no", "off"].contains(v)
        }
    }

    // MARK: - Samples

    public static func engineRenderSymbol() -> EngineRender? {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "rex_achievement_chime_render") else { return nil } // RTLD_DEFAULT
        return unsafeBitCast(sym, to: EngineRender.self)
    }

    /// Mono float PCM in -1...1. Empty when muted (engine returned 0 frames, or the mute env is set).
    public static func renderSamples(
        sampleRate: UInt32 = sampleRate,
        engine: EngineRender? = engineRenderSymbol(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [Float] {
        if isMuted(environment: environment) { return [] }
        let maxFrames = Int(Double(sampleRate) * 1.0)
        guard let engine else { return synthesize(sampleRate: sampleRate) }
        var out = [Float](repeating: 0, count: maxFrames)
        let n = min(out.withUnsafeMutableBufferPointer { engine($0.baseAddress, maxFrames, sampleRate) }, maxFrames)
        return Array(out.prefix(n)).map { $0.isFinite ? max(-1, min(1, $0)) : 0 }
    }

    /// Fallback bell: E6 then B6 (0.12 s later), each with an inharmonic partial and an exponential decay.
    public static func synthesize(sampleRate: UInt32) -> [Float] {
        let sr = Double(sampleRate)
        var out = [Double](repeating: 0, count: Int(sr * duration))
        for (freq, start) in [(1318.51, 0.0), (1975.53, 0.12)] {
            for i in Int(start * sr)..<out.count {
                let t = Double(i) / sr - start
                let env = min(1, t / 0.003) * exp(-t / 0.11)
                let tone = sin(2 * .pi * freq * t) + 0.35 * sin(2 * .pi * freq * 2.76 * t) * exp(-t / 0.05)
                    + 0.15 * sin(2 * .pi * freq * 5.4 * t) * exp(-t / 0.02)
                out[i] += tone * env
            }
        }
        let peak = max(out.map(abs).max() ?? 1, 1e-9)
        let fade = Int(sr * 0.02)
        return out.enumerated().map { i, v in
            let tail = min(1, Double(out.count - i) / Double(fade))
            return Float(v / peak * 0.6 * tail)
        }
    }

    /// 44-byte RIFF header + mono PCM16 little-endian samples.
    public static func wavData(samples: [Float], sampleRate: UInt32) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let dataBytes = UInt32(samples.count * 2)
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
        d.append(contentsOf: Array("WAVEfmt ".utf8)); u32(16); u16(1); u16(1); u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        for s in samples { u16(UInt16(bitPattern: Int16((max(-1, min(1, s)) * 32767).rounded()))) }
        return d
    }

    // MARK: - Playback

    /// Plays the chime; returns `false` (and makes no sound) when muted or no audio could be prepared.
    @discardableResult
    public func play(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        let samples = Self.renderSamples(environment: environment)
        guard !samples.isEmpty else { return false }
        #if os(iOS)
        // Never take over a session the game already configured; only replace the exclusive default.
        let session = AVAudioSession.sharedInstance()
        if session.category == .soloAmbient { try? session.setCategory(.ambient, options: [.mixWithOthers]) }
        #endif
        guard let p = try? AVAudioPlayer(data: Self.wavData(samples: samples, sampleRate: Self.sampleRate)) else { return false }
        lock.lock(); player = p; lock.unlock() // keep alive until it finishes
        p.volume = 0.8
        return p.play()
    }
}
