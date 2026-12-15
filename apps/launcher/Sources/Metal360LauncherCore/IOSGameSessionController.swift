// SPDX-License-Identifier: 0BSD

import Combine
import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(UIKit)
import UIKit
#endif

/// `extern "C" int rex_ios_run_title(int argc, char** argv)` from `REX_TITLE_DYLIB`.
public typealias RexIOSRunTitleFunction = @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32

/// Loaded game module entry + optional `rex::RegisterGame(rex::GameApi&)` pointer for `RTLD_LOCAL` bridge.
public struct LoadedGameModule: @unchecked Sendable {
    public let entry: RexIOSRunTitleFunction
    public let registerGame: UnsafeMutableRawPointer?

    public init(entry: RexIOSRunTitleFunction, registerGame: UnsafeMutableRawPointer? = nil) {
        self.entry = entry
        self.registerGame = registerGame
    }
}

/// Loads an embedded `libgame_<id>.dylib` and resolves its entry. Abstracted for tests.
public protocol GameModuleLoading: Sendable {
    func loadEntry(dylibURL: URL, symbol: String) throws -> RexIOSRunTitleFunction
    func loadModule(dylibURL: URL, symbol: String) throws -> LoadedGameModule
}

public extension GameModuleLoading {
    func loadModule(dylibURL: URL, symbol: String) throws -> LoadedGameModule {
        LoadedGameModule(entry: try loadEntry(dylibURL: dylibURL, symbol: symbol), registerGame: nil)
    }
}

/// `dlopen(RTLD_NOW | RTLD_LOCAL)` + `dlsym` loader. Keeping each `libgame_*.dylib` local
/// isolates per-game `rex::RegisterGame` / `rex_ios_run_title` symbols for in-app game switching,
/// while `Metal360RuntimeBridge.bind` loads `librexbase.dylib` with `RTLD_GLOBAL`.
public struct DlopenGameModuleLoader: GameModuleLoading {
    public init() {}

    public func loadModule(dylibURL: URL, symbol: String) throws -> LoadedGameModule {
        guard let handle = dlopen(dylibURL.path, RTLD_NOW | RTLD_LOCAL) else {
            let reason = dlerror().map { String(cString: $0) } ?? "unknown dlopen error"
            throw IOSGameSessionError.dylibLoadFailed(path: dylibURL.path, reason: reason)
        }
        guard let sym = dlsym(handle, symbol) else {
            throw IOSGameSessionError.entrySymbolMissing(symbol: symbol, path: dylibURL.path)
        }
        let registerSym = dlsym(handle, Metal360RuntimeSymbol.gameRegisterSymbol)
        return LoadedGameModule(
            entry: unsafeBitCast(sym, to: RexIOSRunTitleFunction.self),
            registerGame: registerSym
        )
    }

    public func loadEntry(dylibURL: URL, symbol: String) throws -> RexIOSRunTitleFunction {
        try loadModule(dylibURL: dylibURL, symbol: symbol).entry
    }
}

/// App foreground transitions that matter to a running title.
public enum IOSAppLifecycleEvent: Equatable, Sendable {
    case willResignActive
    case didEnterBackground
    case didBecomeActive
}

/// Removes its `NotificationCenter` observers when the owning session goes away.
private final class LifecycleObservers {
    private var tokens: [NSObjectProtocol] = []
    func add(_ token: NSObjectProtocol) { tokens.append(token) }
    deinit { tokens.forEach(NotificationCenter.default.removeObserver) }
}

/// Owns the lifecycle of one embedded title running inside the iOS host process.
///
/// The recompiled runtime keeps process-wide state, so only one title may run per process;
/// returning to the launcher after a title exits requires relaunching the app.
@MainActor
public final class IOSGameSessionController: ObservableObject {
    public enum State: Equatable, Sendable {
        case idle
        case needsAssets(String)
        case running(gameID: String)
        case finished(gameID: String, exitCode: Int32)
        case failed(String)
    }

    /// Stack size for the dedicated title thread (recompiled titles expect deep stacks).
    public nonisolated static let titleThreadStackSize = 16 << 20
    /// Non-zero exits faster than this window are treated as startup failures (`App::Init`/`LaunchTitle`)
    /// and clear the per-process session lock so the user can fix assets and retry immediately.
    public nonisolated static let defaultStartupFailureWindow: TimeInterval = 2.0
    /// Smooth auto-hide delay after the last shader/pipeline compilation log message.
    public nonisolated static let defaultShaderIndicatorHideDelay: TimeInterval = 1.2
    /// Polling cadence for live `rex_shader_progress_get` C-ABI (~4.5 Hz).
    public nonisolated static let defaultShaderPollInterval: TimeInterval = 0.22
    /// Watchdog timeout before falling back to `_exit(0)` if a title ignores `rex_ios_request_shutdown()`.
    public nonisolated static let defaultShutdownWatchdogTimeout: TimeInterval = 5.0

    /// Fast-changing HUD values (shader progress polls, 1 Hz FPS). They live in their own object so only the
    /// small HUD view observing it redraws on each tick, not the whole game host and its touch overlay.
    @MainActor
    public final class HUDState: ObservableObject {
        /// `true` while the Metal engine is actively compiling or warming shaders/pipelines (auto-hides smoothly after 1.2s).
        @Published public fileprivate(set) var isCompilingShaders: Bool = false
        /// Human-readable status text for the top-left HUD pill (e.g. `"Warming Shaders (120/412)"` or `"Compiling Shaders (3)…"`).
        @Published public fileprivate(set) var shaderStatusText: String = "Compiling Shaders…"
        /// Latest live progress snapshot from `rex_shader_progress_get`, if available.
        @Published public fileprivate(set) var shaderProgress: ShaderCompileProgress?
        /// Normalized `[0, 1]` progress bar fraction while shader seed warming is active (`seedQueued > 0 && seedPending > 0`).
        @Published public fileprivate(set) var shaderWarmingProgress: Double?
        /// Count of shader/pipeline compilation events observed in the active session.
        @Published public fileprivate(set) var compiledShaderEventCount: Int = 0
        /// Latest universal-VM headroom multiplier (nil until the first 5 s Mach sample).
        @Published public fileprivate(set) var vmHeadroom: Double?
        /// Latest `rex_runtime_get_fps` reading (nil when the engine does not export it); polled at 1 Hz by `startFpsPoll`.
        @Published public fileprivate(set) var fpsTelemetry: LiveFpsTelemetry?
        /// Short status line (e.g. "State Saved"); clears itself after 2 seconds.
        @Published public private(set) var toast: String?
        private var toastTask: Task<Void, Never>?

        public func showToast(_ text: String) {
            toast = text
            toastTask?.cancel()
            toastTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if !Task.isCancelled { self?.toast = nil }
            }
        }
    }

    @Published public private(set) var state: State = .idle {
        didSet { bridge.isTitleRunning = isRunning }
    }
    @Published public private(set) var activePlan: IOSGameLaunchPlan?
    /// `true` while waiting for `rex_ios_request_shutdown()` to unwind the running title cleanly.
    @Published public private(set) var isShuttingDown: Bool = false
    public let hud = HUDState()

    public private(set) var isCompilingShaders: Bool {
        get { hud.isCompilingShaders }
        set { hud.isCompilingShaders = newValue }
    }
    public private(set) var shaderStatusText: String {
        get { hud.shaderStatusText }
        set { hud.shaderStatusText = newValue }
    }
    public private(set) var shaderProgress: ShaderCompileProgress? {
        get { hud.shaderProgress }
        set { hud.shaderProgress = newValue }
    }
    public private(set) var shaderWarmingProgress: Double? {
        get { hud.shaderWarmingProgress }
        set { hud.shaderWarmingProgress = newValue }
    }
    public private(set) var compiledShaderEventCount: Int {
        get { hud.compiledShaderEventCount }
        set { hud.compiledShaderEventCount = newValue }
    }
    public private(set) var vmHeadroom: Double? {
        get { hud.vmHeadroom }
        set { hud.vmHeadroom = newValue }
    }
    private var headroomMonitor: DeviceHeadroomMonitor?

    /// Invoked on `@MainActor` when a user-requested in-app quit finishes cleanly (`code == 0`).
    public var onCleanInAppQuit: (() -> Void)?
    /// Reads the Quick Resume setting at the moment the app backgrounds (the launcher wires it to `LauncherSettings`).
    public var isQuickResumeEnabled: () -> Bool = { true }
    /// Longest the engine pause waits for a Quick Resume capture; iOS allows about 30 s of background time in total,
    /// so a slow capture must not eat all of it. After this the pause is sent and the background task ends.
    public nonisolated static let quickResumeCaptureTimeout: TimeInterval = 5
    /// Pause after a failed or timed-out capture before the next automatic (background) capture is tried.
    public nonisolated static let quickResumeRetryCooldown: TimeInterval = 120
    var quickResumeBackoff = QuickResumeBackoff(baseCooldown: IOSGameSessionController.quickResumeRetryCooldown)
    private var isQuickResumeCapturing = false
    /// The current capture already counted as a failure because it outran `quickResumeCaptureTimeout`.
    private var quickResumeTimedOut = false
    /// The app left the foreground during a Quick Resume capture; the engine pause is sent when it ends or times out.
    private var isPauseAwaitingCapture = false
    private var quickResumeTimeoutTask: Task<Void, Never>?
    #if canImport(UIKit) && !os(watchOS)
    private var quickResumeBackgroundTask = UIBackgroundTaskIdentifier.invalid
    #endif

    public let bridge: Metal360RuntimeBridge
    public let diagnostics: DiagnosticLogStore?
    private let loader: any GameModuleLoading
    private let startupFailureWindow: TimeInterval
    private let shaderIndicatorHideDelay: TimeInterval
    private let shaderPollInterval: TimeInterval
    private let shutdownWatchdogTimeout: TimeInterval
    private let watchdogTerminationHandler: @Sendable () -> Void
    private var titleStarted = false
    /// `true` while the engine has been told the app is in the background and must be told it is back.
    public private(set) var isBackgroundPauseActive = false
    private let lifecycleObservers = LifecycleObservers()
    private var isShaderSeedWarming = false
    private var shaderHideTask: Task<Void, Never>?
    private var shaderPollTask: Task<Void, Never>?
    private var fpsPollTask: Task<Void, Never>?
    private var shutdownWatchdogTask: Task<Void, Never>?

    public nonisolated static func defaultTerminateProcess() {
        #if canImport(Darwin)
        fflush(stdout)
        fflush(stderr)
        Darwin._exit(0)
        #else
        exit(0)
        #endif
    }

    public init(
        bridge: Metal360RuntimeBridge = .shared,
        loader: any GameModuleLoading = DlopenGameModuleLoader(),
        diagnostics: DiagnosticLogStore? = DiagnosticLogStore.shared,
        startupFailureWindow: TimeInterval = IOSGameSessionController.defaultStartupFailureWindow,
        shaderIndicatorHideDelay: TimeInterval = IOSGameSessionController.defaultShaderIndicatorHideDelay,
        shaderPollInterval: TimeInterval = IOSGameSessionController.defaultShaderPollInterval,
        shutdownWatchdogTimeout: TimeInterval = IOSGameSessionController.defaultShutdownWatchdogTimeout,
        watchdogTerminationHandler: @escaping @Sendable () -> Void = { IOSGameSessionController.defaultTerminateProcess() }
    ) {
        self.bridge = bridge
        self.loader = loader
        self.diagnostics = diagnostics
        self.startupFailureWindow = startupFailureWindow
        self.shaderIndicatorHideDelay = max(0.05, shaderIndicatorHideDelay)
        self.shaderPollInterval = max(0.02, shaderPollInterval)
        self.shutdownWatchdogTimeout = max(0.05, shutdownWatchdogTimeout)
        self.watchdogTerminationHandler = watchdogTerminationHandler
        observeAppLifecycle()
    }

    private func observeAppLifecycle() {
        #if canImport(UIKit) && !os(watchOS)
        let center = NotificationCenter.default
        let events: [(Notification.Name, IOSAppLifecycleEvent)] = [
            (UIApplication.willResignActiveNotification, .willResignActive),
            (UIApplication.didEnterBackgroundNotification, .didEnterBackground),
            (UIApplication.didBecomeActiveNotification, .didBecomeActive),
        ]
        for (name, event) in events {
            lifecycleObservers.add(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleLifecycle(event) }
            })
        }
        #endif
    }

    /// Pauses the engine's Metal work while a title runs and the app is not active; resumes it when the app is
    /// active again. A no-op on engines without `rex_ios_set_backgrounded`.
    ///
    /// Quick Resume is captured first: the engine refuses a capture once it is backgrounded (it must flush the
    /// open Metal command buffer), so the pause is sent right after the capture returns, or after
    /// `quickResumeCaptureTimeout` at the latest. With Quick Resume off or unavailable the pause is immediate.
    public func handleLifecycle(_ event: IOSAppLifecycleEvent) {
        switch event {
        case .willResignActive, .didEnterBackground:
            if isPauseAwaitingCapture { return }
            // A capture still inside its time cap (an earlier one may have hung past it) holds the pause back.
            if captureQuickResume() || (isQuickResumeCapturing && quickResumeTimeoutTask != nil) {
                isPauseAwaitingCapture = true
                return
            }
            pauseEngine()
        case .didBecomeActive:
            isPauseAwaitingCapture = false
            clearBackgroundPause()
        }
    }

    private func pauseEngine() {
        guard isRunning, !isShuttingDown, !isBackgroundPauseActive, bridge.hasBackgroundedHook else { return }
        isBackgroundPauseActive = bridge.setBackgrounded(true)
        if isBackgroundPauseActive { diagnostics?.log("app inactive: engine background pause on", category: "session") }
    }

    /// Sends the pause that waited for a Quick Resume capture (unless the app came back first).
    private func pauseAfterCapture() {
        guard isPauseAwaitingCapture else { return }
        isPauseAwaitingCapture = false
        pauseEngine()
    }

    /// Saves the running title to its Quick Resume slot off the main thread, inside a background task that ends on
    /// completion or after `quickResumeCaptureTimeout`, whichever is first, so iOS never kills the app for it.
    /// Returns `true` when a capture started.
    private func captureQuickResume() -> Bool {
        guard isQuickResumeEnabled(), isRunning, !isShuttingDown, !isQuickResumeCapturing, let plan = activePlan else { return false }
        let diag = diagnostics
        guard bridge.isSavepointCaptureAvailable else {
            diag?.log("quick resume skipped: engine reports save points unavailable", category: "saves")
            return false
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard quickResumeBackoff.allows(now: now) else {
            diag?.log("quick resume skipped: backing off after an earlier failed capture", category: "saves")
            return false
        }
        isQuickResumeCapturing = true
        quickResumeTimedOut = false
        beginQuickResumeBackgroundTask()
        let store = QuickResumeStore(supportRoot: plan.supportURL.deletingLastPathComponent())
        let bridge = self.bridge
        let (titleKey, gameID, name) = (plan.titleKey, plan.gameID, plan.displayName)
        let started = ProcessInfo.processInfo.systemUptime
        Thread.detachNewThread { [weak self] in
            let result = store.capture(titleKey: titleKey, gameID: gameID, displayName: name) { bridge.captureSavepoint(to: $0) }
            let succeeded = (try? result.get()) != nil
            let seconds = String(format: "%.2f", ProcessInfo.processInfo.systemUptime - started)
            switch result {
            case .success: diag?.log("quick resume saved for \(gameID) in \(seconds)s", category: "saves")
            case .failure(let error): diag?.log("quick resume FAILED for \(gameID) after \(seconds)s: \(error.localizedDescription)", category: "saves")
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.isQuickResumeCapturing = false
                    if succeeded {
                        self?.quickResumeBackoff.recordSuccess()
                    } else if self?.quickResumeTimedOut == false {
                        self?.quickResumeBackoff.recordFailure(now: ProcessInfo.processInfo.systemUptime)
                    }
                    self?.pauseAfterCapture()
                    self?.endQuickResumeBackgroundTask()
                }
            }
        }
        quickResumeTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.quickResumeCaptureTimeout * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            if self.isQuickResumeCapturing {
                self.quickResumeTimedOut = true
                self.quickResumeBackoff.recordFailure(now: ProcessInfo.processInfo.systemUptime)
                self.diagnostics?.log("quick resume capture still running after \(Int(Self.quickResumeCaptureTimeout))s; pausing engine anyway", category: "saves")
            }
            self.pauseAfterCapture()
            self.endQuickResumeBackgroundTask()
        }
        return true
    }

    private func beginQuickResumeBackgroundTask() {
        #if canImport(UIKit) && !os(watchOS)
        endQuickResumeBackgroundTask()
        quickResumeBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Quick Resume") { [weak self] in
            MainActor.assumeIsolated { self?.endQuickResumeBackgroundTask() }
        }
        #endif
    }

    private func endQuickResumeBackgroundTask() {
        quickResumeTimeoutTask?.cancel()
        quickResumeTimeoutTask = nil
        #if canImport(UIKit) && !os(watchOS)
        guard quickResumeBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(quickResumeBackgroundTask)
        quickResumeBackgroundTask = .invalid
        #endif
    }

    /// Always leaves the engine un-paused, so a quit or a finished title never waits on a paused renderer.
    private func clearBackgroundPause() {
        guard isBackgroundPauseActive else { return }
        isBackgroundPauseActive = false
        bridge.setBackgrounded(false)
        diagnostics?.log("app active: engine background pause off", category: "session")
    }

    /// Parsed `[shader-seed]` progress events from `MetalPipelineCache::LoadShaderSeed()`.
    public enum ShaderSeedEvent: Equatable, Sendable {
        case queued(Int)
        case finished(Int)
    }

    /// Parses `[shader-seed] queued N pipelines` and `[shader-seed] all N seeded pipelines created`.
    public nonisolated static func parseShaderSeedEvent(_ line: String) -> ShaderSeedEvent? {
        let lower = line.lowercased()
        guard lower.contains("[shader-seed]") else { return nil }
        if let range = lower.range(of: "queued "),
           lower.contains("pipeline") {
            let tail = lower[range.upperBound...]
            let digits = tail.prefix { $0.isNumber }
            if let count = Int(digits), count > 0 {
                return .queued(count)
            }
        }
        if lower.contains("seeded pipelines created") || lower.contains("all ") && lower.contains("created") {
            let words = lower.split(separator: " ")
            if let numWord = words.first(where: { $0.allSatisfy(\.isNumber) }), let count = Int(numWord) {
                return .finished(count)
            }
            return .finished(0)
        }
        return nil
    }

    /// Matches engine stdout/stderr lines emitted by `metal_pipeline_cache.cc` and Metal shader compilation.
    public nonisolated static func isShaderCompilationLine(_ line: String) -> Bool {
        if parseShaderSeedEvent(line) != nil {
            return true
        }
        let lower = line.lowercased()
        // Explicit completion summaries should not re-trigger compilation indicator on their own.
        if lower.contains("warm-up complete") || lower.contains("window close:") {
            return false
        }
        let exactPhrases = [
            "metalpipelinecache",
            "metal shader storage",
            "metal shader converter",
            "shader-prebuild",
            "mtlrenderpipelinestate",
            "mtlcomputepipelinestate",
            "specialized pipeline",
            "warm pipelines",
            "pipeline creation",
            "tile pipeline",
            "ns2-archive",
            "dxil to metal",
            "cached shader translations",
            "metal binary archive",
            "prewarm: building",
        ]
        if exactPhrases.contains(where: { lower.contains($0) }) {
            return true
        }
        if lower.contains("compiling") && (lower.contains("shader") || lower.contains("pipeline") || lower.contains("metal") || lower.contains("msl")) {
            return true
        }
        return false
    }

    /// Processes a live engine stdout/stderr line to drive the subtle "Compiling Shaders…" / "Warming N shaders…" HUD pill.
    public func handleEngineOutputLine(_ line: String) {
        if let seedEvent = Self.parseShaderSeedEvent(line) {
            switch seedEvent {
            case .queued(let count):
                isShaderSeedWarming = true
                shaderHideTask?.cancel()
                shaderHideTask = nil
                compiledShaderEventCount += 1
                shaderStatusText = "Warming \(count) shaders…"
                isCompilingShaders = true
                return
            case .finished:
                isShaderSeedWarming = false
                shaderHideTask?.cancel()
                shaderHideTask = nil
                isCompilingShaders = false
                shaderStatusText = "Compiling Shaders…"
                return
            }
        }
        guard Self.isShaderCompilationLine(line) else { return }
        compiledShaderEventCount += 1
        if !isShaderSeedWarming {
            shaderStatusText = "Compiling Shaders…"
        }
        if !isCompilingShaders {
            isCompilingShaders = true
        }
        if !isShaderSeedWarming {
            scheduleShaderIndicatorAutoHide()
        }
    }

    /// Applies a live `rex_shader_progress_get` snapshot to the HUD pill state.
    public func applyShaderProgress(_ progress: ShaderCompileProgress) {
        shaderProgress = progress
        if progress.seedQueued > 0 && progress.seedPending > 0 {
            let completed = progress.seedCompleted
            isShaderSeedWarming = true
            shaderHideTask?.cancel()
            shaderHideTask = nil
            shaderStatusText = "Warming Shaders (\(completed)/\(progress.seedQueued))"
            shaderWarmingProgress = progress.seedFraction
            if !isCompilingShaders {
                isCompilingShaders = true
            }
        } else if progress.pipelinesPending > 0 {
            isShaderSeedWarming = false
            shaderWarmingProgress = nil
            shaderStatusText = "Compiling Shaders (\(progress.pipelinesPending))…"
            if !isCompilingShaders {
                isCompilingShaders = true
            }
            scheduleShaderIndicatorAutoHide()
        } else if progress.isActive {
            isShaderSeedWarming = false
            shaderWarmingProgress = nil
            shaderStatusText = "Compiling Shaders…"
            if !isCompilingShaders {
                isCompilingShaders = true
            }
            scheduleShaderIndicatorAutoHide()
        } else {
            shaderWarmingProgress = nil
            if isShaderSeedWarming {
                isShaderSeedWarming = false
                shaderHideTask?.cancel()
                shaderHideTask = nil
                isCompilingShaders = false
                shaderStatusText = "Compiling Shaders…"
            } else if isCompilingShaders && shaderHideTask == nil {
                scheduleShaderIndicatorAutoHide()
            }
        }
    }

    private func scheduleShaderIndicatorAutoHide() {
        shaderHideTask?.cancel()
        let delay = shaderIndicatorHideDelay
        shaderHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            let progressActive = self.bridge.shaderCompileProgress()?.isWorkPending ?? false
            if self.isShaderSeedWarming || progressActive || self.bridge.isEngineShaderCompileActive {
                self.scheduleShaderIndicatorAutoHide()
            } else {
                self.isCompilingShaders = false
                self.shaderWarmingProgress = nil
            }
        }
    }

    private func startShaderCompileMonitor() {
        shaderPollTask?.cancel()
        guard bridge.hasShaderProgressHook || bridge.hasShaderCompileActiveHook else { return }
        let pollNs = UInt64(shaderPollInterval * 1_000_000_000)
        shaderPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: pollNs)
                guard !Task.isCancelled, let self, self.isRunning else { break }
                if let progress = self.bridge.shaderCompileProgress() {
                    self.applyShaderProgress(progress)
                } else if self.bridge.isEngineShaderCompileActive {
                    if !self.isCompilingShaders {
                        self.isCompilingShaders = true
                    }
                    self.scheduleShaderIndicatorAutoHide()
                }
            }
        }
    }

    /// Reads the engine's 32-byte FPS struct once a second on the main actor, entirely independent of the Mach headroom
    /// sampler. The HUD is only touched when the reading changed, so an idle pill never redraws.
    private func startFpsPoll() {
        fpsPollTask?.cancel()
        fpsPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self, self.isRunning else { break }
                let fps = self.bridge.liveFpsTelemetry()
                if fps != self.hud.fpsTelemetry { self.hud.fpsTelemetry = fps }
            }
        }
    }

    private func stopFpsPoll() {
        fpsPollTask?.cancel()
        fpsPollTask = nil
        hud.fpsTelemetry = nil
    }

    private func stopShaderCompileMonitor() {
        shaderHideTask?.cancel()
        shaderHideTask = nil
        shaderPollTask?.cancel()
        shaderPollTask = nil
        isShaderSeedWarming = false
        isCompilingShaders = false
        shaderProgress = nil
        shaderWarmingProgress = nil
        shaderStatusText = "Compiling Shaders…"
    }

    private func cancelShutdownWatchdog() {
        shutdownWatchdogTask?.cancel()
        shutdownWatchdogTask = nil
    }

    public var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    /// `true` when the engine exports `rex_ios_request_shutdown` for true in-app game switching.
    public var supportsInAppShutdown: Bool {
        bridge.supportsInAppShutdown
    }

    /// Whether a title has already run past startup in this process and requires app relaunch.
    public var isSessionLocked: Bool {
        titleStarted
    }

    /// Requests a clean in-app shutdown via `rex_ios_request_shutdown()` with a 5-second watchdog
    /// fallback to `_exit(0)` if the title thread fails to unwind.
    /// Returns `true` when in-app shutdown was initiated, or `false` when the symbol is absent
    /// (caller should fall back to terminating the process).
    @discardableResult
    public func requestQuit() -> Bool {
        bridge.clearTouchState()
        guard isRunning else { return false }
        guard bridge.supportsInAppShutdown else { return false }

        if isShuttingDown {
            return true
        }
        isShuttingDown = true
        diagnostics?.log(
            "in-app shutdown requested via rex_ios_request_shutdown (watchdog=\(String(format: "%.1f", shutdownWatchdogTimeout))s)",
            category: "session"
        )
        clearBackgroundPause()
        _ = bridge.requestShutdown()

        cancelShutdownWatchdog()
        let timeout = shutdownWatchdogTimeout
        let terminate = watchdogTerminationHandler
        let diag = diagnostics
        shutdownWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled, let self, self.isRunning else { return }
            diag?.log(
                "in-app shutdown watchdog expired after \(String(format: "%.1f", timeout))s; falling back to _exit(0)",
                category: "session"
            )
            terminate()
        }
        return true
    }

    /// Enters the host for `plan`. When assets are missing the host shows a banner instead.
    /// Set `forcePrecompileShaders = true` to precompile 100% of seeded shaders for this launch only
    /// without mutating global `LauncherSettings`.
    public func start(
        _ plan: IOSGameLaunchPlan,
        connectVirtualTouchPad: Bool = true,
        forcePrecompileShaders: Bool = false
    ) throws {
        if isRunning { throw IOSGameSessionError.sessionAlreadyActive }
        activePlan = plan
        let diag = diagnostics
        diag?.log("launch requested: \(plan.gameID) (\(plan.displayName)) assets=\(plan.assetSource.rawValue) save=\(plan.saveState?.name ?? "-") forcePrecompile=\(forcePrecompileShaders)", category: "session")
        diag?.log("engine: \(plan.executionKind == .universalVM ? "Zero-JIT VM" : "native AOT")", category: "session")
        if let note = plan.executionNote { diag?.log(note, category: "session") }
        guard plan.isReady else {
            diag?.log("assets missing for \(plan.gameID); showing import banner", category: "session")
            state = .needsAssets(plan.missingAssetsMessage ?? "Import retail assets to play.")
            return
        }
        if titleStarted { throw IOSGameSessionError.titleAlreadyRanThisProcess }

        let securityScopedRoot = plan.securityScopedRootURL
        var scopedAccessActive = false
        if let securityScopedRoot {
            scopedAccessActive = securityScopedRoot.startAccessingSecurityScopedResource()
            diag?.log(
                "security-scoped access start=\(scopedAccessActive) root=\(securityScopedRoot.path)",
                category: "assets"
            )
        }
        if let assetsURL = plan.assetsURL {
            if IOSAssetResolver.isM360File(assetsURL) {
                let meta = try? M360HeaderReader.readMetadata(at: assetsURL)
                let sizeBytes = (try? FileManager.default.attributesOfItem(atPath: assetsURL.path)[.size] as? NSNumber)?.int64Value ?? -1
                diag?.log(
                    "assets resolved: source=\(plan.assetSource.rawValue) path=\(assetsURL.path) m360=true size=\(sizeBytes) badge='\(meta?.badgeSummary ?? "unreadable")' mounts=[\((meta?.mounts ?? []).joined(separator: ","))]",
                    category: "assets"
                )
            } else {
                let xexPresent = FileManager.default.fileExists(atPath: assetsURL.appendingPathComponent("default.xex").path)
                diag?.log(
                    "assets resolved: source=\(plan.assetSource.rawValue) path=\(assetsURL.path) default.xex=\(xexPresent)",
                    category: "assets"
                )
            }
        }

        let loadedModule: LoadedGameModule
        do {
            if plan.executionKind == .universalVM {
                guard bridge.bindUniversalVM(candidateLibraries: [plan.dylibURL]), let vmEntry = bridge.universalVMEntry else {
                    throw IOSGameSessionError.universalVMUnavailable
                }
                loadedModule = LoadedGameModule(entry: vmEntry, registerGame: nil)
            } else {
                loadedModule = try loader.loadModule(dylibURL: plan.dylibURL, symbol: plan.entrySymbol)
            }
            diag?.log(
                "dlopen OK: \(plan.dylibURL.lastPathComponent); dlsym \(plan.entrySymbol) OK; registerGame=\(loadedModule.registerGame != nil)",
                category: "dyld"
            )
        } catch {
            if scopedAccessActive, let securityScopedRoot {
                securityScopedRoot.stopAccessingSecurityScopedResource()
            }
            diag?.log("FAILED to load title: \(error.localizedDescription)", category: "dyld")
            state = .failed(error.localizedDescription)
            throw error
        }
        // Ensure librexbase.dylib is opened globally (RTLD_GLOBAL) so C-ABI hooks are visible via
        // RTLD_DEFAULT even though each libgame_*.dylib is loaded with RTLD_LOCAL.
        var engineCandidates = Metal360RuntimeBridge.libraryURLs(
            named: Metal360RuntimeBridge.engineBaseLibraryName,
            in: plan.dylibURL.deletingLastPathComponent()
        )
        for url in Metal360RuntimeBridge.defaultCandidateLibraries() where !engineCandidates.contains(url) {
            engineCandidates.append(url)
        }
        let touchBound = bridge.bind(candidateLibraries: engineCandidates)
        diag?.log(
            "touch ABI: \(touchBound ? "bound" : "unavailable"); host CAMetalLayer ABI: \(bridge.isHostMetalLayerAvailable ? "bound" : "unavailable"); in-app shutdown: \(bridge.supportsInAppShutdown ? "bound" : "unavailable"); shader progress: \(bridge.hasShaderProgressHook ? "bound" : "unavailable")",
            category: "dyld"
        )
        let touchConnectedApplied = bridge.setTouchConnected(connectVirtualTouchPad)
        diag?.log(
            "virtual pad connected=\(connectVirtualTouchPad && touchConnectedApplied) (requested=\(connectVirtualTouchPad), bound=\(touchBound), phase=pre-launch)",
            category: "touch"
        )

        var launchEnv = plan.environment
        var resolvedArguments = plan.arguments
        if forcePrecompileShaders {
            launchEnv["REX_CVAR_METAL_SHADER_SEED_PRECOMPILE_BLOCKING"] = "true"
            if !resolvedArguments.contains(where: { $0.hasPrefix("--gpu.metal.shader_seed_precompile_blocking") }) {
                resolvedArguments.append("--gpu.metal.shader_seed_precompile_blocking=true")
            }
        }
        let arguments = resolvedArguments
        // The title runs in this process, so drop multiplayer and gamertag keys left over from an earlier launch.
        for key in MultiplayerSessionState.environmentKeys + LauncherSettings.gamertagEnvKeys where launchEnv[key] == nil {
            unsetenv(key)
        }
        for (key, value) in launchEnv {
            setenv(key, value, 1)
        }
        // Default XBLA titles to full unlocked license mask (0xFFFFFFFF) unless explicitly overridden.
        setenv("REX_KERNEL_LICENSE_MASK", "4294967295", 0)
        diag?.log("argv: \(arguments.joined(separator: " "))", category: "session")
        diag?.log("env: \(launchEnv.keys.sorted().map { "\($0)=\(launchEnv[$0] ?? "")" }.joined(separator: " "))", category: "session")
        try? FileManager.default.createDirectory(at: plan.supportURL, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(
            at: plan.supportURL.appendingPathComponent("cache", isDirectory: true),
            withIntermediateDirectories: true
        )
        try? FileManager.default.createDirectory(at: plan.savepointsURL, withIntermediateDirectories: true)

        titleStarted = true
        quickResumeBackoff.reset()
        isShuttingDown = false
        cancelShutdownWatchdog()
        compiledShaderEventCount = 0
        isCompilingShaders = false
        shaderProgress = nil
        shaderWarmingProgress = nil
        state = .running(gameID: plan.gameID)
        let gameID = plan.gameID
        let titleKey = plan.titleKey
        CrashBreadcrumbStore.recordLaunchContext(
            titleID: titleKey, titleName: plan.displayName, executionMode: plan.executionKind.rawValue)
        LibraryMetadataStore.shared.beginSession(titleKey: titleKey)
        let bridge = self.bridge
        let loader = self.loader
        let entrySymbol = plan.entrySymbol
        // Tap live stdout/stderr lines to drive the subtle "Compiling Shaders…" HUD indicator.
        diag?.onOutputLine = { [weak self] line in
            guard Self.isShaderCompilationLine(line) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.handleEngineOutputLine(line)
                }
            }
        }
        // Capture every rexglue / Metal / SDL3 stdout+stderr line while the title runs.
        diag?.beginOutputCapture()
        startShaderCompileMonitor()
        startFpsPoll()
        let headroom = DeviceHeadroomMonitor(titleID: gameID, diagnostics: diag) { [weak self] sample in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.vmHeadroom != sample.vmHeadroomMultiplier else { return }
                    self.vmHeadroom = sample.vmHeadroomMultiplier
                }
            }
        }
        headroomMonitor = headroom
        headroom.start()
        diag?.log("entering \(plan.entrySymbol) (\(plan.runOnMainThread ? "main thread" : "title thread"))", category: "session")

        let holdScopedRoot = scopedAccessActive ? securityScopedRoot : nil
        let startUptime = ProcessInfo.processInfo.systemUptime
        let failureWindow = startupFailureWindow
        let body: @Sendable () -> Void = { [weak self] in
            defer {
                if let holdScopedRoot {
                    holdScopedRoot.stopAccessingSecurityScopedResource()
                    diag?.log("security-scoped access stopped root=\(holdScopedRoot.path)", category: "assets")
                }
            }
            var currentModule = loadedModule
            var code: Int32 = 0
            defer {
                _ = bridge.setGameRegistrar(nil)
            }
            while true {
                _ = bridge.setGameRegistrar(currentModule.registerGame)
                code = Self.invoke(currentModule.entry, arguments: arguments)
                _ = bridge.setGameRegistrar(nil)
                if code == 0,
                   let nextTarget = bridge.takePendingRelaunchTarget(),
                   let nextDylibURL = plan.relaunchDylibURL(for: nextTarget) {
                    diag?.log(
                        "XamLoaderLaunchTitle relaunch requested: target=\(nextTarget) -> dylib=\(nextDylibURL.lastPathComponent)",
                        category: "session"
                    )
                    do {
                        currentModule = try loader.loadModule(dylibURL: nextDylibURL, symbol: entrySymbol)
                        _ = bridge.bindResolvedSymbols()
                        _ = bridge.setTouchConnected(connectVirtualTouchPad)
                        diag?.log(
                            "relaunch dlopen OK: \(nextDylibURL.lastPathComponent); entering \(entrySymbol); registerGame=\(currentModule.registerGame != nil)",
                            category: "dyld"
                        )
                        continue
                    } catch {
                        diag?.log("relaunch FAILED for \(nextDylibURL.lastPathComponent): \(error.localizedDescription)", category: "dyld")
                        code = 1
                        break
                    }
                }
                break
            }
            let duration = ProcessInfo.processInfo.systemUptime - startUptime
            let clearedForRetry = (code != 0 && duration < failureWindow)
            let cleanInAppReturn = (code == 0 && bridge.supportsInAppShutdown)
            let unlockSession = clearedForRetry || cleanInAppReturn
            bridge.clearTouchState()
            CloudSaveSync.syncInBackground(titleKey: plan.titleKey, localDirectory: plan.supportURL) { report, _ in
                Self.logSaveSync(diag, phase: "post-exit", report: report, timedOut: false)
            }
            diag?.log("title exited with code \(code) after \(String(format: "%.2f", duration))s (unlock=\(unlockSession))", category: "session")
            if clearedForRetry {
                diag?.log("startup failure cleared session lock for immediate retry", category: "session")
            } else if cleanInAppReturn {
                diag?.log("clean in-app return unlocked session for game switching", category: "session")
            }
            diag?.onOutputLine = nil
            diag?.endOutputCapture()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let wasUserQuit = self.isShuttingDown
                    self.isShuttingDown = false
                    self.cancelShutdownWatchdog()
                    self.stopShaderCompileMonitor()
                    self.clearBackgroundPause()
                    self.headroomMonitor?.stop()
                    self.headroomMonitor = nil
                    self.vmHeadroom = nil
                    self.stopFpsPoll()
                    if unlockSession {
                        self.titleStarted = false
                    }
                    LibraryMetadataStore.shared.endSession(titleKey: titleKey)
                    CrashBreadcrumbStore.clearLaunchContext()
                    self.state = .finished(gameID: gameID, exitCode: code)
                    if wasUserQuit && code == 0 {
                        // The player chose to quit, so there is nothing to resume.
                        QuickResumeStore(supportRoot: plan.supportURL.deletingLastPathComponent()).remove(gameID: gameID)
                        self.onCleanInAppQuit?()
                    }
                }
            }
        }

        let runOnMainThread = plan.runOnMainThread
        // Pull newer saves before the title reads them. Runs off the main actor; a slow iCloud delays only the title, by
        // at most the timeout (the sync then finishes in the background).
        CloudSaveSync.syncInBackground(
            titleKey: plan.titleKey,
            localDirectory: plan.supportURL,
            timeout: Self.preLaunchSaveSyncTimeout
        ) { report, timedOut in
            Self.logSaveSync(diag, phase: "pre-launch", report: report, timedOut: timedOut)
            if runOnMainThread {
                DispatchQueue.main.async(execute: body)
            } else {
                let thread = Thread(block: body)
                thread.name = "metal360.title.\(gameID)"
                thread.stackSize = Self.titleThreadStackSize
                thread.qualityOfService = .userInteractive
                thread.start()
            }
        }
    }

    /// Longest the title waits for the pre-launch save sync.
    public nonisolated static let preLaunchSaveSyncTimeout: TimeInterval = 5.0

    nonisolated static func logSaveSync(_ diag: DiagnosticLogStore?, phase: String, report: CloudSaveSyncReport?, timedOut: Bool) {
        if timedOut {
            diag?.log("save sync (\(phase)) still running after \(Int(preLaunchSaveSyncTimeout))s; starting title", category: "saves")
        } else if let report {
            diag?.log("save sync (\(phase)): up=\(report.uploaded) down=\(report.downloaded) conflicts=\(report.conflictsBackedUp) skipped=\(report.skipped) error=\(report.error ?? "-")", category: "saves")
        }
    }

    /// Leaves the host UI after the title has finished (or never started).
    public func dismiss() {
        guard !isRunning else { return }
        cancelShutdownWatchdog()
        isShuttingDown = false
        clearBackgroundPause()
        stopShaderCompileMonitor()
        diagnostics?.onOutputLine = nil
        bridge.clearTouchState()
        state = .idle
        activePlan = nil
    }

    /// Calls the C entry with a heap-allocated, NULL-terminated `argv` that outlives the call.
    nonisolated static func invoke(_ entry: RexIOSRunTitleFunction, arguments: [String]) -> Int32 {
        let argv = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: arguments.count + 1)
        for (index, arg) in arguments.enumerated() {
            argv[index] = strdup(arg)
        }
        argv[arguments.count] = nil
        // argv is intentionally leaked: the runtime may retain pointers into it for its lifetime.
        return entry(Int32(arguments.count), argv)
    }
}

/// Spaces out automatic Quick Resume captures after a failure so a title that cannot capture is not retried (and its
/// engine stalled) on every background. The cooldown doubles per consecutive failure, up to `maxCooldown`.
struct QuickResumeBackoff: Equatable {
    var baseCooldown: TimeInterval
    var maxCooldown: TimeInterval = 600
    private(set) var consecutiveFailures = 0
    private var lastFailure: TimeInterval?

    func allows(now: TimeInterval) -> Bool {
        guard let lastFailure else { return true }
        let cooldown = min(maxCooldown, baseCooldown * Double(1 << min(consecutiveFailures - 1, 20)))
        return now - lastFailure >= cooldown
    }

    mutating func recordFailure(now: TimeInterval) {
        consecutiveFailures += 1
        lastFailure = now
    }

    mutating func recordSuccess() { reset() }

    mutating func reset() {
        consecutiveFailures = 0
        lastFailure = nil
    }
}
