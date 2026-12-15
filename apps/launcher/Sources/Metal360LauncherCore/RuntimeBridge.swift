// SPDX-License-Identifier: 0BSD

import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Exported C symbol names this host binds at runtime.
///
/// The touch ABI matches `rex/hid/touch_input_c.h` exported from `librexbase.dylib`;
/// the title entry matches `REX_TITLE_DYLIB` in `rex/app/title_app.h`.
public enum Metal360RuntimeSymbol {
    public static let touchInputSet = "rex_touch_input_set"
    public static let touchInputClear = "rex_touch_input_clear"
    public static let touchInputSetConnected = "rex_touch_input_set_connected"
    public static let touchInputSetRumbleCallback = "rex_touch_input_set_rumble_callback"
    public static let iosSetHostMetalLayer = "rex_ios_set_host_metal_layer"
    public static let iosSetHostMetalLayerScale = "rex_ios_set_host_metal_layer_scale"
    public static let iosResizeHostMetalLayer = "rex_ios_resize_host_metal_layer"
    public static let iosClearHostMetalLayer = "rex_ios_clear_host_metal_layer"
    public static let iosShaderCompileActive = "rex_ios_shader_compile_active"
    public static let shaderProgressGet = "rex_shader_progress_get"
    public static let iosRequestShutdown = "rex_ios_request_shutdown"
    /// Optional `void rex_ios_set_backgrounded(bool)` from `librexbase.dylib`: pauses Metal work while the app is not active.
    public static let iosSetBackgrounded = "rex_ios_set_backgrounded"
    public static let iosTakePendingRelaunch = "rex_ios_take_pending_relaunch"
    /// Optional `size_t rex_ios_trim_memory(int level)` from `librexbase.dylib` (1 = warning, 2 = critical): bytes reclaimed.
    public static let iosTrimMemory = "rex_ios_trim_memory"
    public static let iosSetGameRegistrar = "rex_ios_set_game_registrar"
    public static let gameRegisterSymbol = "_ZN3rex12RegisterGameERNS_7GameApiE"
    public static let iosRunTitle = "rex_ios_run_title"
    /// Zero-JIT, zero-AOT interpreter entry exported by `librexppc-vm.dylib` (same signature as `rex_ios_run_title`).
    public static let iosRunTitleVM = "rex_ios_run_title_vm"
    /// `bool rex_runtime_get_fps(RexFpsTelemetry*)` from `librexbase.dylib`.
    public static let runtimeGetFps = "rex_runtime_get_fps"
    /// `int rex_savepoint_is_available(void)` / `int rex_savepoint_capture(path, err_buf, err_cap)` (optional; newer engines only).
    public static let savepointIsAvailable = "rex_savepoint_is_available"
    public static let savepointCapture = "rex_savepoint_capture"
    public static let setAchievementCallback = "rex_set_achievement_callback"
    /// Headless shader precompile + cancel (`rex/ui/shader_progress_c.h`, exported by `librexgpu-xenos-metal.dylib`).
    public static let metalPrecompileM360Shaders = "rex_metal_precompile_m360_shaders"
    public static let shaderPrecompileCancel = "rex_shader_precompile_cancel"
}

/// C layout of `RexFpsTelemetry` (`rex_runtime_get_fps`). Field order and padding must match the engine header.
public struct RexFpsTelemetry {
    public var gameFps: Float = 0
    public var displayFps: Float = 0
    public var frameTimeMs: Float = 0
    public var frameGenActive: UInt8 = 0
    public var upscaleActive: UInt8 = 0
    public var reserved: (UInt8, UInt8) = (0, 0)
    public var frameCount: UInt64 = 0

    public init() {}
}

/// Swift-side live FPS snapshot read from the engine at 1 Hz for the HUD pill and the Wi-Fi dashboard.
public struct LiveFpsTelemetry: Equatable, Sendable {
    public var gameFps: Double
    public var displayFps: Double
    public var frameTimeMs: Double
    public var frameGenActive: Bool
    public var upscaleActive: Bool
    public var frameCount: UInt64

    public init(
        gameFps: Double, displayFps: Double, frameTimeMs: Double = 0,
        frameGenActive: Bool = false, upscaleActive: Bool = false, frameCount: UInt64 = 0
    ) {
        self.gameFps = gameFps
        self.displayFps = displayFps
        self.frameTimeMs = frameTimeMs
        self.frameGenActive = frameGenActive
        self.upscaleActive = upscaleActive
        self.frameCount = frameCount
    }

    init(raw: RexFpsTelemetry) {
        func clean(_ v: Float) -> Double { v.isFinite ? max(0, Double(v)) : 0 }
        self.init(
            gameFps: clean(raw.gameFps), displayFps: clean(raw.displayFps), frameTimeMs: clean(raw.frameTimeMs),
            frameGenActive: raw.frameGenActive != 0, upscaleActive: raw.upscaleActive != 0, frameCount: raw.frameCount
        )
    }

    /// HUD pill text: `"30→60 FPS · 4.6×"`, `"60 FPS · 4.6×"`, or just `"4.6×"` when FPS is unknown (nil/zero).
    public static func pillText(fps: LiveFpsTelemetry?, headroom: Double?) -> String? {
        var parts: [String] = []
        if let fps, fps.displayFps >= 0.5 {
            let shown = Int(fps.displayFps.rounded())
            if fps.frameGenActive, fps.gameFps >= 0.5 {
                parts.append("\(Int(fps.gameFps.rounded()))→\(shown) FPS")
            } else {
                parts.append("\(shown) FPS")
            }
        }
        if let headroom { parts.append(String(format: "%.1f×", headroom)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Resolves C symbols and opens dynamic libraries. Abstracted so tests can inject fakes.
public protocol RuntimeSymbolResolving: Sendable {
    /// Opens a library globally; returns `true` when it was loaded (or already resident).
    func openLibrary(atPath path: String) -> Bool
    /// Looks up an exported C symbol in every loaded image (`RTLD_DEFAULT`).
    func resolve(_ symbol: String) -> UnsafeMutableRawPointer?
}

/// Default `dlopen` / `dlsym(RTLD_DEFAULT, ...)` resolver.
public struct DlsymRuntimeResolver: RuntimeSymbolResolving {
    public init() {}

    public func openLibrary(atPath path: String) -> Bool {
        dlopen(path, RTLD_NOW | RTLD_GLOBAL) != nil
    }

    public func resolve(_ symbol: String) -> UnsafeMutableRawPointer? {
        // RTLD_DEFAULT is ((void*)-2) on Apple platforms.
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        return dlsym(rtldDefault, symbol)
    }
}

/// Normalized, clamped payload passed across the `rex_touch_input_set` C ABI.
public struct EncodedTouchState: Equatable, Sendable {
    public var leftX: Float
    public var leftY: Float
    public var rightX: Float
    public var rightY: Float
    public var leftTrigger: Float
    public var rightTrigger: Float
    public var buttons: UInt16
    public var active: UInt8

    public init(
        leftX: Float, leftY: Float, rightX: Float, rightY: Float,
        leftTrigger: Float, rightTrigger: Float, buttons: UInt16, active: UInt8
    ) {
        self.leftX = leftX
        self.leftY = leftY
        self.rightX = rightX
        self.rightY = rightY
        self.leftTrigger = leftTrigger
        self.rightTrigger = rightTrigger
        self.buttons = buttons
        self.active = active
    }

    public static let inactive = EncodedTouchState(
        leftX: 0, leftY: 0, rightX: 0, rightY: 0,
        leftTrigger: 0, rightTrigger: 0, buttons: 0, active: 0
    )
}

/// Live Metal shader/pipeline compilation progress snapshot from `rex_shader_progress_get`.
public struct ShaderCompileProgress: Equatable, Sendable {
    public var pipelinesPending: Int
    public var seedQueued: Int
    public var seedPending: Int
    public var isActive: Bool

    public init(
        pipelinesPending: Int = 0,
        seedQueued: Int = 0,
        seedPending: Int = 0,
        isActive: Bool = false
    ) {
        self.pipelinesPending = max(0, pipelinesPending)
        self.seedQueued = max(0, seedQueued)
        self.seedPending = max(0, seedPending)
        self.isActive = isActive
    }

    public var seedCompleted: Int {
        max(0, seedQueued - seedPending)
    }

    public var seedFraction: Double? {
        guard seedQueued > 0, seedPending > 0 else { return nil }
        return min(max(Double(seedCompleted) / Double(seedQueued), 0.0), 1.0)
    }

    public var isWorkPending: Bool {
        isActive || pipelinesPending > 0 || (seedQueued > 0 && seedPending > 0)
    }
}

/// Weak/dynamic bridge from the SwiftUI touch gamepad to the `rexhid` virtual pad (Player 1).
///
/// When the engine dylibs are not bundled (UI-only preview builds, macOS, tests) every call
/// is a silent no-op. Once `librexbase.dylib` is resident, calls drive pad slot 0 live.
public final class Metal360RuntimeBridge: @unchecked Sendable {
    public typealias TouchSetFunction = @convention(c) (Float, Float, Float, Float, Float, Float, UInt16, UInt8) -> Void
    public typealias TouchClearFunction = @convention(c) () -> Void
    public typealias TouchSetConnectedFunction = @convention(c) (UInt8) -> Void
    /// `void (*RexTouchRumbleCallback)(uint32_t user_index, uint16_t left_motor, uint16_t right_motor, void* userdata)`.
    public typealias RumbleCallbackFunction = @convention(c) (UInt32, UInt16, UInt16, UnsafeMutableRawPointer?) -> Void
    /// `void rex_touch_input_set_rumble_callback(RexTouchRumbleCallback cb, void* userdata)`.
    public typealias TouchSetRumbleCallbackFunction = @convention(c) (RumbleCallbackFunction?, UnsafeMutableRawPointer?) -> Void
    public typealias IOSSetHostMetalLayerFunction = @convention(c) (UnsafeMutableRawPointer?, Int32, Int32) -> Void
    public typealias IOSSetHostMetalLayerScaleFunction = @convention(c) (Float) -> Void
    public typealias IOSResizeHostMetalLayerFunction = @convention(c) (Int32, Int32) -> Void
    public typealias IOSClearHostMetalLayerFunction = @convention(c) () -> Void
    public typealias IOSShaderCompileActiveFunction = @convention(c) () -> UInt8
    public typealias ShaderProgressGetFunction = @convention(c) (UnsafeMutableRawPointer?) -> Void
    public typealias IOSRequestShutdownFunction = @convention(c) () -> Void
    public typealias IOSSetBackgroundedFunction = @convention(c) (Bool) -> Void
    public typealias IOSTrimMemoryFunction = @convention(c) (Int32) -> Int
    public typealias IOSTakePendingRelaunchFunction = @convention(c) (UnsafeMutablePointer<CChar>?, Int, UnsafeMutablePointer<CChar>?, Int) -> UInt8
    public typealias IOSSetGameRegistrarFunction = @convention(c) (UnsafeMutableRawPointer?) -> Void
    /// `int rex_metal_precompile_m360_shaders(const char* m360_path, const char* fallback_seed_dir, const char* cache_dir, uint32_t title_id)`.
    public typealias MetalPrecompileM360ShadersFunction = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UInt32) -> Int32
    public typealias ShaderPrecompileCancelFunction = @convention(c) () -> Void
    /// `bool rex_runtime_get_fps(RexFpsTelemetry* out)`.
    public typealias RuntimeGetFpsFunction = @convention(c) (UnsafeMutableRawPointer?) -> UInt8

    /// `int rex_savepoint_is_available(void)`.
    public typealias SavepointIsAvailableFunction = @convention(c) () -> Int32
    /// `int rex_savepoint_capture(const char* path_utf8, char* err_buf, size_t err_cap)`; 0 on success.
    public typealias SavepointCaptureFunction = @convention(c) (UnsafePointer<CChar>?, UnsafeMutablePointer<CChar>?, Int) -> Int32

    /// Process-wide bridge used by the app UI.
    public static let shared = Metal360RuntimeBridge()

    /// Library basename that exports the touch ABI.
    public static let engineBaseLibraryName = "librexbase.dylib"
    /// Library basename that exports `rex_metal_precompile_m360_shaders`.
    public static let engineMetalLibraryName = "librexgpu-xenos-metal.dylib"
    /// Library basename that exports `rex_ios_run_title_vm` (Universal Zero-JIT VM).
    public static let enginePpcVmLibraryName = "librexppc-vm.dylib"

    private struct CachedHostSurface {
        var layer: UnsafeMutableRawPointer
        var pixelWidth: Int32
        var pixelHeight: Int32
        var backingScale: Float
    }

    private let resolver: any RuntimeSymbolResolving
    private let lock = NSLock()
    private var touchSet: TouchSetFunction?
    private var touchClear: TouchClearFunction?
    private var touchSetConnected: TouchSetConnectedFunction?
    private var touchSetRumbleCallback: TouchSetRumbleCallbackFunction?
    private var rumbleContext: RumbleContext?
    private var achievementContext: AchievementContext?
    private var hostLayerSet: IOSSetHostMetalLayerFunction?
    private var hostLayerSetScale: IOSSetHostMetalLayerScaleFunction?
    private var hostLayerResize: IOSResizeHostMetalLayerFunction?
    private var hostLayerClear: IOSClearHostMetalLayerFunction?
    private var shaderCompileActiveFn: IOSShaderCompileActiveFunction?
    private var shaderProgressGetFn: ShaderProgressGetFunction?
    private var requestShutdownFn: IOSRequestShutdownFunction?
    private var setBackgroundedFn: IOSSetBackgroundedFunction?
    private var trimMemoryFn: IOSTrimMemoryFunction?
    private var titleRunning = false
    private var takePendingRelaunchFn: IOSTakePendingRelaunchFunction?
    private var setGameRegistrarFn: IOSSetGameRegistrarFunction?
    private var precompileFn: MetalPrecompileM360ShadersFunction?
    private var precompileCancelFn: ShaderPrecompileCancelFunction?
    private var runTitleVMFn: RexIOSRunTitleFunction?
    private var runtimeGetFpsFn: RuntimeGetFpsFunction?
    private var savepointIsAvailableFn: SavepointIsAvailableFunction?
    private var savepointCaptureFn: SavepointCaptureFunction?
    private var cachedHostSurface: CachedHostSurface?
    private var desiredTouchConnected: Bool?
    private var lastSent: EncodedTouchState?
    private var sentCount: Int = 0

    public init(resolver: any RuntimeSymbolResolving = DlsymRuntimeResolver()) {
        self.resolver = resolver
    }

    /// `true` once `rex_touch_input_set` and `rex_touch_input_clear` are bound.
    public var isEngineAvailable: Bool {
        lock.lock(); defer { lock.unlock() }
        return touchSet != nil && touchClear != nil
    }

    /// `true` once `rex_ios_set_host_metal_layer` is bound from `librexbase.dylib`.
    public var isHostMetalLayerAvailable: Bool {
        lock.lock(); defer { lock.unlock() }
        return hostLayerSet != nil
    }

    /// `true` if optional `rex_ios_shader_compile_active` is exported by the engine.
    public var hasShaderCompileActiveHook: Bool {
        lock.lock(); defer { lock.unlock() }
        return shaderCompileActiveFn != nil
    }

    /// `true` if `rex_shader_progress_get` is exported by the engine (`librexbase.dylib`).
    public var hasShaderProgressHook: Bool {
        lock.lock(); defer { lock.unlock() }
        return shaderProgressGetFn != nil
    }

    /// `true` if `rex_ios_request_shutdown` is exported by the engine, enabling true in-app game switching.
    public var supportsInAppShutdown: Bool {
        lock.lock(); defer { lock.unlock() }
        return requestShutdownFn != nil
    }

    /// `true` if the optional `rex_ios_set_backgrounded` hook is exported by the engine (older engines lack it).
    public var hasBackgroundedHook: Bool {
        lock.lock(); defer { lock.unlock() }
        return setBackgroundedFn != nil
    }

    /// Tells the engine the app left (`true`) or re-entered (`false`) the foreground so it can pause Metal work.
    /// Returns `false`, doing nothing, when the engine does not export the hook.
    @discardableResult
    public func setBackgrounded(_ backgrounded: Bool) -> Bool {
        lock.lock()
        let fn = setBackgroundedFn
        lock.unlock()
        guard let fn else { return false }
        fn(backgrounded)
        return true
    }

    /// `true` while a title is running; set by the game session. Memory trims are only forwarded then.
    public var isTitleRunning: Bool {
        get { lock.withLock { titleRunning } }
        set { lock.withLock { titleRunning = newValue } }
    }

    /// Asks the engine to release caches (`rex_ios_trim_memory`). Returns the bytes it reclaimed, or `nil`
    /// when no title is running or the engine does not export the hook.
    public func trimMemory(level: Int32) -> Int? {
        let fn: IOSTrimMemoryFunction? = lock.withLock { titleRunning ? trimMemoryFn : nil }
        return fn?(level)
    }

    /// Queries optional `rex_ios_shader_compile_active()` (returns `false` when unbound).
    public var isEngineShaderCompileActive: Bool {
        lock.lock()
        let fn = shaderCompileActiveFn
        lock.unlock()
        guard let fn else { return false }
        return fn() != 0
    }

    /// Queries `rex_shader_progress_get(RexShaderCompileProgress*)` when bound; returns `nil` when unbound.
    public func shaderCompileProgress() -> ShaderCompileProgress? {
        lock.lock()
        let fn = shaderProgressGetFn
        lock.unlock()
        guard let fn else { return nil }
        var raw: (UInt32, UInt32, UInt32, UInt32) = (0, 0, 0, 0)
        withUnsafeMutableBytes(of: &raw) { buf in
            fn(buf.baseAddress)
        }
        return ShaderCompileProgress(
            pipelinesPending: Int(raw.0),
            seedQueued: Int(raw.1),
            seedPending: Int(raw.2),
            isActive: raw.3 != 0
        )
    }

    /// `true` once the headless `rex_metal_precompile_m360_shaders` + `rex_shader_precompile_cancel` pair is bound.
    public var supportsHeadlessShaderPrecompile: Bool {
        lock.lock(); defer { lock.unlock() }
        return precompileFn != nil && precompileCancelFn != nil
    }

    /// Binds the headless precompile ABI (plus `rex_shader_progress_get`) from resident images, else opens each
    /// candidate library on disk and retries. Returns `supportsHeadlessShaderPrecompile`; older engines without
    /// the export return `false` so callers fall back to "Launch & Precompile Shaders".
    @discardableResult
    public func bindShaderPrecompile(
        candidateLibraries: [URL] = Metal360RuntimeBridge.defaultShaderPrecompileLibraries()
    ) -> Bool {
        if bindShaderPrecompileSymbols() {
            return true
        }
        for url in candidateLibraries where FileManager.default.fileExists(atPath: url.path) {
            if resolver.openLibrary(atPath: url.path), bindShaderPrecompileSymbols() {
                return true
            }
        }
        return false
    }

    private func bindShaderPrecompileSymbols() -> Bool {
        let precompilePtr = resolver.resolve(Metal360RuntimeSymbol.metalPrecompileM360Shaders)
        let cancelPtr = resolver.resolve(Metal360RuntimeSymbol.shaderPrecompileCancel)
        let progressPtr = resolver.resolve(Metal360RuntimeSymbol.shaderProgressGet)
        lock.lock()
        if let precompilePtr, let cancelPtr {
            precompileFn = unsafeBitCast(precompilePtr, to: MetalPrecompileM360ShadersFunction.self)
            precompileCancelFn = unsafeBitCast(cancelPtr, to: ShaderPrecompileCancelFunction.self)
        }
        if let progressPtr {
            shaderProgressGetFn = unsafeBitCast(progressPtr, to: ShaderProgressGetFunction.self)
        }
        let ok = precompileFn != nil && precompileCancelFn != nil
        lock.unlock()
        return ok
    }

    /// Runs `rex_metal_precompile_m360_shaders` synchronously; call it off the main thread.
    /// Returns `nil` when unbound, else `0` done, `1` cancelled (progress saved), `< 0` error.
    public func precompileM360Shaders(
        m360Path: String?,
        fallbackSeedDir: String?,
        cacheDir: String,
        titleID: UInt32
    ) -> Int32? {
        lock.lock()
        let fn = precompileFn
        lock.unlock()
        guard let fn else { return nil }
        func withOptionalCString<R>(_ value: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
            guard let value else { return body(nil) }
            return value.withCString { body($0) }
        }
        return withOptionalCString(m360Path) { m360 in
            withOptionalCString(fallbackSeedDir) { seed in
                cacheDir.withCString { cache in fn(m360, seed, cache, titleID) }
            }
        }
    }

    /// Asks a running headless precompile to stop via `rex_shader_precompile_cancel()` (it saves progress and returns `1`).
    @discardableResult
    public func cancelShaderPrecompile() -> Bool {
        lock.lock()
        let fn = precompileCancelFn
        lock.unlock()
        guard let fn else { return false }
        fn()
        return true
    }

    /// User-facing text for `rex_metal_precompile_m360_shaders` error codes.
    public static func shaderPrecompileErrorDescription(_ code: Int32) -> String {
        switch code {
        case -1: return "Invalid precompile arguments."
        case -2: return "No Title ID found for this game."
        case -3: return "No shader seed found in the .m360 or bundled seed folder."
        case -4: return "The shader seed is unreadable or from another engine version."
        case -5: return "No Metal device available."
        case -6: return "Shader translation or cache storage failed to initialize."
        default: return "Shader precompile failed (code \(code))."
        }
    }

    /// Signals the running title to exit cleanly via `rex_ios_request_shutdown()`.
    /// Returns `true` when the symbol was bound and invoked.
    @discardableResult
    public func requestShutdown() -> Bool {
        lock.lock()
        let fn = requestShutdownFn
        lock.unlock()
        guard let fn else { return false }
        fn()
        return true
    }

    /// Queries optional `rex_ios_take_pending_relaunch(buf, cap, outArgs, argsCap)` when a title exits via `XamLoaderLaunchTitle`.
    /// Returns the requested target path/basename (e.g. `"default_mp.xex"`), or `nil` if none / unbound.
    public func takePendingRelaunchTarget() -> String? {
        lock.lock()
        let fn = takePendingRelaunchFn
        lock.unlock()
        guard let fn else { return nil }
        var buffer = [CChar](repeating: 0, count: 512)
        let ok = buffer.withUnsafeMutableBufferPointer { ptr -> UInt8 in
            fn(ptr.baseAddress, ptr.count, nil, 0)
        }
        guard ok != 0 else { return nil }
        let raw = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? nil : raw
    }

    /// Registers the active game dylib's `rex::RegisterGame(rex::GameApi&)` symbol with `librexbase.dylib`
    /// before entering `rex_ios_run_title`, or clears it with `nil` afterward.
    /// Returns `true` when `rex_ios_set_game_registrar` was bound and invoked (safe no-op if unbound).
    @discardableResult
    public func setGameRegistrar(_ fn: UnsafeMutableRawPointer?) -> Bool {
        lock.lock()
        let setter = setGameRegistrarFn
        lock.unlock()
        guard let setter else { return false }
        setter(fn)
        return true
    }

    /// Last payload forwarded to the engine (`nil` when nothing has been sent).
    public var lastSentState: EncodedTouchState? {
        lock.lock(); defer { lock.unlock() }
        return lastSent
    }

    /// Number of `rex_touch_input_set` / `rex_touch_input_clear` invocations performed.
    public var forwardedCallCount: Int {
        lock.lock(); defer { lock.unlock() }
        return sentCount
    }

    /// Binds the touch ABI. First tries symbols already resident (`RTLD_DEFAULT`), then opens
    /// each candidate library that exists on disk and retries. Returns `isEngineAvailable`.
    @discardableResult
    public func bind(candidateLibraries: [URL] = Metal360RuntimeBridge.defaultCandidateLibraries()) -> Bool {
        if bindResolvedSymbols() {
            return true
        }
        for url in candidateLibraries where FileManager.default.fileExists(atPath: url.path) {
            if resolver.openLibrary(atPath: url.path), bindResolvedSymbols() {
                return true
            }
        }
        return false
    }

    /// Re-resolves the touch and host-surface symbols from already-loaded images (e.g. after a game dylib
    /// pulled in `librexbase.dylib`). Returns `isEngineAvailable`.
    @discardableResult
    public func bindResolvedSymbols() -> Bool {
        let setPtr = resolver.resolve(Metal360RuntimeSymbol.touchInputSet)
        let clearPtr = resolver.resolve(Metal360RuntimeSymbol.touchInputClear)
        let connectedPtr = resolver.resolve(Metal360RuntimeSymbol.touchInputSetConnected)
        let rumblePtr = resolver.resolve(Metal360RuntimeSymbol.touchInputSetRumbleCallback)
        let hostSetPtr = resolver.resolve(Metal360RuntimeSymbol.iosSetHostMetalLayer)
        let hostScalePtr = resolver.resolve(Metal360RuntimeSymbol.iosSetHostMetalLayerScale)
        let hostResizePtr = resolver.resolve(Metal360RuntimeSymbol.iosResizeHostMetalLayer)
        let hostClearPtr = resolver.resolve(Metal360RuntimeSymbol.iosClearHostMetalLayer)
        let shaderCompilePtr = resolver.resolve(Metal360RuntimeSymbol.iosShaderCompileActive)
        let shaderProgressPtr = resolver.resolve(Metal360RuntimeSymbol.shaderProgressGet)
        let requestShutdownPtr = resolver.resolve(Metal360RuntimeSymbol.iosRequestShutdown)
        let setBackgroundedPtr = resolver.resolve(Metal360RuntimeSymbol.iosSetBackgrounded)
        let trimMemoryPtr = resolver.resolve(Metal360RuntimeSymbol.iosTrimMemory)
        let relaunchPtr = resolver.resolve(Metal360RuntimeSymbol.iosTakePendingRelaunch)
        let setGameRegistrarPtr = resolver.resolve(Metal360RuntimeSymbol.iosSetGameRegistrar)
        let fpsPtr = resolver.resolve(Metal360RuntimeSymbol.runtimeGetFps)
        let savepointAvailablePtr = resolver.resolve(Metal360RuntimeSymbol.savepointIsAvailable)
        let savepointCapturePtr = resolver.resolve(Metal360RuntimeSymbol.savepointCapture)

        var replaySurface: CachedHostSurface?
        var replaySetFn: IOSSetHostMetalLayerFunction?
        var replayScaleFn: IOSSetHostMetalLayerScaleFunction?
        var replayTouchConnected: Bool?
        var replayTouchConnectedFn: TouchSetConnectedFunction?

        lock.lock()
        if let hostSetPtr {
            hostLayerSet = unsafeBitCast(hostSetPtr, to: IOSSetHostMetalLayerFunction.self)
        }
        if let hostScalePtr {
            hostLayerSetScale = unsafeBitCast(hostScalePtr, to: IOSSetHostMetalLayerScaleFunction.self)
        }
        if let hostResizePtr {
            hostLayerResize = unsafeBitCast(hostResizePtr, to: IOSResizeHostMetalLayerFunction.self)
        }
        if let hostClearPtr {
            hostLayerClear = unsafeBitCast(hostClearPtr, to: IOSClearHostMetalLayerFunction.self)
        }
        if let shaderCompilePtr {
            shaderCompileActiveFn = unsafeBitCast(shaderCompilePtr, to: IOSShaderCompileActiveFunction.self)
        }
        if let shaderProgressPtr {
            shaderProgressGetFn = unsafeBitCast(shaderProgressPtr, to: ShaderProgressGetFunction.self)
        }
        if let requestShutdownPtr {
            requestShutdownFn = unsafeBitCast(requestShutdownPtr, to: IOSRequestShutdownFunction.self)
        }
        if let setBackgroundedPtr {
            setBackgroundedFn = unsafeBitCast(setBackgroundedPtr, to: IOSSetBackgroundedFunction.self)
        }
        if let trimMemoryPtr {
            trimMemoryFn = unsafeBitCast(trimMemoryPtr, to: IOSTrimMemoryFunction.self)
        }
        if let relaunchPtr {
            takePendingRelaunchFn = unsafeBitCast(relaunchPtr, to: IOSTakePendingRelaunchFunction.self)
        }
        if let setGameRegistrarPtr {
            setGameRegistrarFn = unsafeBitCast(setGameRegistrarPtr, to: IOSSetGameRegistrarFunction.self)
        }
        if let fpsPtr {
            runtimeGetFpsFn = unsafeBitCast(fpsPtr, to: RuntimeGetFpsFunction.self)
        }
        if let savepointAvailablePtr, let savepointCapturePtr {
            savepointIsAvailableFn = unsafeBitCast(savepointAvailablePtr, to: SavepointIsAvailableFunction.self)
            savepointCaptureFn = unsafeBitCast(savepointCapturePtr, to: SavepointCaptureFunction.self)
        }
        if let cached = cachedHostSurface, let setFn = hostLayerSet {
            replaySurface = cached
            replaySetFn = setFn
            replayScaleFn = hostLayerSetScale
        }
        if let rumblePtr {
            touchSetRumbleCallback = unsafeBitCast(rumblePtr, to: TouchSetRumbleCallbackFunction.self)
        }
        var touchOK = false
        if let setPtr, let clearPtr {
            touchSet = unsafeBitCast(setPtr, to: TouchSetFunction.self)
            touchClear = unsafeBitCast(clearPtr, to: TouchClearFunction.self)
            touchSetConnected = connectedPtr.map { unsafeBitCast($0, to: TouchSetConnectedFunction.self) }
            touchOK = true
        } else {
            touchOK = touchSet != nil && touchClear != nil
        }
        if let desired = desiredTouchConnected, let connectedFn = touchSetConnected {
            replayTouchConnected = desired
            replayTouchConnectedFn = connectedFn
        }
        lock.unlock()

        if let replaySurface, let replaySetFn {
            if replaySurface.backingScale > 0 {
                replayScaleFn?(replaySurface.backingScale)
            }
            replaySetFn(replaySurface.layer, replaySurface.pixelWidth, replaySurface.pixelHeight)
        }
        if let replayTouchConnected, let replayTouchConnectedFn {
            replayTouchConnectedFn(replayTouchConnected ? 1 : 0)
        }
        armRumbleCallback()
        return touchOK
    }

    /// Live FPS from `rex_runtime_get_fps`; `nil` when the engine does not export it or reports no frame yet.
    public func liveFpsTelemetry() -> LiveFpsTelemetry? {
        lock.lock()
        let fn = runtimeGetFpsFn
        lock.unlock()
        guard let fn else { return nil }
        var raw = RexFpsTelemetry()
        guard withUnsafeMutablePointer(to: &raw, { fn(UnsafeMutableRawPointer($0)) }) != 0 else { return nil }
        return LiveFpsTelemetry(raw: raw)
    }

    /// `true` when the engine exports the savepoint ABI and reports a title able to capture right now.
    public var isSavepointCaptureAvailable: Bool {
        lock.lock()
        let fn = savepointIsAvailableFn
        lock.unlock()
        return (fn?() ?? 0) != 0
    }

    /// Captures a `.rexsp` to `url` (parent folder created). Blocks while the engine snapshots: call off the main thread.
    public func captureSavepoint(to url: URL) -> Result<Void, SavepointError> {
        lock.lock()
        let fn = savepointCaptureFn
        lock.unlock()
        guard let fn else { return .failure(.unavailable) }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            return .failure(.io(error.localizedDescription))
        }
        var err = [CChar](repeating: 0, count: 256)
        let code = url.path.withCString { fn($0, &err, err.count) }
        guard code != 0 else { return .success(()) }
        let message = String(cString: err)
        return .failure(.engine(message.isEmpty ? "Engine returned \(code)" : message))
    }

    /// `true` once `rex_ios_run_title_vm` is bound (Universal Zero-JIT VM can boot any `.m360`).
    public var isUniversalVMAvailable: Bool {
        lock.lock(); defer { lock.unlock() }
        return runTitleVMFn != nil
    }

    /// Binds `rex_ios_run_title_vm`, opening `librexppc-vm.dylib` (globally) on demand when it is not resident.
    @discardableResult
    public func bindUniversalVM(
        candidateLibraries: [URL] = Metal360RuntimeBridge.defaultUniversalVMLibraries()
    ) -> Bool {
        if isUniversalVMAvailable { return true }
        func tryBind() -> Bool {
            guard let ptr = resolver.resolve(Metal360RuntimeSymbol.iosRunTitleVM) else { return false }
            lock.lock()
            runTitleVMFn = unsafeBitCast(ptr, to: RexIOSRunTitleFunction.self)
            lock.unlock()
            return true
        }
        if tryBind() { return true }
        for url in candidateLibraries where FileManager.default.fileExists(atPath: url.path) {
            if resolver.openLibrary(atPath: url.path) {
                _ = bindResolvedSymbols() // the VM image may have pulled in librexbase
                if tryBind() { return true }
            }
        }
        return false
    }

    /// Runs `rex_ios_run_title_vm(argc, argv)` synchronously (call off the main thread); `nil` when unbound.
    public func runTitleVM(argv: [String]) -> Int32? {
        lock.lock()
        let fn = runTitleVMFn
        lock.unlock()
        guard let fn else { return nil }
        return IOSGameSessionController.invoke(fn, arguments: argv)
    }

    /// The bound VM entry, for a session to run on its title thread.
    var universalVMEntry: RexIOSRunTitleFunction? {
        lock.lock(); defer { lock.unlock() }
        return runTitleVMFn
    }

    /// On-disk candidates for one engine library, framework layout first: `Frameworks/<stem>.framework/<stem>`
    /// (App Store builds, ITMS-90171) then `Frameworks/lib<stem>.dylib` (sideloaded builds). `name` is `lib<stem>.dylib`.
    public static func libraryURLs(named name: String, in frameworks: URL) -> [URL] {
        var stem = name
        if stem.hasSuffix(".dylib") { stem.removeLast(".dylib".count) }
        if stem.hasPrefix("lib") { stem.removeFirst("lib".count) }
        return [
            frameworks.appendingPathComponent("\(stem).framework", isDirectory: true)
                .appendingPathComponent(stem, isDirectory: false),
            frameworks.appendingPathComponent(name, isDirectory: false),
        ]
    }

    /// The layout of `name` that exists in `frameworks`; the loose `.dylib` path when neither does.
    public static func resolveLibrary(named name: String, in frameworks: URL, fileManager: FileManager = .default) -> URL {
        let candidates = libraryURLs(named: name, in: frameworks)
        return candidates.first { fileManager.fileExists(atPath: $0.path) } ?? candidates[1]
    }

    /// Default candidates for `librexppc-vm` (`<App>.app/Frameworks/`, either layout).
    public static func defaultUniversalVMLibraries(bundle: Bundle = .main) -> [URL] {
        guard let frameworks = bundle.privateFrameworksURL else { return [] }
        return libraryURLs(named: enginePpcVmLibraryName, in: frameworks)
    }

    /// Default candidate locations for `librexbase` (`<App>.app/Frameworks/`, either layout).
    public static func defaultCandidateLibraries(bundle: Bundle = .main) -> [URL] {
        guard let frameworks = bundle.privateFrameworksURL else { return [] }
        return libraryURLs(named: engineBaseLibraryName, in: frameworks)
    }

    /// Default candidates for the headless precompile ABI (`<App>.app/Frameworks/`, either layout).
    public static func defaultShaderPrecompileLibraries(bundle: Bundle = .main) -> [URL] {
        guard let frameworks = bundle.privateFrameworksURL else { return [] }
        return [engineBaseLibraryName, engineMetalLibraryName].flatMap { libraryURLs(named: $0, in: frameworks) }
    }

    /// Converts a SwiftUI snapshot into the clamped C ABI payload.
    public static func encode(_ snapshot: VirtualGamepadSnapshot, active: Bool = true) -> EncodedTouchState {
        func axis(_ v: Float) -> Float { v.isFinite ? min(max(v, -1), 1) : 0 }
        func trigger(_ v: Float) -> Float { v.isFinite ? min(max(v, 0), 1) : 0 }
        return EncodedTouchState(
            leftX: axis(snapshot.leftX),
            leftY: axis(snapshot.leftY),
            rightX: axis(snapshot.rightX),
            rightY: axis(snapshot.rightY),
            leftTrigger: trigger(snapshot.leftTrigger),
            rightTrigger: trigger(snapshot.rightTrigger),
            buttons: UInt16(truncatingIfNeeded: snapshot.buttons.rawValue & 0xFFFF),
            active: active ? 1 : 0
        )
    }

    /// Pushes the full virtual pad state to `rexhid` (no-op without the engine).
    /// Returns `true` when the state was forwarded.
    @discardableResult
    public func setTouchState(_ snapshot: VirtualGamepadSnapshot, active: Bool = true) -> Bool {
        let encoded = Self.encode(snapshot, active: active)
        lock.lock()
        guard let fn = touchSet else {
            lock.unlock()
            return false
        }
        lastSent = encoded
        sentCount += 1
        lock.unlock()
        fn(encoded.leftX, encoded.leftY, encoded.rightX, encoded.rightY,
           encoded.leftTrigger, encoded.rightTrigger, encoded.buttons, encoded.active)
        return true
    }

    /// Resets all virtual axes/buttons and marks the overlay inactive (no-op without the engine).
    @discardableResult
    public func clearTouchState() -> Bool {
        lock.lock()
        desiredTouchConnected = false
        guard let fn = touchClear else {
            lock.unlock()
            return false
        }
        lastSent = .inactive
        sentCount += 1
        lock.unlock()
        fn()
        armRumbleCallback()  // rex_touch_input_clear drops the engine's rumble callback
        return true
    }

    /// Installs `handler` for engine rumble (`rex_touch_input_set_rumble_callback`), or removes it with `nil`.
    /// The engine invokes the C callback under its own lock, so the handler is always dispatched
    /// asynchronously on a serial queue and may freely call back into the engine. Safe no-op when the
    /// symbol is absent; the handler is re-armed automatically after a late bind, `setTouchConnected`
    /// and `clearTouchState`, because the engine drops its callback on reset.
    public func setRumbleHandler(_ handler: (@Sendable (_ userIndex: UInt32, _ left: UInt16, _ right: UInt16) -> Void)?) {
        lock.lock()
        let old = rumbleContext
        rumbleContext = handler.map(RumbleContext.init)
        let fn = touchSetRumbleCallback
        lock.unlock()
        if rumbleContext == nil, let fn {
            fn(nil, nil)  // engine guarantees the old callback never runs after this returns
        }
        armRumbleCallback()
        withExtendedLifetime(old) {}  // released only after the engine can no longer reference it
    }

    /// `true` when the engine exports the rumble callback ABI.
    public var supportsRumbleCallback: Bool {
        lock.lock(); defer { lock.unlock() }
        return touchSetRumbleCallback != nil
    }

    /// (Re)registers the current rumble context with the engine; idempotent.
    private func armRumbleCallback() {
        lock.lock()
        let fn = touchSetRumbleCallback
        let context = rumbleContext
        lock.unlock()
        guard let fn, let context else { return }
        fn(Metal360RuntimeBridge.rumbleTrampoline, Unmanaged.passUnretained(context).toOpaque())
    }

    private static let rumbleTrampoline: RumbleCallbackFunction = { user, left, right, userdata in
        guard let userdata else { return }
        Unmanaged<RumbleContext>.fromOpaque(userdata).takeUnretainedValue().deliver(user, left, right)
    }

    /// `void (*RexAchievementUnlockCallback)(title_id, achievement_id, gamerscore, name_utf8, description_utf8, user_data)`.
    public typealias AchievementCallbackFunction = @convention(c) (
        UInt32, UInt32, UInt32, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafeMutableRawPointer?
    ) -> Void
    public typealias SetAchievementCallbackFunction = @convention(c) (AchievementCallbackFunction?, UnsafeMutableRawPointer?) -> Void

    /// Installs `handler` for engine achievement unlocks, or removes it with `nil`. Looked up lazily via
    /// `dlsym`, so it is a safe no-op (returns `false`) on engines that predate `rex_set_achievement_callback`.
    /// The handler runs asynchronously on a serial queue, never under the engine lock.
    @discardableResult
    public func setAchievementHandler(
        _ handler: (@Sendable (_ titleID: UInt32, _ achievementID: UInt32, _ gamerscore: UInt32, _ name: String, _ detail: String) -> Void)?
    ) -> Bool {
        guard let raw = resolver.resolve(Metal360RuntimeSymbol.setAchievementCallback) else { return false }
        let fn = unsafeBitCast(raw, to: SetAchievementCallbackFunction.self)
        lock.lock()
        let old = achievementContext
        achievementContext = handler.map(AchievementContext.init)
        let context = achievementContext
        lock.unlock()
        if let context {
            fn(Metal360RuntimeBridge.achievementTrampoline, Unmanaged.passUnretained(context).toOpaque())
        } else {
            fn(nil, nil)
        }
        withExtendedLifetime(old) {}  // released only after the engine can no longer reference it
        return true
    }

    private static let achievementTrampoline: AchievementCallbackFunction = { title, id, score, name, detail, userdata in
        guard let userdata else { return }
        Unmanaged<AchievementContext>.fromOpaque(userdata).takeUnretainedValue().deliver(
            title, id, score, name.map { String(cString: $0) } ?? "", detail.map { String(cString: $0) } ?? "")
    }

    /// Connects/disconnects the virtual pad without clobbering axes when connecting.
    /// Caches the desired state and replays it inside `bindResolvedSymbols()` if `librexbase.dylib`
    /// is not loaded yet. Falls back to `clearTouchState()` when disconnecting on engines without the symbol.
    @discardableResult
    public func setTouchConnected(_ connected: Bool) -> Bool {
        lock.lock()
        desiredTouchConnected = connected
        let fn = touchSetConnected
        lock.unlock()
        if let fn {
            fn(connected ? 1 : 0)
            return true
        }
        return connected ? false : clearTouchState()
    }

    /// Registers the SwiftUI/UIKit host `CAMetalLayer*` with `librexbase.dylib`.
    /// If `librexbase.dylib` is not loaded yet, the registration is cached and replayed upon bind.
    @discardableResult
    public func setHostMetalLayer(
        _ layer: UnsafeMutableRawPointer,
        pixelWidth: Int32,
        pixelHeight: Int32,
        backingScale: Float = 1.0
    ) -> Bool {
        let clampedScale = (backingScale.isFinite && backingScale > 0) ? backingScale : 1.0
        lock.lock()
        cachedHostSurface = CachedHostSurface(
            layer: layer,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            backingScale: clampedScale
        )
        let setFn = hostLayerSet
        let scaleFn = hostLayerSetScale
        lock.unlock()
        guard let setFn else { return false }
        scaleFn?(clampedScale)
        setFn(layer, pixelWidth, pixelHeight)
        return true
    }

    /// Updates the pixel size (and optionally backing scale) of the registered host `CAMetalLayer`.
    @discardableResult
    public func resizeHostMetalLayer(
        pixelWidth: Int32,
        pixelHeight: Int32,
        backingScale: Float? = nil
    ) -> Bool {
        lock.lock()
        if var cached = cachedHostSurface {
            if pixelWidth > 0 { cached.pixelWidth = pixelWidth }
            if pixelHeight > 0 { cached.pixelHeight = pixelHeight }
            if let backingScale, backingScale.isFinite, backingScale > 0 {
                cached.backingScale = backingScale
            }
            cachedHostSurface = cached
        }
        let resizeFn = hostLayerResize
        let scaleFn = hostLayerSetScale
        lock.unlock()
        if let backingScale, backingScale.isFinite, backingScale > 0 {
            scaleFn?(backingScale)
        }
        guard let resizeFn else { return false }
        resizeFn(pixelWidth, pixelHeight)
        return true
    }

    /// Clears the registered host `CAMetalLayer` when the game host view tears down.
    @discardableResult
    public func clearHostMetalLayer() -> Bool {
        lock.lock()
        cachedHostSurface = nil
        let clearFn = hostLayerClear
        lock.unlock()
        guard let clearFn else { return false }
        clearFn()
        return true
    }
}

/// Heap context handed to the engine as callback userdata; owns the off-lock dispatch queue.
private final class RumbleContext: @unchecked Sendable {
    private let queue = DispatchQueue(label: "metal360.rumble.dispatch")
    private let handler: @Sendable (UInt32, UInt16, UInt16) -> Void

    init(_ handler: @escaping @Sendable (UInt32, UInt16, UInt16) -> Void) {
        self.handler = handler
    }

    func deliver(_ user: UInt32, _ left: UInt16, _ right: UInt16) {
        queue.async { [handler] in handler(user, left, right) }
    }
}

/// Heap context handed to the engine as achievement callback userdata.
private final class AchievementContext: @unchecked Sendable {
    private let queue = DispatchQueue(label: "metal360.achievement.dispatch")
    private let handler: @Sendable (UInt32, UInt32, UInt32, String, String) -> Void

    init(_ handler: @escaping @Sendable (UInt32, UInt32, UInt32, String, String) -> Void) {
        self.handler = handler
    }

    func deliver(_ title: UInt32, _ id: UInt32, _ score: UInt32, _ name: String, _ detail: String) {
        queue.async { [handler] in handler(title, id, score, name, detail) }
    }
}
