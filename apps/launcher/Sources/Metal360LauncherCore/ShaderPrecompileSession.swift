// SPDX-License-Identifier: 0BSD

import Foundation

/// Inputs for one headless `rex_metal_precompile_m360_shaders` run.
public struct ShaderPrecompileRequest: Equatable, Sendable {
    public var m360Path: String?
    public var fallbackSeedDir: String?
    /// `<support>/cache`, the cache root the game itself uses.
    public var cacheDir: String
    /// `0` lets the engine read the title id from the `.m360` TOC.
    public var titleID: UInt32
    /// Security-scoped root held open while the engine reads a linked (e.g. iCloud Drive) archive.
    public var securityScopedRootURL: URL?

    public init(
        m360Path: String?,
        fallbackSeedDir: String?,
        cacheDir: String,
        titleID: UInt32,
        securityScopedRootURL: URL? = nil
    ) {
        self.m360Path = m360Path
        self.fallbackSeedDir = fallbackSeedDir
        self.cacheDir = cacheDir
        self.titleID = titleID
        self.securityScopedRootURL = securityScopedRootURL
    }

    /// Builds the request for an embedded iOS title from its launch plan; `nil` when there is nothing to warm from.
    /// `bundledSeedDirectory` is the IPA's `shader_seed/` folder (`<TID>.{xsh,metal.xpso}`), used when the
    /// `.m360` carries no `meta/shader_seed/`.
    public init?(plan: IOSGameLaunchPlan, titleID: String?, bundledSeedDirectory: URL?) {
        guard let assets = plan.assetsURL else { return nil }
        self.init(
            m360Path: IOSAssetResolver.isM360File(assets) ? assets.path : nil,
            fallbackSeedDir: bundledSeedDirectory?.path,
            cacheDir: ShaderCacheManager.cacheDirectoryURL(supportURL: plan.supportURL).path,
            titleID: UInt32(titleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", radix: 16) ?? 0,
            securityScopedRootURL: plan.securityScopedRootURL
        )
        guard m360Path != nil || fallbackSeedDir != nil else { return nil }
    }
}

/// Drives the no-boot "Precompile Shaders" sheet: runs the engine on a worker thread, polls progress at 5 Hz,
/// and pauses (engine cancel, progress saved) / resumes on demand or when the app leaves the foreground.
@MainActor
public final class ShaderPrecompileSession: ObservableObject {
    public enum Phase: Equatable, Sendable {
        case idle
        case running
        /// Cancel requested; waiting for the engine to save its binary archive and return `1`.
        case pausing
        case paused
        case completed
        case failed(String)
        /// The loaded engine does not export `rex_metal_precompile_m360_shaders`.
        case unavailable
    }

    /// Worker thread stack (shader translation recurses like the title thread does).
    public nonisolated static let workerStackSize = 16 << 20

    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var progress = ShaderCompileProgress()
    @Published public private(set) var elapsed: TimeInterval = 0

    public let request: ShaderPrecompileRequest
    private let bridge: Metal360RuntimeBridge
    private let pollInterval: TimeInterval
    private var runStartedAt: Date?
    private var elapsedBeforeRun: TimeInterval = 0
    private var pollTask: Task<Void, Never>?
    private var pausedBySystem = false
    private var resumeWhenPaused = false
    /// Last engine return code (`0` done, `1` cancelled, `< 0` error).
    public private(set) var lastResultCode: Int32?

    public init(bridge: Metal360RuntimeBridge, request: ShaderPrecompileRequest, pollInterval: TimeInterval = 0.2) {
        self.bridge = bridge
        self.request = request
        self.pollInterval = pollInterval
    }

    public var isWorking: Bool { phase == .running || phase == .pausing }

    /// Starts (or resumes) the run. Already-stored pipelines are skipped by the engine, so resuming is just a new run.
    public func start() {
        guard !isWorking else { return }
        guard bridge.supportsHeadlessShaderPrecompile else {
            phase = .unavailable
            return
        }
        phase = .running
        runStartedAt = Date()
        let bridge = bridge
        let request = request
        let worker = Thread { [weak self] in
            let scoped = request.securityScopedRootURL?.startAccessingSecurityScopedResource() ?? false
            let code = bridge.precompileM360Shaders(
                m360Path: request.m360Path,
                fallbackSeedDir: request.fallbackSeedDir,
                cacheDir: request.cacheDir,
                titleID: request.titleID
            ) ?? -1
            if scoped { request.securityScopedRootURL?.stopAccessingSecurityScopedResource() }
            Task { @MainActor in self?.finish(code) }
        }
        worker.name = "metal360.shader-precompile"
        worker.stackSize = Self.workerStackSize
        worker.qualityOfService = .userInitiated
        worker.start()
        pollTask?.cancel()
        pollTask = Task { [weak self, pollInterval] in
            while !Task.isCancelled {
                self?.poll()
                try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
            }
        }
    }

    /// Stops the engine early; it saves incremental `.binarchive` progress and returns `1`.
    public func pause() {
        guard phase == .running else { return }
        phase = .pausing
        bridge.cancelShaderPrecompile()
    }

    public func resume() {
        switch phase {
        case .paused, .failed, .idle: start()
        case .pausing: resumeWhenPaused = true
        default: break
        }
    }

    /// App left the foreground (`.inactive` / `.background`): pause right away and remember to resume.
    public func systemPause() {
        guard isWorking else { return }
        pausedBySystem = true
        pause()
    }

    /// App is active again: resume only a run that `systemPause()` stopped.
    public func systemResume() {
        guard pausedBySystem else { return }
        pausedBySystem = false
        resume()
    }

    private func poll() {
        if phase == .pausing {
            // The engine clears its cancel flag when a run starts, so repeat the cancel until it returns.
            bridge.cancelShaderPrecompile()
        }
        if let snapshot = bridge.shaderCompileProgress() {
            progress = snapshot
        }
        elapsed = elapsedBeforeRun + (runStartedAt.map { Date().timeIntervalSince($0) } ?? 0)
    }

    private func finish(_ code: Int32) {
        pollTask?.cancel()
        pollTask = nil
        poll()
        elapsedBeforeRun = elapsed
        runStartedAt = nil
        lastResultCode = code
        switch code {
        case 0: phase = .completed
        case 1: phase = .paused
        default: phase = .failed(Metal360RuntimeBridge.shaderPrecompileErrorDescription(code))
        }
        if code == 1, resumeWhenPaused {
            resumeWhenPaused = false
            start()
        }
    }

    /// Completed fraction from the engine counters (`seed_queued` = total, `seed_pending` = remaining).
    public var fractionComplete: Double? {
        guard progress.seedQueued > 0 else { return phase == .completed ? 1 : nil }
        return min(max(Double(progress.seedCompleted) / Double(progress.seedQueued), 0), 1)
    }

    /// e.g. `"Warming 1,420 / 5,888 shaders… • 24%"` or `"Paused (progress saved) — tap Resume"`.
    public var statusText: String {
        switch phase {
        case .idle:
            return "Ready to warm the shader cache"
        case .running:
            guard progress.seedQueued > 0, let fraction = fractionComplete else { return "Loading shader seed…" }
            return "Warming \(progress.seedCompleted.formatted()) / \(progress.seedQueued.formatted()) shaders… • \(Int(fraction * 100))%"
        case .pausing:
            return "Pausing (saving progress)…"
        case .paused:
            return "Paused (progress saved) — tap Resume"
        case .completed:
            return progress.seedQueued > 0
                ? "All \(progress.seedQueued.formatted()) shaders warmed"
                : "Shader cache is up to date"
        case .failed(let message):
            return message
        case .unavailable:
            return "This engine build can't precompile without booting the game."
        }
    }

    /// `m:ss` elapsed time.
    public var elapsedText: String {
        let seconds = Int(elapsed.rounded(.down))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
