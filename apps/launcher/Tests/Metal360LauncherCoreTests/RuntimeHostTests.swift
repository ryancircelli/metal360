// SPDX-License-Identifier: 0BSD

import Foundation
import Metal360LauncherCore
import UniformTypeIdentifiers
import XCTest

// MARK: - C-ABI fakes (no captures, so they convert to @convention(c) function pointers)

private let fakeABILock = NSLock()
nonisolated(unsafe) private var fakeTouchSetCalls: [EncodedTouchState] = []
nonisolated(unsafe) private var fakeTouchClearCalls = 0
nonisolated(unsafe) private var fakeConnectedCalls: [UInt8] = []
nonisolated(unsafe) private var fakeRunTitleArgv: [String] = []
nonisolated(unsafe) private var fakePendingRelaunchTarget: String?
nonisolated(unsafe) private var fakeLoadedDylibOrder: [String] = []
nonisolated(unsafe) private var fakeShutdownCalls = 0
nonisolated(unsafe) private var fakeWatchdogFired = 0
nonisolated(unsafe) private var fakeShutdownSignal: DispatchSemaphore?
nonisolated(unsafe) private var fakeIgnoreShutdown = false
nonisolated(unsafe) private var fakeShaderProgress: (UInt32, UInt32, UInt32, UInt32) = (0, 0, 0, 0)
nonisolated(unsafe) private var fakeGameRegistrarHistory: [UInt] = []
nonisolated(unsafe) private var fakePrecompileCalls: [(m360: String?, seed: String?, cache: String, titleID: UInt32)] = []
nonisolated(unsafe) private var fakePrecompileResult: Int32 = 0
nonisolated(unsafe) private var fakePrecompileBlocksUntilCancel = false
nonisolated(unsafe) private var fakePrecompileCancelSignal = DispatchSemaphore(value: 0)
nonisolated(unsafe) private var fakePrecompileCancelCalls = 0

/// Mirrors the engine's headless precompile ABI: publishes progress, then either returns `fakePrecompileResult` or blocks until
/// `rex_shader_precompile_cancel()` and returns `1` (progress saved).
private let fakePrecompile: Metal360RuntimeBridge.MetalPrecompileM360ShadersFunction = { m360, seed, cache, titleID in
    fakeABILock.lock()
    fakePrecompileCalls.append((m360.map { String(cString: $0) }, seed.map { String(cString: $0) }, cache.map { String(cString: $0) } ?? "", titleID))
    fakeShaderProgress = (0, 5888, 4468, 1)
    let blocks = fakePrecompileBlocksUntilCancel
    let result = fakePrecompileResult
    let signal = fakePrecompileCancelSignal
    fakeABILock.unlock()
    guard blocks else { return result }
    return signal.wait(timeout: .now() + 5) == .success ? 1 : -99
}

private let fakePrecompileCancel: Metal360RuntimeBridge.ShaderPrecompileCancelFunction = {
    fakeABILock.lock()
    fakePrecompileCancelCalls += 1
    let signal = fakePrecompileCancelSignal
    fakeABILock.unlock()
    signal.signal()
}

private let fakeSetGameRegistrar: Metal360RuntimeBridge.IOSSetGameRegistrarFunction = { fn in
    fakeABILock.lock()
    fakeGameRegistrarHistory.append(fn.map { UInt(bitPattern: $0) } ?? 0)
    fakeABILock.unlock()
}

private let fakeRequestShutdown: Metal360RuntimeBridge.IOSRequestShutdownFunction = {
    fakeABILock.lock()
    fakeShutdownCalls += 1
    let sem = fakeIgnoreShutdown ? nil : fakeShutdownSignal
    fakeABILock.unlock()
    sem?.signal()
}

private let fakeShaderProgressGet: Metal360RuntimeBridge.ShaderProgressGetFunction = { outPtr in
    guard let outPtr else { return }
    fakeABILock.lock()
    let snap = fakeShaderProgress
    fakeABILock.unlock()
    let typed = outPtr.assumingMemoryBound(to: UInt32.self)
    typed[0] = snap.0
    typed[1] = snap.1
    typed[2] = snap.2
    typed[3] = snap.3
}

private let fakeRunTitleWaitForShutdown: RexIOSRunTitleFunction = { _, _ in
    let sem = DispatchSemaphore(value: 0)
    fakeABILock.lock()
    fakeShutdownSignal = sem
    fakeABILock.unlock()
    _ = sem.wait(timeout: .now() + 2.0)
    return 0
}

private struct BlockingUntilShutdownLoader: GameModuleLoading {
    func loadEntry(dylibURL: URL, symbol: String) throws -> RexIOSRunTitleFunction {
        fakeABILock.lock()
        fakeLoadedDylibOrder.append(dylibURL.lastPathComponent)
        fakeABILock.unlock()
        return fakeRunTitleWaitForShutdown
    }
}

private let fakeTakePendingRelaunch: Metal360RuntimeBridge.IOSTakePendingRelaunchFunction = { outBuf, cap, outArgs, argsCap in
    fakeABILock.lock()
    let target = fakePendingRelaunchTarget
    fakePendingRelaunchTarget = nil
    fakeABILock.unlock()
    if let outArgs, argsCap > 0 {
        outArgs[0] = 0
    }
    guard let target, let outBuf, cap > 1 else { return 0 }
    let utf8 = Array(target.utf8)
    let count = min(utf8.count, cap - 1)
    for i in 0..<count {
        outBuf[i] = CChar(bitPattern: utf8[i])
    }
    outBuf[count] = 0
    return 1
}

private struct TrackingRelaunchLoader: GameModuleLoading {
    func loadModule(dylibURL: URL, symbol: String) throws -> LoadedGameModule {
        fakeABILock.lock()
        fakeLoadedDylibOrder.append(dylibURL.lastPathComponent)
        let idx = fakeLoadedDylibOrder.count
        fakeABILock.unlock()
        let regPtr = UnsafeMutableRawPointer(bitPattern: 0x1000 + idx * 0x10)
        return LoadedGameModule(entry: fakeRunTitleSuccess, registerGame: regPtr)
    }

    func loadEntry(dylibURL: URL, symbol: String) throws -> RexIOSRunTitleFunction {
        try loadModule(dylibURL: dylibURL, symbol: symbol).entry
    }
}

private let fakeTouchSet: Metal360RuntimeBridge.TouchSetFunction = { lx, ly, rx, ry, lt, rt, buttons, active in
    fakeABILock.lock()
    fakeTouchSetCalls.append(EncodedTouchState(
        leftX: lx, leftY: ly, rightX: rx, rightY: ry,
        leftTrigger: lt, rightTrigger: rt, buttons: buttons, active: active
    ))
    fakeABILock.unlock()
}

private let fakeTouchClear: Metal360RuntimeBridge.TouchClearFunction = {
    fakeABILock.lock()
    fakeTouchClearCalls += 1
    fakeABILock.unlock()
}

private let fakeTouchSetConnected: Metal360RuntimeBridge.TouchSetConnectedFunction = { active in
    fakeABILock.lock()
    fakeConnectedCalls.append(active)
    fakeABILock.unlock()
}

private let fakeRunTitle: RexIOSRunTitleFunction = { argc, argv in
    var args: [String] = []
    if let argv {
        for i in 0..<Int(argc) {
            if let p = argv[i] { args.append(String(cString: p)) }
        }
        precondition(argv[Int(argc)] == nil, "argv must be NULL-terminated")
    }
    fakeABILock.lock()
    fakeRunTitleArgv = args
    fakeABILock.unlock()
    return 7
}

nonisolated(unsafe) private var fakeBackgroundedCalls: [Bool] = []
nonisolated(unsafe) private var fakeBlockedTitleGate = DispatchSemaphore(value: 0)
/// Capture and pause calls in the order the engine saw them.
nonisolated(unsafe) private var fakeLifecycleOrder: [String] = []
private let fakeSetBackgrounded: Metal360RuntimeBridge.IOSSetBackgroundedFunction = { flag in
    fakeABILock.withLock { fakeBackgroundedCalls.append(flag); fakeLifecycleOrder.append("backgrounded:\(flag)") }
}
private let fakeSavepointAvailable: Metal360RuntimeBridge.SavepointIsAvailableFunction = { 1 }
private let fakeSavepointCapture: Metal360RuntimeBridge.SavepointCaptureFunction = { path, _, _ in
    // Like the engine: a capture after the pause is refused with -5.
    let refused = fakeABILock.withLock { () -> Bool in
        fakeLifecycleOrder.append("capture")
        return fakeBackgroundedCalls.last == true
    }
    guard !refused, let path else { return -5 }
    return FileManager.default.createFile(atPath: String(cString: path), contents: Data("REXSP".utf8)) ? 0 : -1
}
private let fakeRunTitleBlocked: RexIOSRunTitleFunction = { _, _ in
    fakeBlockedTitleGate.wait()
    return 0
}

private struct BlockedTitleLoader: GameModuleLoading {
    func loadEntry(dylibURL: URL, symbol: String) throws -> RexIOSRunTitleFunction { fakeRunTitleBlocked }
}

private final class FakeResolver: RuntimeSymbolResolving, @unchecked Sendable {
    var symbols: [String: UnsafeMutableRawPointer] = [:]
    var openedPaths: [String] = []
    var symbolsAfterOpen: [String: UnsafeMutableRawPointer] = [:]

    func openLibrary(atPath path: String) -> Bool {
        openedPaths.append(path)
        symbols.merge(symbolsAfterOpen) { _, new in new }
        return true
    }

    func resolve(_ symbol: String) -> UnsafeMutableRawPointer? { symbols[symbol] }

    static func touchABI() -> [String: UnsafeMutableRawPointer] {
        [
            Metal360RuntimeSymbol.touchInputSet: unsafeBitCast(fakeTouchSet, to: UnsafeMutableRawPointer.self),
            Metal360RuntimeSymbol.touchInputClear: unsafeBitCast(fakeTouchClear, to: UnsafeMutableRawPointer.self),
            Metal360RuntimeSymbol.touchInputSetConnected: unsafeBitCast(fakeTouchSetConnected, to: UnsafeMutableRawPointer.self),
        ]
    }
}

private let fakeRunTitleSuccess: RexIOSRunTitleFunction = { _, _ in 0 }

private struct SuccessGameModuleLoader: GameModuleLoading {
    func loadEntry(dylibURL: URL, symbol: String) throws -> RexIOSRunTitleFunction {
        fakeRunTitleSuccess
    }
}

private struct FakeGameModuleLoader: GameModuleLoading {
    func loadEntry(dylibURL: URL, symbol: String) throws -> RexIOSRunTitleFunction {
        guard symbol == Metal360RuntimeSymbol.iosRunTitle else {
            throw IOSGameSessionError.entrySymbolMissing(symbol: symbol, path: dylibURL.path)
        }
        return fakeRunTitle
    }
}

private struct FailingLoader: GameModuleLoading {
    func loadEntry(dylibURL: URL, symbol: String) throws -> RexIOSRunTitleFunction {
        XCTFail("loader must not be called when assets are missing")
        throw IOSGameSessionError.dylibLoadFailed(path: dylibURL.path, reason: "unexpected")
    }
}

final class RuntimeHostTests: XCTestCase {
    private var tempRoot: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        tempRoot = fm.temporaryDirectory.appendingPathComponent("metal360-host-tests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        fakeABILock.lock()
        fakeTouchSetCalls = []
        fakeTouchClearCalls = 0
        fakeConnectedCalls = []
        fakeRunTitleArgv = []
        fakePendingRelaunchTarget = nil
        fakeLoadedDylibOrder = []
        fakeShutdownCalls = 0
        fakeWatchdogFired = 0
        fakeShutdownSignal = nil
        fakeIgnoreShutdown = false
        fakeShaderProgress = (0, 0, 0, 0)
        fakeGameRegistrarHistory = []
        fakePrecompileCalls = []
        fakePrecompileResult = 0
        fakePrecompileBlocksUntilCancel = false
        fakePrecompileCancelSignal = DispatchSemaphore(value: 0)
        fakePrecompileCancelCalls = 0
        fakeABILock.unlock()
    }

    override func tearDownWithError() throws {
        if let tempRoot { try? fm.removeItem(at: tempRoot) }
    }

    // MARK: Helpers

    private func write(_ text: String, to url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func read(_ url: URL) throws -> String {
        String(decoding: try Data(contentsOf: url), as: UTF8.self)
    }

    /// Builds a fake `.app` + Documents layout containing one embedded `nfsmw` module.
    private func makeLayout(marker: String? = "GAME.DAT", titleId: String = "454107D9") throws -> Metal360IOSLayout {
        let layout = Metal360IOSLayout(
            appBundleURL: tempRoot.appendingPathComponent("Metal360Launcher.app", isDirectory: true),
            documentsURL: tempRoot.appendingPathComponent("Documents", isDirectory: true)
        )
        let manifest = IOSGameModuleManifest(
            id: "nfsmw",
            titleId: titleId,
            displayName: "Need for Speed: Most Wanted",
            dylibName: "libgame_nfsmw.dylib",
            version: "1.0.0",
            requiredAssetMarker: marker
        )
        let manifestURL = layout.gameModulesURL.appendingPathComponent("nfsmw/GameModule.json")
        try fm.createDirectory(at: manifestURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(manifest).write(to: manifestURL)
        try write("stub", to: layout.frameworksURL.appendingPathComponent("libgame_nfsmw.dylib"))
        return layout
    }

    private func addModule(
        to layout: Metal360IOSLayout,
        id: String,
        titleId: String,
        displayName: String,
        dylibName: String,
        requiredAssetMarker: String? = "default.xex",
        launchModules: [String: String]? = nil
    ) throws {
        let manifest = IOSGameModuleManifest(
            id: id,
            titleId: titleId,
            displayName: displayName,
            dylibName: dylibName,
            version: "1.0.0",
            requiredAssetMarker: requiredAssetMarker,
            launchModules: launchModules
        )
        let manifestURL = layout.gameModulesURL.appendingPathComponent("\(id)/GameModule.json")
        try fm.createDirectory(at: manifestURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(manifest).write(to: manifestURL)
        try write("stub", to: layout.frameworksURL.appendingPathComponent(dylibName))
        if let launchModules {
            for companion in launchModules.values {
                let compURL = layout.frameworksURL.appendingPathComponent(companion)
                if !fm.fileExists(atPath: compURL.path) {
                    try write("stub", to: compURL)
                }
            }
        }
    }

    private func scan(_ layout: Metal360IOSLayout) -> [GameEntry] {
        LauncherLibraryScanner().scanIOSModules(
            modulesDirectory: layout.gameModulesURL,
            frameworksDirectory: layout.frameworksURL,
            documentsDirectory: layout.documentsURL,
            bundledDataDirectory: layout.bundledDataRootURL
        )
    }

    // MARK: RuntimeBridge

    func testRuntimeBridgeIsGracefulNoOpWithoutEngine() {
        let bridge = Metal360RuntimeBridge(resolver: FakeResolver())
        XCTAssertFalse(bridge.isEngineAvailable)
        XCTAssertFalse(bridge.bind(candidateLibraries: [tempRoot.appendingPathComponent("missing/librexbase.dylib")]))
        XCTAssertFalse(bridge.setTouchState(VirtualGamepadSnapshot(leftX: 1, buttons: .a)))
        XCTAssertFalse(bridge.clearTouchState())
        XCTAssertFalse(bridge.setTouchConnected(true))
        XCTAssertNil(bridge.lastSentState)
        XCTAssertEqual(bridge.forwardedCallCount, 0)
    }

    func testRuntimeBridgeWithRealDlsymIsNoOpInTestProcess() {
        // No librexbase in the test process: the default dlsym resolver must not crash or bind.
        let bridge = Metal360RuntimeBridge()
        XCTAssertFalse(bridge.bind(candidateLibraries: []))
        XCTAssertFalse(bridge.setTouchState(VirtualGamepadSnapshot()))
    }

    func testRuntimeBridgeDrivesTouchCABI() throws {
        let resolver = FakeResolver()
        resolver.symbols = FakeResolver.touchABI()
        let bridge = Metal360RuntimeBridge(resolver: resolver)
        XCTAssertTrue(bridge.bind(candidateLibraries: []))
        XCTAssertTrue(bridge.isEngineAvailable)

        let snapshot = VirtualGamepadSnapshot(
            leftX: 0.5, leftY: -0.25, rightX: 1, rightY: 0,
            leftTrigger: 0, rightTrigger: 1, buttons: [.a, .start, .dpadUp]
        )
        XCTAssertTrue(bridge.setTouchState(snapshot))
        XCTAssertTrue(bridge.setTouchConnected(false))
        XCTAssertTrue(bridge.clearTouchState())

        fakeABILock.lock(); defer { fakeABILock.unlock() }
        XCTAssertEqual(fakeTouchSetCalls.count, 1)
        let sent = try XCTUnwrap(fakeTouchSetCalls.first)
        XCTAssertEqual(sent.leftX, 0.5)
        XCTAssertEqual(sent.leftY, -0.25)
        XCTAssertEqual(sent.rightTrigger, 1)
        XCTAssertEqual(sent.buttons, 0x1000 | 0x0010 | 0x0001) // XInput A | START | DPAD_UP
        XCTAssertEqual(sent.active, 1)
        XCTAssertEqual(fakeConnectedCalls, [0])
        XCTAssertEqual(fakeTouchClearCalls, 1)
        XCTAssertEqual(bridge.lastSentState, .inactive)
        XCTAssertEqual(bridge.forwardedCallCount, 2)
    }

    func testRuntimeBridgeOpensCandidateLibraryWhenSymbolsNotResident() throws {
        let lib = tempRoot.appendingPathComponent("Frameworks/librexbase.dylib")
        try write("stub", to: lib)
        let resolver = FakeResolver()
        resolver.symbolsAfterOpen = FakeResolver.touchABI()
        let bridge = Metal360RuntimeBridge(resolver: resolver)
        XCTAssertTrue(bridge.bind(candidateLibraries: [tempRoot.appendingPathComponent("nope.dylib"), lib]))
        XCTAssertEqual(resolver.openedPaths, [lib.path])
    }

    func testTouchEncodingClampsAxesTriggersAndMasksButtons() {
        let encoded = Metal360RuntimeBridge.encode(
            VirtualGamepadSnapshot(
                leftX: 3, leftY: -9, rightX: .nan, rightY: 0.3,
                leftTrigger: -1, rightTrigger: 4,
                buttons: VirtualGamepadSnapshot.Buttons(rawValue: 0x1_F00F)
            ),
            active: false
        )
        XCTAssertEqual(encoded.leftX, 1)
        XCTAssertEqual(encoded.leftY, -1)
        XCTAssertEqual(encoded.rightX, 0)
        XCTAssertEqual(encoded.rightY, 0.3)
        XCTAssertEqual(encoded.leftTrigger, 0)
        XCTAssertEqual(encoded.rightTrigger, 1)
        XCTAssertEqual(encoded.buttons, 0xF00F)
        XCTAssertEqual(encoded.active, 0)
    }

    // MARK: SeedSupport

    func testSeedSupportFirstLaunchCopiesMissingAndNeverOverwritesProgress() throws {
        let seedRoot = tempRoot.appendingPathComponent("SeedSupport")
        let supportRoot = tempRoot.appendingPathComponent("Documents/Metal360/Saves")
        try write("career-41", to: seedRoot.appendingPathComponent("nfsmw/content/profile.sav"))
        try write("seed-other", to: seedRoot.appendingPathComponent("arena/save.bin"))
        try write("device-progress-77", to: supportRoot.appendingPathComponent("arena/save.bin"))

        let installer = SeedSupportInstaller()
        let first = try installer.installMissingSupport(seedRoot: seedRoot, supportRoot: supportRoot)
        XCTAssertEqual(first.installed, ["nfsmw"])
        XCTAssertEqual(first.skipped, ["arena"])
        XCTAssertEqual(try read(supportRoot.appendingPathComponent("nfsmw/content/profile.sav")), "career-41")
        XCTAssertEqual(try read(supportRoot.appendingPathComponent("arena/save.bin")), "device-progress-77")
        XCTAssertTrue(fm.fileExists(atPath: supportRoot.appendingPathComponent("nfsmw/\(SeedSupportInstaller.markerFileName)").path))

        // Later iPhone progress survives every subsequent launch.
        try write("career-55", to: supportRoot.appendingPathComponent("nfsmw/content/profile.sav"))
        let second = try installer.installMissingSupport(seedRoot: seedRoot, supportRoot: supportRoot)
        XCTAssertEqual(second.installed, [])
        XCTAssertEqual(second.skipped, ["arena", "nfsmw"])
        XCTAssertEqual(try read(supportRoot.appendingPathComponent("nfsmw/content/profile.sav")), "career-55")

        // No leftover staging folders.
        let leftovers = try fm.contentsOfDirectory(atPath: supportRoot.path).filter { $0.contains("seeding") }
        XCTAssertEqual(leftovers, [])
    }

    func testSeedSupportFillsEmptyPlaceholderAndToleratesMissingSeedRoot() throws {
        let seedRoot = tempRoot.appendingPathComponent("SeedSupport")
        let supportRoot = tempRoot.appendingPathComponent("Support")
        let installer = SeedSupportInstaller()
        XCTAssertEqual(try installer.installMissingSupport(seedRoot: seedRoot, supportRoot: supportRoot), .init())

        try write("seed", to: seedRoot.appendingPathComponent("nfsmw/a.sav"))
        try fm.createDirectory(at: supportRoot.appendingPathComponent("nfsmw"), withIntermediateDirectories: true)
        try write("", to: supportRoot.appendingPathComponent("nfsmw/.DS_Store"))
        let report = try installer.installMissingSupport(seedRoot: seedRoot, supportRoot: supportRoot)
        XCTAssertEqual(report.installed, ["nfsmw"])
        XCTAssertEqual(try read(supportRoot.appendingPathComponent("nfsmw/a.sav")), "seed")
    }

    func testBootstrapCreatesFoldersAndSeedsSupportAndShaderCache() throws {
        let layout = try makeLayout()
        try write("career", to: layout.seedSupportRootURL.appendingPathComponent("454107D9/profile.sav"))
        try write("shader", to: layout.shaderPrebuildURL(for: "nfsmw").appendingPathComponent("metal/cache.bin"))

        let result = Metal360IOSBootstrap.prepare(layout: layout)
        XCTAssertEqual(result.seededSupport, ["454107D9"])
        XCTAssertEqual(result.seededShaderCaches, ["nfsmw"])
        XCTAssertTrue(fm.fileExists(atPath: layout.assetsURL(for: "454107D9").path))
        XCTAssertTrue(fm.fileExists(atPath: layout.savepointsURL(for: "nfsmw").path))
        XCTAssertEqual(try read(layout.supportURL(for: "454107D9").appendingPathComponent("profile.sav")), "career")
        XCTAssertEqual(try read(layout.supportURL(for: "454107D9").appendingPathComponent("cache/metal/cache.bin")), "shader")

        let again = Metal360IOSBootstrap.prepare(layout: layout)
        XCTAssertEqual(again.seededSupport, [])
        XCTAssertEqual(again.seededShaderCaches, [])
    }

    // MARK: Scanner / planner

    func testScannerPrefersDocumentsM360ThenFallsBackToBundledData() throws {
        let layout = try makeLayout()
        // Empty Documents/Assets/<id> placeholder (created by bootstrap) must not shadow bundled data.
        try fm.createDirectory(at: layout.assetsURL(for: "nfsmw"), withIntermediateDirectories: true)
        var game = try XCTUnwrap(scan(layout).first)
        XCTAssertFalse(game.source.isReadyToLaunch)

        try write("x", to: layout.bundledDataURL(for: "nfsmw").appendingPathComponent("GAME.DAT"))
        game = try XCTUnwrap(scan(layout).first)
        guard case .iOSModule(_, _, let bundledURL, true) = game.source else { return XCTFail("expected ready module") }
        XCTAssertEqual(bundledURL?.standardizedFileURL, layout.bundledDataURL(for: "nfsmw").standardizedFileURL)

        let docsM360 = layout.assetsRootURL.appendingPathComponent("nfsmw.m360")
        try writeSyntheticM360(
            to: docsM360,
            gameID: "nfsmw",
            titleID: "454107D9",
            displayName: "Need for Speed: Most Wanted",
            entries: [("game", "default.xex", Data("XEX2".utf8))]
        )
        game = try XCTUnwrap(scan(layout).first)
        guard case .iOSModule(_, _, let docsURL, true) = game.source else { return XCTFail("expected ready module") }
        XCTAssertEqual(docsURL?.standardizedFileURL, docsM360.standardizedFileURL)
    }

    // MARK: Standalone (single-game) mode

    func testStandaloneTitleIDParsesInfoPlistValue() {
        XCTAssertEqual(StandaloneMode.titleID(rawValue: "454107d9"), "454107D9")
        XCTAssertEqual(StandaloneMode.titleID(rawValue: "454107D9 [Most Wanted]"), "454107D9")
        XCTAssertNil(StandaloneMode.titleID(rawValue: "not-a-title"))
        XCTAssertNil(StandaloneMode.titleID(rawValue: nil))
        // The multi-game launcher's bundle (and this test bundle) carries no such key.
        XCTAssertNil(StandaloneMode.titleID(bundle: Bundle(for: RuntimeHostTests.self)))
    }

    func testEmbeddedGameDataM360ResolvesAsBundledSourceAndDocumentsWin() throws {
        let layout = try makeLayout(marker: nil, titleId: "454107D9")
        func resolve() -> (url: URL?, source: IOSAssetSource) {
            IOSAssetResolver.resolve(
                gameID: "nfsmw", titleID: "454107D9", requiredMarker: nil,
                documentsAssetsURL: layout.assetsURL(for: "454107D9"), documentsDirectory: layout.documentsURL,
                bundledAssetsURL: nil, gameDataDirectory: layout.gameDataURL, bookmarksDirectory: layout.bookmarksRootURL
            )
        }
        XCTAssertEqual(resolve().source, .missing)

        let embedded = layout.gameDataURL.appendingPathComponent("454107D9.m360")
        try writeSyntheticM360(to: embedded, gameID: "nfsmw", titleID: "454107D9", displayName: "NFSMW",
                               entries: [("game", "default.xex", Data("XEX2".utf8))])
        XCTAssertEqual(resolve().url?.standardizedFileURL, embedded.standardizedFileURL)
        XCTAssertEqual(resolve().source, .bundled)

        // A `<TITLE_ID> [name].m360` name is found by header too; an import in Documents takes priority.
        let imported = layout.assetsRootURL.appendingPathComponent("454107D9.m360")
        try writeSyntheticM360(to: imported, gameID: "nfsmw", titleID: "454107D9", displayName: "NFSMW",
                               entries: [("game", "default.xex", Data("XEX2".utf8))])
        XCTAssertEqual(resolve().url?.standardizedFileURL, imported.standardizedFileURL)
        XCTAssertEqual(resolve().source, .documents)
    }

    func testStandaloneAutoLaunchDecision() throws {
        let layout = try makeLayout()
        let missing = try XCTUnwrap(scan(layout).first)
        try write("x", to: layout.bundledDataURL(for: "nfsmw").appendingPathComponent("GAME.DAT"))
        let ready = try XCTUnwrap(scan(layout).first)

        func decide(_ id: String?, _ game: GameEntry?, launched: Bool = false, hosted: Bool = false) -> Bool {
            StandaloneMode.shouldAutoLaunch(standaloneTitleID: id, game: game, alreadyAutoLaunched: launched, hostPresented: hosted)
        }
        XCTAssertTrue(decide("454107D9", ready))
        XCTAssertFalse(decide("454107D9", missing), "thin standalone app without a .m360 shows the Home screen")
        XCTAssertFalse(decide("454107D9", ready, launched: true), "after returning to the menu, stay on Home")
        XCTAssertFalse(decide("454107D9", ready, hosted: true))
        XCTAssertFalse(decide("415608C3", ready), "another title is never auto-launched")
        XCTAssertFalse(decide(nil, ready), "the multi-game launcher never auto-launches")
        XCTAssertFalse(decide("454107D9", nil))
    }

    func testScannerMergesImportedAndEngineSavepoints() throws {
        let layout = try makeLayout()
        try write("a", to: layout.savepointsURL(for: "nfsmw").appendingPathComponent("imported.rexsp"))
        try write("b", to: layout.supportURL(for: "454107D9").appendingPathComponent("savepoints/engine.rexsp"))
        let game = try XCTUnwrap(scan(layout).first)
        XCTAssertEqual(Set(game.saveStates.map(\.name)), ["imported", "engine"])
    }

    func testScannerIncludesQuickSaveFolderAndPlannerPassesLoadSavepointArg() throws {
        let layout = try makeLayout()
        try write("x", to: layout.bundledDataURL(for: "nfsmw").appendingPathComponent("GAME.DAT"))
        let quick = SavepointStore(supportRoot: layout.supportRootURL).url(titleKey: "454107D9", slot: "quick")
        try write("q", to: quick)
        let game = try XCTUnwrap(scan(layout).first)
        XCTAssertEqual(game.saveStates.map(\.name), ["quick"])
        let plain = try IOSGameLaunchPlanner(layout: layout).plan(for: game)
        XCTAssertFalse(plain.arguments.contains { $0.hasPrefix("--kernel.load_savepoint") })
        let plan = try IOSGameLaunchPlanner(layout: layout).plan(for: game, loadSavepointURL: quick)
        XCTAssertTrue(plan.arguments.contains("--kernel.load_savepoint=\(quick.path)"))
    }

    func testLaunchPlannerBuildsRexArgvAndEnvironment() throws {
        let layout = try makeLayout()
        try write("x", to: layout.bundledDataURL(for: "nfsmw").appendingPathComponent("GAME.DAT"))
        try fm.createDirectory(at: layout.shaderPrebuildURL(for: "nfsmw"), withIntermediateDirectories: true)
        let game = try XCTUnwrap(scan(layout).first)
        let save = SaveStateEntry(
            gameID: "nfsmw", titleKey: "454107D9", name: "career",
            fileURL: layout.savepointsURL(for: "nfsmw").appendingPathComponent("career.rexsp"),
            sizeBytes: 1, modifiedAt: Date()
        )

        let plan = try IOSGameLaunchPlanner(layout: layout).plan(for: game, saveState: save)
        XCTAssertTrue(plan.isReady)
        XCTAssertNil(plan.missingAssetsMessage)
        XCTAssertEqual(plan.assetSource, .bundled)
        XCTAssertEqual(plan.entrySymbol, "rex_ios_run_title")
        XCTAssertEqual(plan.arguments, [
            "nfsmw",
            "--game_data_root=\(layout.bundledDataURL(for: "nfsmw").path)",
            "--user_data_root=\(layout.supportURL(for: "454107D9").path)",
            "--cache_root=\(layout.supportURL(for: "454107D9").appendingPathComponent("cache", isDirectory: true).path)",
            "--gpu.driver=metal",
        ])
        XCTAssertEqual(plan.environment["REX_KERNEL_LOAD_SAVEPOINT"], save.fileURL.path)
        XCTAssertEqual(plan.environment["METAL360_IOS_SUPPORT_DIR"], layout.supportURL(for: "454107D9").path)
        XCTAssertEqual(plan.environment["METAL360_IOS_ASSET_SOURCE"], "bundled")
        XCTAssertEqual(plan.environment["METAL360_IOS_SHADER_PREBUILD_DIR"], layout.shaderPrebuildURL(for: "nfsmw").path)
        XCTAssertEqual(plan.environment["METAL360_NO_DIALOG"], "1")
    }

    func testLaunchPlannerHonorsManifestOverridesAndShowFPS() throws {
        let layout = try makeLayout(marker: nil)
        let manifest = IOSGameModuleManifest(
            id: "nfsmw", titleId: "454107D9", displayName: "Street Racer",
            dylibName: "libgame_nfsmw.dylib", entrySymbol: "custom_entry",
            extraArguments: ["--gpu.driver=null", "--log.level=info"], runOnMainThread: true
        )
        try JSONEncoder().encode(manifest).write(to: layout.gameModulesURL.appendingPathComponent("nfsmw/GameModule.json"))
        let m360 = layout.assetsRootURL.appendingPathComponent("nfsmw.m360")
        try writeSyntheticM360(
            to: m360,
            gameID: "nfsmw",
            titleID: "454107D9",
            displayName: "Street Racer",
            entries: [("game", "default.xex", Data("XEX2".utf8))]
        )
        var settings = LauncherSettings()
        settings.video.showFPS = true
        let plan = try IOSGameLaunchPlanner(layout: layout).plan(for: try XCTUnwrap(scan(layout).first), settings: settings)
        XCTAssertEqual(plan.entrySymbol, "custom_entry")
        XCTAssertTrue(plan.runOnMainThread)
        XCTAssertEqual(plan.assetSource, .documents)
        XCTAssertEqual(plan.environment["REX_CVAR_UI_SHOW_FPS"], "true")
        XCTAssertEqual(plan.environment["REX_UI_SHOW_FPS"], "true")
        XCTAssertTrue(plan.arguments.contains("--ui.show_fps=true"))
        XCTAssertEqual(Array(plan.arguments.suffix(2)), ["--gpu.driver=null", "--log.level=info"])
        XCTAssertFalse(plan.arguments.contains("--gpu.driver=metal"))
    }

    // MARK: Session controller

    @MainActor
    func testSessionControllerRunsEmbeddedEntryWithArgvOnTitleThread() async throws {
        let layout = try makeLayout()
        try writeSyntheticM360(
            to: layout.assetsRootURL.appendingPathComponent("nfsmw.m360"),
            gameID: "nfsmw",
            titleID: "454107D9",
            displayName: "Need for Speed: Most Wanted",
            entries: [("game", "default.xex", Data("XEX2".utf8))]
        )
        let plan = try IOSGameLaunchPlanner(layout: layout).plan(for: try XCTUnwrap(scan(layout).first))

        let resolver = FakeResolver()
        resolver.symbols = FakeResolver.touchABI()
        let bridge = Metal360RuntimeBridge(resolver: resolver)
        let session = IOSGameSessionController(
            bridge: bridge,
            loader: FakeGameModuleLoader(),
            startupFailureWindow: 0
        )
        try session.start(plan)
        XCTAssertTrue(bridge.isEngineAvailable, "touch ABI binds once the game module is loaded")
        XCTAssertThrowsError(try session.start(plan)) { error in
            XCTAssertEqual(error as? IOSGameSessionError, .sessionAlreadyActive)
        }

        for _ in 0..<200 where session.isRunning {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(session.state, .finished(gameID: "nfsmw", exitCode: 7))
        let (argv, clears) = fakeABILock.withLock { (fakeRunTitleArgv, fakeTouchClearCalls) }
        XCTAssertEqual(argv, plan.arguments)
        XCTAssertEqual(clears, 1, "touch state is cleared when the title exits")
        XCTAssertTrue(fm.fileExists(atPath: plan.supportURL.path))

        // One title per process.
        session.dismiss()
        XCTAssertEqual(session.state, .idle)
        XCTAssertThrowsError(try session.start(plan)) { error in
            XCTAssertEqual(error as? IOSGameSessionError, .titleAlreadyRanThisProcess)
        }
    }

    @MainActor
    func testBackgroundPauseFollowsAppLifecycleAndClearsBeforeExit() async throws {
        let layout = try makeLayout()
        try writeSyntheticM360(
            to: layout.assetsRootURL.appendingPathComponent("nfsmw.m360"),
            gameID: "nfsmw",
            titleID: "454107D9",
            displayName: "Need for Speed: Most Wanted",
            entries: [("game", "default.xex", Data("XEX2".utf8))]
        )
        let plan = try IOSGameLaunchPlanner(layout: layout).plan(for: try XCTUnwrap(scan(layout).first))

        func makeSession(withHook: Bool) -> IOSGameSessionController {
            let resolver = FakeResolver()
            resolver.symbols = FakeResolver.touchABI()
            if withHook {
                resolver.symbols[Metal360RuntimeSymbol.iosSetBackgrounded] =
                    unsafeBitCast(fakeSetBackgrounded, to: UnsafeMutableRawPointer.self)
            }
            return IOSGameSessionController(
                bridge: Metal360RuntimeBridge(resolver: resolver), loader: BlockedTitleLoader(),
                diagnostics: nil, startupFailureWindow: 0)
        }
        func calls() -> [Bool] { fakeABILock.withLock { fakeBackgroundedCalls } }
        fakeABILock.withLock { fakeBackgroundedCalls = [] }
        fakeBlockedTitleGate = DispatchSemaphore(value: 0)

        // Not running: nothing to pause.
        let idle = makeSession(withHook: true)
        idle.handleLifecycle(.didEnterBackground)
        XCTAssertFalse(idle.isBackgroundPauseActive)

        // An engine without the hook: the lifecycle events are a harmless no-op.
        let legacy = makeSession(withHook: false)
        try legacy.start(plan)
        XCTAssertFalse(legacy.bridge.hasBackgroundedHook)
        legacy.handleLifecycle(.willResignActive)
        XCTAssertFalse(legacy.isBackgroundPauseActive)
        fakeBlockedTitleGate.signal()
        for _ in 0..<200 where legacy.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(calls().isEmpty)

        // With the hook: pause once per background stretch, resume on active, and never exit still paused.
        fakeBlockedTitleGate = DispatchSemaphore(value: 0)
        let session = makeSession(withHook: true)
        try session.start(plan)
        XCTAssertTrue(session.bridge.hasBackgroundedHook)
        session.handleLifecycle(.willResignActive)
        session.handleLifecycle(.didEnterBackground)
        XCTAssertEqual(calls(), [true], "resign + background sends a single pause")
        session.handleLifecycle(.didBecomeActive)
        session.handleLifecycle(.didBecomeActive)
        XCTAssertEqual(calls(), [true, false])
        session.handleLifecycle(.didEnterBackground)
        XCTAssertTrue(session.isBackgroundPauseActive)
        fakeBlockedTitleGate.signal()
        for _ in 0..<200 where session.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(calls(), [true, false, true, false], "the title never ends while the engine is paused")
        XCTAssertFalse(session.isBackgroundPauseActive)
    }

    @MainActor
    func testQuickResumeCaptureRunsBeforeEnginePause() async throws {
        let layout = try makeLayout()
        try writeSyntheticM360(
            to: layout.assetsRootURL.appendingPathComponent("nfsmw.m360"),
            gameID: "nfsmw",
            titleID: "454107D9",
            displayName: "Need for Speed: Most Wanted",
            entries: [("game", "default.xex", Data("XEX2".utf8))]
        )
        let plan = try IOSGameLaunchPlanner(layout: layout).plan(for: try XCTUnwrap(scan(layout).first))
        let resolver = FakeResolver()
        resolver.symbols = FakeResolver.touchABI()
        resolver.symbols[Metal360RuntimeSymbol.iosSetBackgrounded] = unsafeBitCast(fakeSetBackgrounded, to: UnsafeMutableRawPointer.self)
        resolver.symbols[Metal360RuntimeSymbol.savepointIsAvailable] = unsafeBitCast(fakeSavepointAvailable, to: UnsafeMutableRawPointer.self)
        resolver.symbols[Metal360RuntimeSymbol.savepointCapture] = unsafeBitCast(fakeSavepointCapture, to: UnsafeMutableRawPointer.self)
        fakeABILock.withLock { fakeBackgroundedCalls = []; fakeLifecycleOrder = [] }
        fakeBlockedTitleGate = DispatchSemaphore(value: 0)
        func order() -> [String] { fakeABILock.withLock { fakeLifecycleOrder } }

        let session = IOSGameSessionController(
            bridge: Metal360RuntimeBridge(resolver: resolver), loader: BlockedTitleLoader(),
            diagnostics: nil, startupFailureWindow: 0)
        try session.start(plan)
        XCTAssertTrue(session.bridge.isSavepointCaptureAvailable)

        // Quick Resume on: capture first, then pause right after it returns (resign + background is one capture).
        session.handleLifecycle(.willResignActive)
        session.handleLifecycle(.didEnterBackground)
        XCTAssertFalse(session.isBackgroundPauseActive, "the engine keeps running until the capture returns")
        for _ in 0..<300 where !session.isBackgroundPauseActive { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(order(), ["capture", "backgrounded:true"])

        // Quick Resume off: the pause is immediate and nothing is captured.
        session.handleLifecycle(.didBecomeActive)
        session.isQuickResumeEnabled = { false }
        session.handleLifecycle(.willResignActive)
        XCTAssertTrue(session.isBackgroundPauseActive)
        XCTAssertEqual(order(), ["capture", "backgrounded:true", "backgrounded:false", "backgrounded:true"])

        session.handleLifecycle(.didBecomeActive)
        fakeBlockedTitleGate.signal()
        for _ in 0..<200 where session.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
    }

    @MainActor
    func testSessionControllerShowsAssetsBannerWithoutLoadingModule() throws {
        let layout = try makeLayout()
        let plan = try IOSGameLaunchPlanner(layout: layout).plan(for: try XCTUnwrap(scan(layout).first))
        XCTAssertFalse(plan.isReady)
        XCTAssertFalse(plan.arguments.contains { $0.hasPrefix("--game_data_root") })

        let session = IOSGameSessionController(bridge: Metal360RuntimeBridge(resolver: FakeResolver()), loader: FailingLoader())
        try session.start(plan)
        guard case .needsAssets(let message) = session.state else { return XCTFail("expected needsAssets") }
        XCTAssertTrue(message.contains("Metal360"))
        XCTAssertEqual(session.activePlan, plan)
    }

    // MARK: Files importer (.m360-only + automatic title_id routing)

    func testDocumentImporterRoutesSavesAndRejectsISOAndFolders() throws {
        let layout = try makeLayout()
        let importer = Metal360DocumentImporter(layout: layout)
        let picked = tempRoot.appendingPathComponent("Picked")
        try write("dat", to: picked.appendingPathComponent("NFSMW/GAME.DAT"))
        try write("iso", to: picked.appendingPathComponent("nfsmw.iso"))
        try write("snap", to: picked.appendingPathComponent("Career.rexsp"))
        try write("{\"scene\":\"Rosewood\"}", to: picked.appendingPathComponent("Career.json"))
        try write("nope", to: picked.appendingPathComponent("notes.txt"))

        // Folders and .iso files are rejected on iOS (.m360-only launcher).
        XCTAssertThrowsError(try importer.importItem(at: picked.appendingPathComponent("NFSMW"), context: .games(gameID: "nfsmw"))) { error in
            XCTAssertEqual(error as? Metal360ImportError, .unsupportedItem("NFSMW"))
        }
        XCTAssertThrowsError(try importer.importItem(at: picked.appendingPathComponent("nfsmw.iso"), context: .games(gameID: "nfsmw"))) { error in
            XCTAssertEqual(error as? Metal360ImportError, .unsupportedItem("nfsmw.iso"))
        }
        XCTAssertThrowsError(try importer.importIncomingOpenURL(picked.appendingPathComponent("nfsmw.iso"), fallbackGameID: "nfsmw")) { error in
            XCTAssertEqual(error as? Metal360ImportError, .unsupportedItem("nfsmw.iso"))
        }

        // .rexsp saves still import cleanly with sidecar metadata.
        let save1 = try importer.importItem(at: picked.appendingPathComponent("Career.rexsp"), context: .games(gameID: "nfsmw"))
        let save2 = try importer.importItem(at: picked.appendingPathComponent("Career.rexsp"), context: .saveStates(gameID: "nfsmw", titleKey: "454107D9"))
        XCTAssertEqual(save1.destination.lastPathComponent, "Career.rexsp")
        XCTAssertEqual(save2.destination.lastPathComponent, "Career (2).rexsp")
        XCTAssertTrue(fm.fileExists(atPath: layout.savepointsURL(for: "nfsmw").appendingPathComponent("Career.json").path))

        XCTAssertThrowsError(try importer.importItem(at: picked.appendingPathComponent("notes.txt"), context: .games(gameID: "nfsmw"))) { error in
            XCTAssertEqual(error as? Metal360ImportError, .unsupportedItem("notes.txt"))
        }
        XCTAssertThrowsError(try importer.importItem(at: picked.appendingPathComponent("Career.rexsp"), context: .games(gameID: nil))) { error in
            XCTAssertEqual(error as? Metal360ImportError, .noTargetGame("Career.rexsp"))
        }
    }

    func testAutomaticTitleIDRoutingForBO2MultiModuleNFSMWAndUnknownRejection() throws {
        let layout = try makeLayout(marker: "default.xex", titleId: "454107D9")
        try addModule(
            to: layout,
            id: "bo2mp",
            titleId: "415608C3",
            displayName: "Call of Duty: Black Ops II — Zombies & MP",
            dylibName: "libgame_bo2mp.dylib",
            requiredAssetMarker: "default_mp.xex"
        )
        try addModule(
            to: layout,
            id: "bo2",
            titleId: "415608C3",
            displayName: "Call of Duty: Black Ops II — Campaign",
            dylibName: "libgame_bo2.dylib",
            requiredAssetMarker: "default.xex"
        )

        let importer = Metal360DocumentImporter(layout: layout)
        let incoming = tempRoot.appendingPathComponent("Incoming", isDirectory: true)

        // 1. User is on BO2 (`context: .games(gameID: "bo2")`) and imports `nfsmw.m360` ->
        //    MUST route automatically to NFSMW (`Documents/Metal360/Games/nfsmw.m360`), NEVER mis-link to BO2!
        let nfsmwArchive = incoming.appendingPathComponent("my_racer_backup.m360")
        try writeSyntheticM360(
            to: nfsmwArchive,
            gameID: "nfsmw",
            titleID: "454107d9", // lowercase hex verifies case-insensitive matching
            displayName: "Need for Speed: Most Wanted",
            entries: [("game", "default.xex", Data("NFSMW_XEX".utf8))]
        )
        let nfsmwRes = try importer.importItem(
            at: nfsmwArchive,
            context: .games(gameID: "bo2"),
            folderMode: .copyToLocal
        )
        XCTAssertEqual(nfsmwRes.matchedGameIDs, ["nfsmw"])
        XCTAssertEqual(nfsmwRes.statusMessage, "Imported Need for Speed: Most Wanted (.m360)!")
        XCTAssertEqual(
            nfsmwRes.destination.standardizedFileURL,
            layout.assetsRootURL.appendingPathComponent("nfsmw.m360").standardizedFileURL
        )

        var games = scan(layout)
        XCTAssertTrue(try XCTUnwrap(games.first { $0.gameID == "nfsmw" }).source.isReadyToLaunch)
        XCTAssertFalse(try XCTUnwrap(games.first { $0.gameID == "bo2" }).source.isReadyToLaunch)
        XCTAssertFalse(try XCTUnwrap(games.first { $0.gameID == "bo2mp" }).source.isReadyToLaunch)

        // 2. Importing `bo2.m360` (`415608C3`) ONCE automatically makes BOTH `bo2` and `bo2mp` ready!
        let bo2Archive = incoming.appendingPathComponent("blackops2_full.m360")
        try writeSyntheticM360(
            to: bo2Archive,
            gameID: "bo2",
            titleID: "415608C3",
            displayName: "Call of Duty: Black Ops II",
            entries: [("game", "default.xex", Data("BO2_XEX".utf8))]
        )
        let bo2Res = try importer.importItem(
            at: bo2Archive,
            context: .games(gameID: "nfsmw"),
            folderMode: .linkInPlace
        )
        XCTAssertEqual(Set(bo2Res.matchedGameIDs), ["bo2", "bo2mp"])
        XCTAssertTrue(bo2Res.linkedInPlace)

        games = scan(layout)
        XCTAssertTrue(try XCTUnwrap(games.first { $0.gameID == "bo2" }).source.isReadyToLaunch)
        XCTAssertTrue(try XCTUnwrap(games.first { $0.gameID == "bo2mp" }).source.isReadyToLaunch)

        // 3. Unknown title_id (`DEADBEEF`) is refused cleanly with a clear error message!
        let unknownArchive = incoming.appendingPathComponent("mystery.m360")
        try writeSyntheticM360(
            to: unknownArchive,
            gameID: "mystery",
            titleID: "DEADBEEF",
            displayName: "Mystery Title",
            entries: [("game", "default.xex", Data("XEX".utf8))]
        )
        XCTAssertThrowsError(
            try importer.importItem(
                at: unknownArchive,
                context: .games(gameID: "nfsmw"),
                folderMode: .copyToLocal
            )
        ) { error in
            XCTAssertEqual(
                error as? Metal360ImportError,
                .noInstalledModule(displayName: "Mystery Title", titleID: "DEADBEEF")
            )
            XCTAssertEqual(error.localizedDescription, "No installed module for Mystery Title (DEADBEEF)")
        }
    }

    func testMissingAssetsLogsCheckedM360CandidatePaths() throws {
        let layout = try makeLayout(marker: "default.xex")
        let logStore = DiagnosticLogStore(logsDirectory: layout.logsRootURL)
        try logStore.startSession()

        let resolved = IOSAssetResolver.resolve(
            gameID: "nfsmw",
            titleID: "454107D9",
            requiredMarker: "default.xex",
            documentsAssetsURL: layout.assetsURL(for: "nfsmw"),
            documentsDirectory: layout.documentsURL,
            bundledAssetsURL: layout.bundledDataURL(for: "nfsmw"),
            bookmarksDirectory: layout.bookmarksRootURL,
            diagnostics: logStore
        )
        XCTAssertEqual(resolved.source, .missing)
        XCTAssertNil(resolved.url)

        let logText = try read(try XCTUnwrap(logStore.currentLogURL))
        XCTAssertTrue(logText.contains("source=missing"))
        XCTAssertTrue(logText.contains("nfsmw.m360"))
        XCTAssertFalse(logText.contains("nfsmw.iso"))
    }

    // MARK: - .m360 Container Tests

    private func writeSyntheticM360(
        to url: URL,
        gameID: String = "bo2",
        titleID: String = "415608C3",
        displayName: String = "Call of Duty: Black Ops II",
        updateLabel: String? = "TU2",
        dlcCount: Int = 0,
        entries: [(mount: String, path: String, data: Data)]
    ) throws {
        let align = 4096
        var buf = Data(count: align)
        var mounts: [String] = []
        var entryDicts: [[String: Any]] = []
        for item in entries {
            if !mounts.contains(item.mount) {
                mounts.append(item.mount)
            }
            var offset = 0
            if !item.data.isEmpty {
                let aligned = ((buf.count + align - 1) / align) * align
                if aligned > buf.count { buf.append(Data(count: aligned - buf.count)) }
                offset = buf.count
                buf.append(item.data)
            }
            entryDicts.append([
                "mount": item.mount,
                "path": item.path,
                "offset": offset,
                "size": item.data.count,
            ])
        }
        let tocOffset = ((buf.count + align - 1) / align) * align
        if tocOffset > buf.count { buf.append(Data(count: tocOffset - buf.count)) }
        var tocObj: [String: Any] = [
            "version": 1,
            "game_id": gameID,
            "title_id": titleID,
            "display_name": displayName,
            "disc_count": 1,
            "mounts": mounts,
            "dlc_count": dlcCount,
            "entries": entryDicts,
        ]
        if let updateLabel {
            tocObj["update_label"] = updateLabel
        }
        let tocData = try JSONSerialization.data(withJSONObject: tocObj, options: [.sortedKeys])
        let crc = M360HeaderReader.crc32(tocData)
        buf.append(tocData)
        let totalSize = UInt64(buf.count)

        func put16(_ off: Int, _ val: UInt16) {
            buf[off] = UInt8(val & 0xFF)
            buf[off + 1] = UInt8(val >> 8)
        }
        func put32(_ off: Int, _ val: UInt32) {
            for i in 0..<4 { buf[off + i] = UInt8((val >> UInt32(i * 8)) & 0xFF) }
        }
        func put64(_ off: Int, _ val: UInt64) {
            for i in 0..<8 { buf[off + i] = UInt8((val >> UInt64(i * 8)) & 0xFF) }
        }
        buf[0] = 0x4D; buf[1] = 0x33; buf[2] = 0x36; buf[3] = 0x30
        put16(4, 1)
        put16(6, 0)
        put64(8, UInt64(tocOffset))
        put64(16, UInt64(tocData.count))
        put32(24, crc)
        put32(28, UInt32(align))
        put64(32, totalSize)

        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try buf.write(to: url)
    }

    func testM360HeaderReaderValidatesAndDetectsTruncationAndBadCRC() throws {
        let m360URL = tempRoot.appendingPathComponent("bo2.m360")
        let coverBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        try writeSyntheticM360(
            to: m360URL,
            dlcCount: 8,
            entries: [
                ("game", "default_mp.xex", Data("XEX2_BO2".utf8)),
                ("update", "default_mp.xexp", Data("TU2_XEXP".utf8)),
                ("content", "0000000000000000/415608C3/00000002/303D76C31440625195B6B338D4F88241661B782E41/dlc1.ff", Data("DLC1".utf8)),
                ("meta", "cover.png", coverBytes),
            ]
        )

        let meta = try M360HeaderReader.readMetadata(at: m360URL)
        XCTAssertEqual(meta.gameID, "bo2")
        XCTAssertEqual(meta.titleID, "415608C3")
        XCTAssertEqual(meta.dlcCount, 8)
        XCTAssertEqual(meta.mounts, ["game", "update", "content", "meta"])
        XCTAssertTrue(meta.badgeSummary.contains("M360"))
        XCTAssertTrue(meta.badgeSummary.contains("TU2 + 8 DLCs"))
        XCTAssertEqual(M360HeaderReader.readCoverData(at: m360URL, metadata: meta), coverBytes)
        XCTAssertEqual(M360HeaderReader.readMetaFile(named: "cover.png", at: m360URL), coverBytes)
        XCTAssertEqual(M360HeaderReader.readMetaFile(named: "COVER.PNG", at: m360URL), coverBytes)
        XCTAssertNil(M360HeaderReader.readMetaFile(named: "missing.png", at: m360URL))

        // Truncated file is rejected immediately.
        let fullData = try Data(contentsOf: m360URL)
        let truncURL = tempRoot.appendingPathComponent("bo2_trunc.m360")
        try fullData.prefix(fullData.count - 12).write(to: truncURL)
        XCTAssertThrowsError(try M360HeaderReader.readMetadata(at: truncURL)) { err in
            guard case M360ReaderError.truncated = err else {
                XCTFail("Expected .truncated error, got \(err)")
                return
            }
        }

        // Corrupt CRC32 is rejected.
        var badCRCData = fullData
        badCRCData[24] ^= 0xFF
        let badCRCURL = tempRoot.appendingPathComponent("bo2_badcrc.m360")
        try badCRCData.write(to: badCRCURL)
        XCTAssertThrowsError(try M360HeaderReader.readMetadata(at: badCRCURL)) { err in
            guard case M360ReaderError.crcMismatch = err else {
                XCTFail("Expected .crcMismatch error, got \(err)")
                return
            }
        }
    }

    func testM360ArchiveMergerTailAppendsWithoutTouchingBasePayload() throws {
        let baseURL = tempRoot.appendingPathComponent("bo2_base.m360")
        let addonURL = tempRoot.appendingPathComponent("bo2_dlc1.m360")

        try writeSyntheticM360(
            to: baseURL,
            updateLabel: nil,
            dlcCount: 0,
            entries: [
                ("game", "default_mp.xex", Data("BASE_XEX_BYTES".utf8)),
                ("game", "common.ff", Data("OLD_COMMON".utf8)),
            ]
        )
        let beforeData = try Data(contentsOf: baseURL)
        let oldTocOffset = Int(
            UInt64(beforeData[8])
            | (UInt64(beforeData[9]) << 8)
            | (UInt64(beforeData[10]) << 16)
            | (UInt64(beforeData[11]) << 24)
        )
        let originalBasePayload = beforeData.subdata(in: 4096..<oldTocOffset)

        try writeSyntheticM360(
            to: addonURL,
            updateLabel: "TU2",
            dlcCount: 1,
            entries: [
                ("game", "common.ff", Data("NEW_COMMON_UPDATED".utf8)),
                ("update", "default_mp.xexp", Data("TU2_PATCH".utf8)),
                ("content", "0000000000000000/415608C3/00000002/303D76C31440625195B6B338D4F88241661B782E41/dlc1.ff", Data("DLC1_BYTES".utf8)),
            ]
        )

        let merged = try M360ArchiveMerger.merge(addonURL: addonURL, into: baseURL)
        XCTAssertEqual(merged.dlcCount, 1)
        XCTAssertEqual(merged.updateLabel, "TU2")
        XCTAssertEqual(merged.mounts, ["game", "update", "content"])
        XCTAssertEqual(merged.entryCount, 4)

        // Prove zero recopy: original base payload bytes [4096..<oldTocOffset) are byte-for-byte intact.
        let afterData = try Data(contentsOf: baseURL)
        XCTAssertEqual(afterData.subdata(in: 4096..<oldTocOffset), originalBasePayload)

        // Prove crash-safe tolerance: trailing unreferenced bytes past totalSize still read cleanly.
        var withTrailing = afterData
        withTrailing.append(Data(repeating: 0xAB, count: 4096))
        try withTrailing.write(to: baseURL)
        let recovered = try M360HeaderReader.readMetadata(at: baseURL)
        XCTAssertEqual(recovered.totalSize, merged.totalSize)
    }

    func testM360AutoDiscoveryAndArtworkLoaderPriority() throws {
        let layout = try makeLayout(marker: "default.xex", titleId: "454107D9")
        try addModule(
            to: layout,
            id: "bo2",
            titleId: "415608C3",
            displayName: "Call of Duty: Black Ops II",
            dylibName: "libgame_bo2.dylib",
            requiredAssetMarker: "default.xex",
            launchModules: ["default.xex": "libgame_bo2.dylib", "default_mp.xex": "libgame_bo2mp.dylib"]
        )
        let bundleCover = Data("BUNDLED_COVER_PNG".utf8)
        try bundleCover.write(to: layout.gameModulesURL.appendingPathComponent("bo2/cover.png"))

        // Before .m360 is imported, GameArtworkLoader falls back to GameModules/bo2/cover.png.
        let beforeScan = try XCTUnwrap(scan(layout).first(where: { $0.gameID == "bo2" }))
        XCTAssertEqual(beforeScan.artworkURL?.lastPathComponent, "cover.png")
        XCTAssertEqual(GameArtworkLoader.loadArtworkData(for: beforeScan), bundleCover)

        // 1. Arbitrary filename matched by TOC title_id 415608C3 with embedded meta/cover.png
        let embeddedCover = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x42, 0x4F, 0x32])
        let customNamed = layout.assetsRootURL.appendingPathComponent("blackops2-full.m360")
        try writeSyntheticM360(
            to: customNamed,
            gameID: "custom",
            titleID: "415608C3",
            dlcCount: 8,
            entries: [
                ("game", "default_mp.xex", Data("XEX2".utf8)),
                ("update", "default_mp.xexp", Data("TU2".utf8)),
                ("meta", "cover.png", embeddedCover),
            ]
        )
        let scannedCustom = try XCTUnwrap(scan(layout).first(where: { $0.gameID == "bo2" }))
        XCTAssertTrue(scannedCustom.source.isReadyToLaunch)
        XCTAssertEqual(scannedCustom.m360Metadata?.dlcCount, 8)
        XCTAssertEqual(GameArtworkLoader.loadArtworkData(for: scannedCustom), embeddedCover)

        // 2. bo2.m360 takes priority over other names
        let bo2Primary = layout.assetsRootURL.appendingPathComponent("bo2.m360")
        try writeSyntheticM360(
            to: bo2Primary,
            gameID: "bo2",
            titleID: "415608C3",
            dlcCount: 8,
            entries: [("game", "default_mp.xex", Data("XEX2".utf8))]
        )
        let plan = try IOSGameLaunchPlanner(layout: layout).plan(for: scannedCustom)
        XCTAssertEqual(plan.assetsURL?.standardizedFileURL, bo2Primary.standardizedFileURL)
        XCTAssertTrue(plan.arguments.contains("--game_data_root=\(bo2Primary.path)"))
        XCTAssertEqual(plan.relaunchDylibURL(for: "game:\\default_mp.xex")?.lastPathComponent, "libgame_bo2mp.dylib")
    }

    // MARK: - Universal title id

    func testTitleIDParseIgnoresPlainTextSuffix() {
        for text in ["415608C3", "415608c3", "415608C3 [Call of Duty Black Ops II]", "415608C3 - Black Ops II",
                     "415608C3.m360", "415608C3 [Name].m360", "  415608C3 "] {
            XCTAssertEqual(TitleID.parse(text), "415608C3", text)
        }
        for text in ["bo2-360-nx", "415608C", "415608C3X", "4156 08C3", "", "G15608C3"] {
            XCTAssertNil(TitleID.parse(text), text)
        }
    }

    func testManifestTitleIDIsRequiredAndNormalised() throws {
        let json = { (title: String) in Data("""
            {"id": "halo3", "displayName": "Halo 3", "dylibName": "libgame_halo3.dylib"\(title)}
            """.utf8) }
        let manifest = try JSONDecoder().decode(IOSGameModuleManifest.self, from: json(", \"titleId\": \"4d5307e6 [Halo 3]\""))
        XCTAssertEqual(manifest.titleId, "4D5307E6")
        XCTAssertThrowsError(try JSONDecoder().decode(IOSGameModuleManifest.self, from: json("")))
        XCTAssertThrowsError(try JSONDecoder().decode(IOSGameModuleManifest.self, from: json(", \"titleId\": \"halo3\"")))
    }

    func testCleanFilesLayoutKeepsInternalFoldersOutOfDocuments() throws {
        let layout = Metal360IOSLayout(
            appBundleURL: tempRoot.appendingPathComponent("App.app"),
            documentsURL: tempRoot.appendingPathComponent("Documents")
        )
        try layout.ensureDocumentDirectories()
        let visible = try FileManager.default.contentsOfDirectory(atPath: layout.metal360RootURL.path).sorted()
        XCTAssertEqual(visible, ["Games", "SaveStates", "Saves"])
        XCTAssertEqual(
            layout.logsRootURL.path,
            tempRoot.appendingPathComponent("Library/Application Support/Metal360/Logs").path
        )
        XCTAssertEqual(
            layout.bookmarkURL(for: "x").deletingLastPathComponent().path,
            layout.bookmarksRootURL.path
        )
        XCTAssertTrue(layout.bookmarksRootURL.path.hasSuffix("Library/Application Support/Metal360/Bookmarks"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: layout.logsRootURL.path))
    }

    func testSupportFolderAndSettingsKeyAreTheTitleID() throws {
        let layout = try makeLayout(titleId: "454107D9")
        XCTAssertEqual(layout.supportURL(for: "454107D9").lastPathComponent, "454107D9")
        XCTAssertEqual(layout.supportURL(for: "454107D9").deletingLastPathComponent().lastPathComponent, "Saves")
        XCTAssertEqual(layout.assetsURL(for: "454107D9").lastPathComponent, "454107D9")

        let game = GameEntry(
            gameID: "bo2mp", titleId: "415608c3 [Black Ops II]", displayName: "Black Ops II",
            bundleIdentifier: "io.metal360.bo2", version: "1.0.0",
            source: .macOSBundle(bundleURL: tempRoot, executableURL: tempRoot, iconURL: nil)
        )
        XCTAssertEqual(game.titleKey, "415608C3")
        var settings = LauncherSettings()
        settings.gameOverrides["bo2mp"] = PerGameSettingsOverride(showFPS: true)   // old game-id keys no longer apply
        XCTAssertNil(settings.override(for: game).showFPS)
        settings.gameOverrides["415608C3"] = PerGameSettingsOverride(showFPS: true)
        XCTAssertEqual(settings.override(for: game).showFPS, true)
    }

    func testArchiveResolvesByTitleIDStemAndByHeaderWithAnyName() throws {
        let layout = try makeLayout(marker: "GAME.DAT", titleId: "454107D9")
        func resolve() -> URL? {
            IOSAssetResolver.resolve(
                gameID: "nfsmw", titleID: "454107D9", requiredMarker: "GAME.DAT",
                documentsAssetsURL: layout.assetsURL(for: "454107D9"), documentsDirectory: layout.documentsURL,
                bundledAssetsURL: nil, bookmarksDirectory: layout.bookmarksRootURL
            ).url?.standardizedFileURL
        }
        XCTAssertEqual(IOSAssetResolver.preferredM360Stems(for: "nfsmw", titleID: "454107D9"), ["454107D9", "nfsmw"])

        let named = layout.assetsRootURL.appendingPathComponent("Anything I Like.m360")
        try writeSyntheticM360(to: named, gameID: "other", titleID: "454107D9", displayName: "NFSMW",
                               entries: [("game", "default.xex", Data("XEX2".utf8))])
        XCTAssertEqual(resolve(), named.standardizedFileURL)   // matched by the header's title_id alone

        let byID = layout.assetsRootURL.appendingPathComponent("454107D9.m360")
        try writeSyntheticM360(to: byID, gameID: "other", titleID: "454107D9", displayName: "NFSMW",
                               entries: [("game", "default.xex", Data("XEX2".utf8))])
        XCTAssertEqual(resolve(), byID.standardizedFileURL)   // `<title_id>.m360` wins
    }

    func testDocumentsMetal360RootAutoDiscoversM360() throws {
        let layout = try makeLayout(marker: "GAME.DAT", titleId: "454107D9")
        let m360InMetal360 = layout.metal360RootURL.appendingPathComponent("nfsmw.m360", isDirectory: false)
        try writeSyntheticM360(
            to: m360InMetal360,
            gameID: "nfsmw",
            titleID: "454107D9",
            displayName: "Need for Speed: Most Wanted",
            entries: [("game", "default.xex", Data("XEX2".utf8))]
        )

        let resolved = IOSAssetResolver.resolve(
            gameID: "nfsmw",
            titleID: "454107D9",
            requiredMarker: "GAME.DAT",
            documentsAssetsURL: layout.assetsURL(for: "nfsmw"),
            documentsDirectory: layout.documentsURL,
            bundledAssetsURL: nil,
            bookmarksDirectory: layout.bookmarksRootURL
        )
        XCTAssertEqual(resolved.source, .documents)
        XCTAssertEqual(resolved.url?.standardizedFileURL, m360InMetal360.standardizedFileURL)
    }

    func testOpenURLRoutingAndInboxMoveForM360() throws {
        let layout = try makeLayout(marker: "default.xex", titleId: "454107D9")
        try addModule(
            to: layout,
            id: "bo2",
            titleId: "415608C3",
            displayName: "Call of Duty: Black Ops II",
            dylibName: "libgame_bo2.dylib"
        )
        let importer = Metal360DocumentImporter(layout: layout)

        // 1. Inbox .m360 routed by title_id 454107D9 -> Documents/Metal360/Games/nfsmw.m360 (ignores fallbackGameID: "bo2"!)
        let inboxDir = layout.documentsURL.appendingPathComponent("Inbox", isDirectory: true)
        let nfsmwInbox = inboxDir.appendingPathComponent("Need for Speed - Most Wanted (USA).m360", isDirectory: false)
        try writeSyntheticM360(
            to: nfsmwInbox,
            gameID: "nfsmw",
            titleID: "454107D9",
            displayName: "Need for Speed: Most Wanted",
            entries: [("game", "default.xex", Data("XEX2".utf8))]
        )

        let nfsmwRes = try importer.importIncomingOpenURL(nfsmwInbox, fallbackGameID: "bo2")
        XCTAssertEqual(nfsmwRes.gameIDs, ["nfsmw"])
        XCTAssertFalse(nfsmwRes.result.linkedInPlace)
        XCTAssertEqual(
            nfsmwRes.result.destination.standardizedFileURL,
            layout.assetsRootURL.appendingPathComponent("nfsmw.m360").standardizedFileURL
        )
        XCTAssertTrue(fm.fileExists(atPath: nfsmwRes.result.destination.path))
        XCTAssertFalse(fm.fileExists(atPath: nfsmwInbox.path))

        // 2. External .m360 routed by title_id 415608C3 -> bookmarked to bo2
        let externalM360 = tempRoot.appendingPathComponent("random-name.m360", isDirectory: false)
        try writeSyntheticM360(
            to: externalM360,
            gameID: "bo2",
            titleID: "415608C3",
            entries: [("game", "default.xex", Data("XEX2".utf8))]
        )
        let bo2Res = try importer.importIncomingOpenURL(externalM360, fallbackGameID: "nfsmw")
        XCTAssertEqual(bo2Res.gameIDs, ["bo2"])
        XCTAssertTrue(bo2Res.result.linkedInPlace)
        let resolved = IOSAssetResolver.resolve(
            gameID: "bo2",
            titleID: "415608C3",
            requiredMarker: "default.xex",
            documentsAssetsURL: layout.assetsURL(for: "bo2"),
            documentsDirectory: layout.documentsURL,
            bundledAssetsURL: nil,
            bookmarksDirectory: layout.bookmarksRootURL
        )
        XCTAssertEqual(resolved.source, .bookmarked)
        XCTAssertEqual(resolved.url?.standardizedFileURL, externalM360.standardizedFileURL)
    }

    func testDocumentsDirectorySummaryLogging() throws {
        let layout = try makeLayout(marker: "GAME.DAT")
        try layout.ensureDocumentDirectories()
        let m360 = layout.assetsRootURL.appendingPathComponent("nfsmw.m360", isDirectory: false)
        try Data(count: 2_500_000).write(to: m360)
        let deep = layout.documentsURL
            .appendingPathComponent("a/b/c/d/too_deep.txt", isDirectory: false)
        try write("hidden_by_depth", to: deep)

        let summary = IOSAssetResolver.summarizeDocumentsDirectory(layout.documentsURL, maxDepth: 3, maxItems: 50)
        XCTAssertTrue(summary.contains("Metal360/"))
        XCTAssertTrue(summary.contains("Metal360/Games/nfsmw.m360 (2.5 MB)"), "unexpected summary: \(summary)")
        XCTAssertFalse(summary.contains("too_deep.txt"), "depth > 3 must be omitted: \(summary)")
    }

    @MainActor
    func testSessionControllerClearsLockOnEarlyStartupFailure() async throws {
        let layout = try makeLayout()
        try writeSyntheticM360(
            to: layout.assetsRootURL.appendingPathComponent("nfsmw.m360"),
            gameID: "nfsmw",
            titleID: "454107D9",
            displayName: "Need for Speed: Most Wanted",
            entries: [("game", "default.xex", Data("XEX2".utf8))]
        )
        let plan = try IOSGameLaunchPlanner(layout: layout).plan(for: try XCTUnwrap(scan(layout).first))

        let logStore = DiagnosticLogStore(logsDirectory: layout.logsRootURL)
        try logStore.startSession()

        let resolver = FakeResolver()
        resolver.symbols = FakeResolver.touchABI()
        let bridge = Metal360RuntimeBridge(resolver: resolver)
        // Default 2.0s window: fakeRunTitle returns exitCode=7 immediately -> early startup failure.
        let session = IOSGameSessionController(bridge: bridge, loader: FakeGameModuleLoader(), diagnostics: logStore)
        try session.start(plan)
        for _ in 0..<200 where session.isRunning {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(session.state, .finished(gameID: "nfsmw", exitCode: 7))
        XCTAssertFalse(session.isSessionLocked, "early startup failure should clear session lock")

        let logText = try read(try XCTUnwrap(logStore.currentLogURL))
        XCTAssertTrue(logText.contains("startup failure cleared session lock for immediate retry"), "log missing retry breadcrumb: \(logText)")

        // Immediate retry must succeed without throwing titleAlreadyRanThisProcess.
        session.dismiss()
        try session.start(plan)
        for _ in 0..<200 where session.isRunning {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(session.state, .finished(gameID: "nfsmw", exitCode: 7))

        // Clean exit (exitCode == 0) must still lock the process even if fast.
        let cleanSession = IOSGameSessionController(bridge: bridge, loader: SuccessGameModuleLoader(), diagnostics: logStore)
        try cleanSession.start(plan)
        for _ in 0..<200 where cleanSession.isRunning {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(cleanSession.state, .finished(gameID: "nfsmw", exitCode: 0))
        XCTAssertTrue(cleanSession.isSessionLocked)
        cleanSession.dismiss()
        XCTAssertThrowsError(try cleanSession.start(plan)) { error in
            XCTAssertEqual(error as? IOSGameSessionError, .titleAlreadyRanThisProcess)
        }
    }

    func testBookmarkClearRemovesBookmarkWithoutDeletingExternalM360() throws {
        let layout = try makeLayout(marker: "default.xex", titleId: "454107D9")
        let externalCloud = tempRoot.appendingPathComponent("iCloudDrive/Metal360/Archives", isDirectory: true)
        let m360URL = externalCloud.appendingPathComponent("nfsmw.m360", isDirectory: false)
        try writeSyntheticM360(
            to: m360URL,
            gameID: "nfsmw",
            titleID: "454107D9",
            displayName: "Need for Speed: Most Wanted",
            entries: [("game", "default.xex", Data("XEX2".utf8))]
        )

        let importer = Metal360DocumentImporter(layout: layout)
        _ = try importer.importItem(
            at: m360URL,
            context: .games(gameID: "nfsmw"),
            folderMode: .linkInPlace,
            requiredMarker: "default.xex"
        )

        let store = IOSAssetBookmarkStore(
            bookmarksDirectory: layout.bookmarksRootURL
        )
        XCTAssertTrue(store.hasBookmark(for: "nfsmw"))
        XCTAssertNotNil(store.resolveBookmark(for: "nfsmw", requiredMarker: "default.xex"))

        store.removeBookmark(for: "nfsmw")
        XCTAssertFalse(store.hasBookmark(for: "nfsmw"))
        XCTAssertNil(store.resolveBookmark(for: "nfsmw", requiredMarker: "default.xex"))
        // Must NEVER delete the user's original file in iCloud Drive!
        XCTAssertTrue(fm.fileExists(atPath: m360URL.path))

        let resolved = IOSAssetResolver.resolve(
            gameID: "nfsmw",
            titleID: "454107D9",
            requiredMarker: "default.xex",
            documentsAssetsURL: layout.assetsURL(for: "nfsmw"),
            documentsDirectory: layout.documentsURL,
            bundledAssetsURL: nil,
            bookmarksDirectory: layout.bookmarksRootURL
        )
        XCTAssertEqual(resolved.source, .missing)
    }

    @MainActor
    func testSessionControllerSeamlessCompanionDylibRelaunch() async throws {
        let layout = try makeLayout(marker: "default.xex", titleId: "454107D9")
        try addModule(
            to: layout,
            id: "bo2",
            titleId: "415608C3",
            displayName: "Call of Duty: Black Ops II",
            dylibName: "libgame_bo2.dylib",
            launchModules: [
                "default.xex": "libgame_bo2.dylib",
                "default_mp.xex": "libgame_bo2mp.dylib",
            ]
        )
        try writeSyntheticM360(
            to: layout.assetsRootURL.appendingPathComponent("bo2.m360"),
            gameID: "bo2",
            titleID: "415608C3",
            displayName: "Call of Duty: Black Ops II",
            entries: [("game", "default.xex", Data("XEX2".utf8))]
        )
        let bo2 = try XCTUnwrap(scan(layout).first { $0.gameID == "bo2" })
        let plan = try IOSGameLaunchPlanner(layout: layout).plan(for: bo2)

        let resolver = FakeResolver()
        var symbols = FakeResolver.touchABI()
        symbols[Metal360RuntimeSymbol.iosTakePendingRelaunch] = unsafeBitCast(fakeTakePendingRelaunch, to: UnsafeMutableRawPointer.self)
        symbols[Metal360RuntimeSymbol.iosSetGameRegistrar] = unsafeBitCast(fakeSetGameRegistrar, to: UnsafeMutableRawPointer.self)
        resolver.symbols = symbols
        let bridge = Metal360RuntimeBridge(resolver: resolver)

        fakeABILock.withLock {
            fakePendingRelaunchTarget = "game:\\default_mp.xex"
        }

        let session = IOSGameSessionController(
            bridge: bridge,
            loader: TrackingRelaunchLoader(),
            diagnostics: nil,
            startupFailureWindow: 0
        )
        try session.start(plan)
        for _ in 0..<200 where session.isRunning {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(session.state, .finished(gameID: "bo2", exitCode: 0))
        let loadedOrder = fakeABILock.withLock { fakeLoadedDylibOrder }
        XCTAssertEqual(loadedOrder, ["libgame_bo2.dylib", "libgame_bo2mp.dylib"])
        let registrarHistory = fakeABILock.withLock { fakeGameRegistrarHistory }
        XCTAssertEqual(registrarHistory, [0x1010, 0, 0x1020, 0, 0])
    }

    @MainActor
    func testShaderCompilationAndShaderSeedPillDetection() async throws {
        let session = IOSGameSessionController(
            bridge: Metal360RuntimeBridge(resolver: FakeResolver()),
            loader: FakeGameModuleLoader(),
            diagnostics: nil,
            shaderIndicatorHideDelay: 0.12
        )

        // 1. [shader-seed] queued N pipelines -> "Warming N shaders…" until all N seeded pipelines created
        session.handleEngineOutputLine("[shader-seed] queued 412 pipelines for background compile")
        XCTAssertTrue(session.isCompilingShaders)
        XCTAssertEqual(session.shaderStatusText, "Warming 412 shaders…")

        session.handleEngineOutputLine("[shader-seed] all 412 seeded pipelines created")
        XCTAssertFalse(session.isCompilingShaders)

        // 2. Live runtime shader compilation line -> "Compiling Shaders…" then auto-hides smoothly
        session.handleEngineOutputLine("MetalPipelineCache: spawned 2 async pipeline creation threads")
        XCTAssertTrue(session.isCompilingShaders)
        XCTAssertEqual(session.shaderStatusText, "Compiling Shaders…")

        try await Task.sleep(nanoseconds: 240_000_000)
        XCTAssertFalse(session.isCompilingShaders)
    }

    func testRuntimeBridgeCachesAndReplaysTouchConnectedOnBind() {
        let resolver = FakeResolver()
        let bridge = Metal360RuntimeBridge(resolver: resolver)

        // Calling setTouchConnected(true) before librexbase is loaded caches the intent.
        XCTAssertFalse(bridge.setTouchConnected(true))
        XCTAssertEqual(fakeABILock.withLock { fakeConnectedCalls }, [])

        // Once symbols appear and bindResolvedSymbols() runs, rex_touch_input_set_connected(1) replays.
        resolver.symbols = FakeResolver.touchABI()
        XCTAssertTrue(bridge.bindResolvedSymbols())
        XCTAssertEqual(fakeABILock.withLock { fakeConnectedCalls }, [1])

        // Clearing touch state resets desiredTouchConnected so a later re-bind does not reconnect.
        XCTAssertTrue(bridge.clearTouchState())
        XCTAssertTrue(bridge.bindResolvedSymbols())
        XCTAssertEqual(fakeABILock.withLock { fakeConnectedCalls }, [1, 0])
    }

    @MainActor
    func testSessionControllerConnectsVirtualTouchPadBeforeTitleEntry() async throws {
        let layout = try makeLayout()
        try writeSyntheticM360(
            to: layout.assetsRootURL.appendingPathComponent("nfsmw.m360"),
            gameID: "nfsmw",
            titleID: "454107D9",
            displayName: "Need for Speed: Most Wanted",
            entries: [("game", "default.xex", Data("XEX2".utf8))]
        )
        let plan = try IOSGameLaunchPlanner(layout: layout).plan(for: try XCTUnwrap(scan(layout).first))

        let logStore = DiagnosticLogStore(logsDirectory: layout.logsRootURL)
        try logStore.startSession()
        let resolver = FakeResolver()
        resolver.symbols = FakeResolver.touchABI()
        let bridge = Metal360RuntimeBridge(resolver: resolver)
        let session = IOSGameSessionController(
            bridge: bridge,
            loader: FakeGameModuleLoader(),
            diagnostics: logStore,
            startupFailureWindow: 0
        )

        try session.start(plan, connectVirtualTouchPad: true)
        for _ in 0..<200 where session.isRunning {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let connectedCalls = fakeABILock.withLock { fakeConnectedCalls }
        XCTAssertTrue(connectedCalls.contains(1), "virtual touch pad must be connected before rex_ios_run_title runs")
        let logText = try read(try XCTUnwrap(logStore.currentLogURL))
        XCTAssertTrue(logText.contains("[touch] virtual pad connected=true"))
    }

    @MainActor
    func testInAppShutdownUnlocksSessionAndAllowsGameSwitching() async throws {
        let layout = try makeLayout(marker: "default.xex", titleId: "454107D9")
        try addModule(
            to: layout,
            id: "bo2",
            titleId: "415608C3",
            displayName: "Call of Duty: Black Ops II",
            dylibName: "libgame_bo2.dylib"
        )
        try writeSyntheticM360(
            to: layout.assetsRootURL.appendingPathComponent("nfsmw.m360"),
            gameID: "nfsmw",
            titleID: "454107D9",
            displayName: "Need for Speed: Most Wanted",
            entries: [("game", "default.xex", Data("NFSMW".utf8))]
        )
        try writeSyntheticM360(
            to: layout.assetsRootURL.appendingPathComponent("bo2.m360"),
            gameID: "bo2",
            titleID: "415608C3",
            displayName: "Call of Duty: Black Ops II",
            entries: [("game", "default.xex", Data("BO2".utf8))]
        )
        let games = scan(layout)
        let nfsmwPlan = try IOSGameLaunchPlanner(layout: layout).plan(for: try XCTUnwrap(games.first { $0.gameID == "nfsmw" }))
        let bo2Plan = try IOSGameLaunchPlanner(layout: layout).plan(for: try XCTUnwrap(games.first { $0.gameID == "bo2" }))

        let resolver = FakeResolver()
        var symbols = FakeResolver.touchABI()
        symbols[Metal360RuntimeSymbol.iosRequestShutdown] = unsafeBitCast(fakeRequestShutdown, to: UnsafeMutableRawPointer.self)
        resolver.symbols = symbols
        let bridge = Metal360RuntimeBridge(resolver: resolver)

        var cleanQuitFired = 0
        let session = IOSGameSessionController(
            bridge: bridge,
            loader: BlockingUntilShutdownLoader(),
            diagnostics: nil,
            startupFailureWindow: 0,
            shutdownWatchdogTimeout: 1.5,
            watchdogTerminationHandler: {
                fakeABILock.withLock { fakeWatchdogFired += 1 }
            }
        )
        session.onCleanInAppQuit = { cleanQuitFired += 1 }

        // 1. Launch NFSMW, request in-app quit -> returns cleanly without locking session.
        try session.start(nfsmwPlan)
        XCTAssertTrue(session.supportsInAppShutdown)
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertTrue(session.requestQuit())
        for _ in 0..<200 where session.isRunning {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(session.state, .finished(gameID: "nfsmw", exitCode: 0))
        XCTAssertFalse(session.isSessionLocked, "clean in-app shutdown must unlock session for next game")
        XCTAssertEqual(cleanQuitFired, 1)
        XCTAssertEqual(fakeABILock.withLock { fakeShutdownCalls }, 1)
        XCTAssertEqual(fakeABILock.withLock { fakeWatchdogFired }, 0)

        // 2. Dismiss and immediately launch BO2 in the same process!
        session.dismiss()
        try session.start(bo2Plan)
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertTrue(session.requestQuit())
        for _ in 0..<200 where session.isRunning {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(session.state, .finished(gameID: "bo2", exitCode: 0))
        XCTAssertFalse(session.isSessionLocked)
        XCTAssertEqual(cleanQuitFired, 2)
        XCTAssertEqual(fakeABILock.withLock { fakeLoadedDylibOrder }, ["libgame_nfsmw.dylib", "libgame_bo2.dylib"])
    }

    @MainActor
    func testInAppShutdownWatchdogFiresIfTitleHangs() async throws {
        let layout = try makeLayout(marker: "default.xex", titleId: "454107D9")
        try writeSyntheticM360(
            to: layout.assetsRootURL.appendingPathComponent("nfsmw.m360"),
            gameID: "nfsmw",
            titleID: "454107D9",
            displayName: "Need for Speed: Most Wanted",
            entries: [("game", "default.xex", Data("NFSMW".utf8))]
        )
        let plan = try IOSGameLaunchPlanner(layout: layout).plan(for: try XCTUnwrap(scan(layout).first))

        let resolver = FakeResolver()
        var symbols = FakeResolver.touchABI()
        symbols[Metal360RuntimeSymbol.iosRequestShutdown] = unsafeBitCast(fakeRequestShutdown, to: UnsafeMutableRawPointer.self)
        resolver.symbols = symbols
        let bridge = Metal360RuntimeBridge(resolver: resolver)

        fakeABILock.withLock { fakeIgnoreShutdown = true }
        let watchdogHit = XCTestExpectation(description: "watchdog fires when title ignores shutdown")
        let session = IOSGameSessionController(
            bridge: bridge,
            loader: BlockingUntilShutdownLoader(),
            diagnostics: nil,
            startupFailureWindow: 0,
            shutdownWatchdogTimeout: 0.12,
            watchdogTerminationHandler: { watchdogHit.fulfill() }
        )

        try session.start(plan)
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertTrue(session.requestQuit())
        await fulfillment(of: [watchdogHit], timeout: 1.0)
        // Release the waiting test thread cleanly.
        _ = fakeABILock.withLock { fakeShutdownSignal?.signal() }
        for _ in 0..<200 where session.isRunning {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    @MainActor
    func testLiveShaderProgressCABIAndPrecompileSetting() async throws {
        // 1. RuntimeBridge reads rex_shader_progress_get C struct accurately.
        let resolver = FakeResolver()
        var symbols = FakeResolver.touchABI()
        symbols[Metal360RuntimeSymbol.shaderProgressGet] = unsafeBitCast(fakeShaderProgressGet, to: UnsafeMutableRawPointer.self)
        resolver.symbols = symbols
        let bridge = Metal360RuntimeBridge(resolver: resolver)
        XCTAssertTrue(bridge.bind(candidateLibraries: []))
        XCTAssertTrue(bridge.hasShaderProgressHook)

        fakeABILock.withLock { fakeShaderProgress = (4, 412, 292, 1) }
        let snap = try XCTUnwrap(bridge.shaderCompileProgress())
        XCTAssertEqual(snap, ShaderCompileProgress(pipelinesPending: 4, seedQueued: 412, seedPending: 292, isActive: true))
        XCTAssertEqual(snap.seedCompleted, 120)
        XCTAssertEqual(snap.seedFraction ?? 0, 120.0 / 412.0, accuracy: 0.0001)

        // 2. Session controller formats warming progress bar, pending pipelines, and generic active states.
        let session = IOSGameSessionController(
            bridge: bridge,
            loader: FakeGameModuleLoader(),
            diagnostics: nil,
            shaderIndicatorHideDelay: 0.08
        )
        session.applyShaderProgress(snap)
        XCTAssertTrue(session.isCompilingShaders)
        XCTAssertEqual(session.shaderStatusText, "Warming Shaders (120/412)")
        XCTAssertEqual(session.shaderWarmingProgress ?? 0, 120.0 / 412.0, accuracy: 0.0001)

        session.applyShaderProgress(ShaderCompileProgress(pipelinesPending: 7, seedQueued: 412, seedPending: 0, isActive: true))
        XCTAssertTrue(session.isCompilingShaders)
        XCTAssertEqual(session.shaderStatusText, "Compiling Shaders (7)…")
        XCTAssertNil(session.shaderWarmingProgress)

        session.applyShaderProgress(ShaderCompileProgress(pipelinesPending: 0, seedQueued: 0, seedPending: 0, isActive: true))
        XCTAssertTrue(session.isCompilingShaders)
        XCTAssertEqual(session.shaderStatusText, "Compiling Shaders…")

        // 3. Upfront precompile setting is backward-compatible and wires env + CLI arg.
        let legacyJSON = #"{"fullscreen":false,"vsync":true,"renderScale":1.0,"showFPS":true}"#
        let decoded = try JSONDecoder().decode(VideoDefaults.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(decoded.precompileShadersBeforePlay)

        let layout = try makeLayout(marker: "default.xex", titleId: "454107D9")
        try writeSyntheticM360(
            to: layout.assetsRootURL.appendingPathComponent("nfsmw.m360"),
            gameID: "nfsmw",
            titleID: "454107D9",
            displayName: "Need for Speed: Most Wanted",
            entries: [("game", "default.xex", Data("NFSMW".utf8))]
        )
        var settings = LauncherSettings()
        settings.video.precompileShadersBeforePlay = true
        let plan = try IOSGameLaunchPlanner(layout: layout).plan(for: try XCTUnwrap(scan(layout).first), settings: settings)
        XCTAssertEqual(plan.environment["REX_CVAR_METAL_SHADER_SEED_PRECOMPILE_BLOCKING"], "true")
        XCTAssertTrue(plan.arguments.contains("--gpu.metal.shader_seed_precompile_blocking=true"))
    }

    func testIOSGameModuleManifestDefaultsMissingVersion() throws {
        // Real packaged GameModule.json manifests (e.g. halo3, bo1, gears, fh1, ac1, fallout3, me2)
        // omit "version"; IOSGameModuleManifest must default it to "0.1.0" rather than dropping the game.
        let minimalJSON = """
        {
          "id": "halo3",
          "titleId": "4d5307e6",
          "displayName": "Halo 3",
          "requiredAssetMarker": "default.xex",
          "dylibName": "libgame_halo3.dylib",
          "entrySymbol": "rex_ios_run_title",
          "gpuDriver": "metal"
        }
        """
        let decoded = try JSONDecoder().decode(IOSGameModuleManifest.self, from: Data(minimalJSON.utf8))
        XCTAssertEqual(decoded.id, "halo3")
        XCTAssertEqual(decoded.titleId, "4D5307E6")
        XCTAssertEqual(decoded.version, "0.1.0")
        XCTAssertEqual(decoded.dylibName, "libgame_halo3.dylib")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("m360-manifest-no-ver-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = Metal360IOSLayout(
            appBundleURL: root.appendingPathComponent("Metal360Launcher.app", isDirectory: true),
            documentsURL: root.appendingPathComponent("Documents", isDirectory: true)
        )
        try FileManager.default.createDirectory(at: layout.frameworksURL, withIntermediateDirectories: true)
        let modDir = layout.gameModulesURL.appendingPathComponent("halo3", isDirectory: true)
        try FileManager.default.createDirectory(at: modDir, withIntermediateDirectories: true)
        try Data(minimalJSON.utf8).write(to: modDir.appendingPathComponent("GameModule.json"))
        try Data("stub".utf8).write(to: layout.frameworksURL.appendingPathComponent("libgame_halo3.dylib"))

        let scanned = LauncherLibraryScanner().scanIOSModules(
            modulesDirectory: layout.gameModulesURL,
            frameworksDirectory: layout.frameworksURL,
            documentsDirectory: layout.documentsURL
        )
        XCTAssertEqual(scanned.map { $0.gameID }, ["halo3"])
        XCTAssertEqual(scanned.first?.version, "0.1.0")
        XCTAssertEqual(scanned.first?.titleId, "4D5307E6")
    }

    func testIOSGameLaunchPlannerAppliesPerGameOverridesAndForcePrecompile() throws {
        let layout = try makeLayout(marker: "default.xex", titleId: "454107D9")
        try writeSyntheticM360(
            to: layout.assetsRootURL.appendingPathComponent("nfsmw.m360"),
            gameID: "nfsmw",
            titleID: "454107D9",
            displayName: "Need for Speed: Most Wanted",
            entries: [("game", "default.xex", Data("NFSMW".utf8))]
        )
        let game = try XCTUnwrap(scan(layout).first)

        // Global defaults all off / 1.0x; per-game overrides turn on FPS and 1.5x scale.
        var settings = LauncherSettings(
            video: VideoDefaults(renderScale: 1.0, showFPS: false, precompileShadersBeforePlay: false)
        )
        settings.gameOverrides[game.titleKey] = PerGameSettingsOverride(
            showFPS: true,
            precompileShadersBeforePlay: nil,
            renderScale: 1.5
        )
        let plan = try IOSGameLaunchPlanner(layout: layout).plan(for: game, settings: settings)
        XCTAssertEqual(plan.environment["REX_CVAR_UI_SHOW_FPS"], "true")
        XCTAssertEqual(plan.environment["REX_RENDER_SCALE"], "1.50")
        XCTAssertEqual(plan.environment["REX_CVAR_METAL_SHADER_SEED_PRECOMPILE_BLOCKING"], "false")
        XCTAssertTrue(plan.arguments.contains("--ui.show_fps=true"))
        XCTAssertFalse(plan.arguments.contains("--gpu.metal.shader_seed_precompile_blocking=true"))

        // One-shot forcePrecompileShaders enables blocking precompile without mutating global settings.
        let precompilePlan = try IOSGameLaunchPlanner(layout: layout).plan(
            for: game,
            settings: settings,
            forcePrecompileShaders: true
        )
        XCTAssertEqual(precompilePlan.environment["REX_CVAR_METAL_SHADER_SEED_PRECOMPILE_BLOCKING"], "true")
        XCTAssertTrue(precompilePlan.arguments.contains("--gpu.metal.shader_seed_precompile_blocking=true"))
        XCTAssertFalse(settings.video.precompileShadersBeforePlay)
        XCTAssertNil(settings.gameOverrides[game.titleKey]?.precompileShadersBeforePlay)
    }

    // MARK: - L47 Feather picker fallbacks

    func testArbitrarilyNamedM360AutoRoutesByHeaderTitleIDAnywhereInDocuments() throws {
        let layout = try makeLayout(marker: "default.xex", titleId: "454107D9")
        try addModule(
            to: layout,
            id: "halo3",
            titleId: "4D5307E6",
            displayName: "Halo 3",
            dylibName: "libgame_halo3.dylib"
        )
        let docs = layout.documentsURL
        let dropSpots = [
            docs,
            docs.appendingPathComponent("Inbox", isDirectory: true),
            layout.metal360RootURL,
            layout.assetsRootURL,
        ]
        for dir in dropSpots {
            let dump = dir.appendingPathComponent("MyCustomDump.m360", isDirectory: false)
            // game_id deliberately unrelated: only the header title_id can route it.
            try writeSyntheticM360(
                to: dump,
                gameID: "my-dump",
                titleID: "4D5307E6",
                displayName: "Halo 3",
                entries: [("game", "default.xex", Data("XEX2".utf8))]
            )
            let halo = IOSAssetResolver.resolve(
                gameID: "halo3",
                titleID: "4D5307E6",
                requiredMarker: "default.xex",
                documentsAssetsURL: layout.assetsURL(for: "halo3"),
                documentsDirectory: docs,
                bundledAssetsURL: nil,
                bookmarksDirectory: layout.bookmarksRootURL
            )
            XCTAssertEqual(halo.source, .documents, "not found in \(dir.lastPathComponent)")
            XCTAssertEqual(halo.url?.standardizedFileURL, dump.standardizedFileURL)
            let nfsmw = IOSAssetResolver.resolve(
                gameID: "nfsmw",
                titleID: "454107D9",
                requiredMarker: "default.xex",
                documentsAssetsURL: layout.assetsURL(for: "nfsmw"),
                documentsDirectory: docs,
                bundledAssetsURL: nil,
                bookmarksDirectory: layout.bookmarksRootURL
            )
            XCTAssertEqual(nfsmw.source, .missing, "Halo 3 dump must not route to nfsmw")
            try fm.removeItem(at: dump)
        }

        // Importing the same oddly named dump installs it under the module's canonical name.
        let inboxDump = docs.appendingPathComponent("Inbox/MyCustomDump.m360", isDirectory: false)
        try writeSyntheticM360(
            to: inboxDump,
            gameID: "",
            titleID: "4d5307e6",
            displayName: "Halo 3",
            entries: [("game", "default.xex", Data("XEX2".utf8))]
        )
        let result = try Metal360DocumentImporter(layout: layout).importItem(
            at: inboxDump,
            context: .games(gameID: "nfsmw"),
            folderMode: .copyToLocal
        )
        XCTAssertEqual(result.matchedGameIDs, ["halo3"])
        XCTAssertEqual(result.destination.lastPathComponent, "halo3.m360")
        XCTAssertFalse(fm.fileExists(atPath: inboxDump.path))
    }

    func testPickerContentTypesNeverGreyOutM360AndCheckExtensionAfterPick() throws {
        let types = Metal360ImportTypes.m360Archive
        XCTAssertTrue(types.contains(.data))
        XCTAssertFalse(types.contains(.item), ".item would make folders selectable instead of browsable")
        // Whatever type iOS gives a .m360 (declared, dynamic dyn.*, or plain data), it stays tappable.
        let candidates: [UTType] = [
            Metal360ImportTypes.m360,
            try XCTUnwrap(UTType(filenameExtension: "m360")),
            try XCTUnwrap(UTType(filenameExtension: "zz9unregistered")),
            .data,
        ]
        for type in candidates {
            XCTAssertTrue(Metal360ImportTypes.isSelectable(type, in: types), "\(type.identifier) greyed out")
        }
        XCTAssertEqual(Set(types.map(\.identifier)).count, types.count)
        XCTAssertTrue(Metal360ImportTypes.isSelectable(try XCTUnwrap(UTType(filenameExtension: "rexsp")), in: Metal360ImportTypes.saveFiles))

        XCTAssertTrue(Metal360ImportTypes.isM360Pick(URL(fileURLWithPath: "/tmp/Any Name.M360")))
        XCTAssertTrue(Metal360ImportTypes.isM360Pick(URL(fileURLWithPath: "/tmp/.bo2.m360.icloud")))
        XCTAssertFalse(Metal360ImportTypes.isM360Pick(URL(fileURLWithPath: "/tmp/bo2.iso")))
        XCTAssertFalse(Metal360ImportTypes.isM360Pick(URL(fileURLWithPath: "/tmp/bo2.m360.zip")))
    }

    func testURLShelfParserNormalizationAndRouting() throws {
        let base = try XCTUnwrap(URL(string: "http://192.168.1.20:8000/games/"))
        let html = """
        <html><body>
        <a href="bo2.m360">bo2.m360</a>
        <a href='My%20Halo%20Dump.m360'>halo</a>
        <a href=/abs/nfsmw.M360>nfsmw</a>
        <a href="https://cdn.example.test/x/forza.m360?sig=1&amp;t=2">forza</a>
        <a href="bo2.m360">duplicate</a>
        <a href="readme.txt">readme</a>
        <a href="javascript:alert('x.m360')">nope</a>
        <a href="../">parent</a>
        </body></html>
        """
        let links = M360RemoteImport.archiveLinks(inHTML: html, baseURL: base).map(\.absoluteString)
        XCTAssertEqual(links, [
            "http://192.168.1.20:8000/games/bo2.m360",
            "http://192.168.1.20:8000/games/My%20Halo%20Dump.m360",
            "http://192.168.1.20:8000/abs/nfsmw.M360",
            "https://cdn.example.test/x/forza.m360?sig=1&t=2",
        ])
        XCTAssertEqual(M360RemoteImport.displayName(for: try XCTUnwrap(URL(string: links[1]))), "My Halo Dump.m360")
        XCTAssertTrue(M360RemoteImport.archiveLinks(inHTML: "<p>nothing</p>", baseURL: base).isEmpty)

        XCTAssertEqual(M360RemoteImport.normalizedURL(from: " 192.168.1.20:8000/bo2.m360 ")?.absoluteString, "http://192.168.1.20:8000/bo2.m360")
        XCTAssertEqual(M360RemoteImport.normalizedURL(from: "https://host.example/games/")?.absoluteString, "https://host.example/games/")
        XCTAssertNil(M360RemoteImport.normalizedURL(from: "ftp://host/bo2.m360"))
        XCTAssertNil(M360RemoteImport.normalizedURL(from: "   "))

        let direct = try XCTUnwrap(URL(string: "http://h/bo2.m360"))
        let page = try XCTUnwrap(URL(string: "http://h/games/"))
        let opaque = try XCTUnwrap(URL(string: "http://h/get?id=7"))
        XCTAssertEqual(M360RemoteImport.classify(url: direct, mimeType: "text/html"), .archive)
        XCTAssertEqual(M360RemoteImport.classify(url: page, mimeType: "text/html; charset=utf-8"), .shelfPage)
        XCTAssertEqual(M360RemoteImport.classify(url: page, mimeType: nil), .shelfPage)
        XCTAssertEqual(M360RemoteImport.classify(url: opaque, mimeType: "application/octet-stream"), .archive)
    }

    func testURLDownloaderStagesArchiveAndImporterRoutesByTitleID() throws {
        let layout = try makeLayout(marker: "default.xex", titleId: "454107D9")
        try addModule(
            to: layout,
            id: "halo3",
            titleId: "4D5307E6",
            displayName: "Halo 3",
            dylibName: "libgame_halo3.dylib"
        )
        let remote = tempRoot.appendingPathComponent("server/MyCustomDump.m360", isDirectory: false)
        try writeSyntheticM360(
            to: remote,
            gameID: "whatever",
            titleID: "4D5307E6",
            displayName: "Halo 3",
            entries: [("game", "default.xex", Data(repeating: 0x5A, count: 64 * 1024))]
        )
        // A stale staged file from an interrupted run is cleaned up on the next download.
        try fm.createDirectory(at: layout.assetsRootURL, withIntermediateDirectories: true)
        let stale = layout.assetsRootURL.appendingPathComponent("\(M360URLDownloader.stagingPrefix)old.m360")
        try Data("partial".utf8).write(to: stale)

        let done = expectation(description: "download")
        let box = ResultBox()
        let downloader = M360URLDownloader(
            stagingDirectory: layout.assetsRootURL,
            onProgress: { _ in },
            onComplete: { result in
                box.set(result)
                done.fulfill()
            }
        )
        downloader.start(remote) // file:// exercises the same URLSessionDownloadTask path without a server
        wait(for: [done], timeout: 10)

        let staged = try XCTUnwrap(try box.get())
        XCTAssertFalse(fm.fileExists(atPath: stale.path))
        XCTAssertTrue(staged.lastPathComponent.hasPrefix(M360URLDownloader.stagingPrefix))
        XCTAssertEqual(try Data(contentsOf: staged), try Data(contentsOf: remote))
        // Hidden staging files are invisible to library resolution until imported.
        XCTAssertEqual(IOSAssetResolver.resolve(
            gameID: "halo3",
            titleID: "4D5307E6",
            requiredMarker: "default.xex",
            documentsAssetsURL: layout.assetsURL(for: "halo3"),
            documentsDirectory: layout.documentsURL,
            bundledAssetsURL: nil,
            bookmarksDirectory: layout.bookmarksRootURL
        ).source, .missing)

        let result = try Metal360DocumentImporter(layout: layout).importItem(
            at: staged,
            context: .games(gameID: nil),
            folderMode: .copyToLocal
        )
        XCTAssertEqual(result.matchedGameIDs, ["halo3"])
        // Installed under the header game_id; the Halo 3 card still finds it by title_id.
        XCTAssertEqual(result.destination.standardizedFileURL, layout.assetsRootURL.appendingPathComponent("whatever.m360").standardizedFileURL)
        XCTAssertFalse(fm.fileExists(atPath: staged.path))
        let routed = IOSAssetResolver.resolve(
            gameID: "halo3",
            titleID: "4D5307E6",
            requiredMarker: "default.xex",
            documentsAssetsURL: layout.assetsURL(for: "halo3"),
            documentsDirectory: layout.documentsURL,
            bundledAssetsURL: nil,
            bookmarksDirectory: layout.bookmarksRootURL
        )
        XCTAssertEqual(routed.url?.standardizedFileURL, result.destination.standardizedFileURL)
    }

    func testURLDownloaderReportsMissingSourceWithoutStagingAnything() throws {
        let staging = tempRoot.appendingPathComponent("Staging", isDirectory: true)
        let done = expectation(description: "download")
        let box = ResultBox()
        let downloader = M360URLDownloader(
            stagingDirectory: staging,
            onProgress: { _ in },
            onComplete: { result in
                box.set(result)
                done.fulfill()
            }
        )
        downloader.start(tempRoot.appendingPathComponent("missing.m360"))
        wait(for: [done], timeout: 10)
        XCTAssertThrowsError(try box.get())
        XCTAssertTrue(((try? fm.contentsOfDirectory(atPath: staging.path)) ?? []).isEmpty)
    }

    func testImporterReportsAccessDeniedInsteadOfICloudDownloading() throws {
        let layout = try makeLayout(marker: "default.xex", titleId: "454107D9")
        let invisible = tempRoot.appendingPathComponent("NoAccess/game.m360", isDirectory: false)
        XCTAssertThrowsError(
            try Metal360DocumentImporter(layout: layout).importItem(at: invisible, context: .games(gameID: nil), folderMode: .linkInPlace)
        ) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("did not give Metal360 access"), message)
            XCTAssertFalse(message.contains("downloading"), message)
        }
    }
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<URL, Error>?

    func set(_ value: Result<URL, Error>) {
        lock.lock()
        result = value
        lock.unlock()
    }

    func get() throws -> URL? {
        lock.lock()
        defer { lock.unlock() }
        return try result?.get()
    }
}

// MARK: - Headless shader precompile, storage inspector, save export / import

extension RuntimeHostTests {
    private func precompileBridge(withPrecompile: Bool = true) -> (Metal360RuntimeBridge, FakeResolver) {
        let resolver = FakeResolver()
        resolver.symbols[Metal360RuntimeSymbol.shaderProgressGet] = unsafeBitCast(fakeShaderProgressGet, to: UnsafeMutableRawPointer.self)
        if withPrecompile {
            resolver.symbols[Metal360RuntimeSymbol.metalPrecompileM360Shaders] = unsafeBitCast(fakePrecompile, to: UnsafeMutableRawPointer.self)
            resolver.symbols[Metal360RuntimeSymbol.shaderPrecompileCancel] = unsafeBitCast(fakePrecompileCancel, to: UnsafeMutableRawPointer.self)
        }
        return (Metal360RuntimeBridge(resolver: resolver), resolver)
    }

    private var precompileRequest: ShaderPrecompileRequest {
        ShaderPrecompileRequest(m360Path: "/a/bo2.m360", fallbackSeedDir: nil, cacheDir: "/s/cache", titleID: 0x4156_08C3)
    }

    @MainActor
    private func waitFor(_ session: ShaderPrecompileSession, _ phase: ShaderPrecompileSession.Phase, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<300 where session.phase != phase {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(session.phase, phase, file: file, line: line)
    }

    @MainActor
    func testHeadlessPrecompileRunsToCompletionWithProgress() async {
        let (bridge, _) = precompileBridge()
        XCTAssertFalse(bridge.supportsHeadlessShaderPrecompile)
        XCTAssertTrue(bridge.bindShaderPrecompile(candidateLibraries: []))
        XCTAssertTrue(bridge.supportsHeadlessShaderPrecompile)

        let session = ShaderPrecompileSession(bridge: bridge, request: precompileRequest, pollInterval: 0.01)
        session.start()
        await waitFor(session, .completed)
        XCTAssertEqual(session.lastResultCode, 0)
        let calls = fakeABILock.withLock { fakePrecompileCalls }
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.m360, "/a/bo2.m360")
        XCTAssertNil(calls.first?.seed)
        XCTAssertEqual(calls.first?.cache, "/s/cache")
        XCTAssertEqual(calls.first?.titleID, 0x4156_08C3)
        XCTAssertEqual(session.progress.seedQueued, 5888)
        XCTAssertEqual(session.statusText, "All 5,888 shaders warmed")
    }

    @MainActor
    func testHeadlessPrecompilePauseReturnsOneThenResumes() async {
        let (bridge, _) = precompileBridge()
        bridge.bindShaderPrecompile(candidateLibraries: [])
        fakeABILock.withLock { fakePrecompileBlocksUntilCancel = true }

        let session = ShaderPrecompileSession(bridge: bridge, request: precompileRequest, pollInterval: 0.01)
        session.start()
        XCTAssertEqual(session.phase, .running)
        for _ in 0..<300 where session.progress.seedQueued == 0 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(session.statusText, "Warming 1,420 / 5,888 shaders… • 24%")

        session.pause()
        XCTAssertEqual(session.phase, .pausing)
        await waitFor(session, .paused)
        XCTAssertEqual(session.lastResultCode, 1)
        XCTAssertEqual(session.statusText, "Paused (progress saved) — tap Resume")
        XCTAssertGreaterThanOrEqual(fakeABILock.withLock { fakePrecompileCancelCalls }, 1)

        fakeABILock.withLock { fakePrecompileBlocksUntilCancel = false }
        session.resume()
        await waitFor(session, .completed)
        XCTAssertEqual(fakeABILock.withLock { fakePrecompileCalls.count }, 2)
    }

    @MainActor
    func testHeadlessPrecompileAutoPausesInBackgroundAndResumesOnReturn() async {
        let (bridge, _) = precompileBridge()
        bridge.bindShaderPrecompile(candidateLibraries: [])
        fakeABILock.withLock { fakePrecompileBlocksUntilCancel = true }
        let session = ShaderPrecompileSession(bridge: bridge, request: precompileRequest, pollInterval: 0.01)

        // A system resume without a system pause does nothing.
        session.systemResume()
        XCTAssertEqual(session.phase, .idle)

        session.start()
        session.systemPause()
        XCTAssertEqual(session.phase, .pausing)
        XCTAssertEqual(fakeABILock.withLock { fakePrecompileCancelCalls }, 1)
        for _ in 0..<300 where fakeABILock.withLock({ fakePrecompileCalls.isEmpty }) {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        // Back in the foreground before the engine returned: resumes as soon as it reports `1`.
        fakeABILock.withLock { fakePrecompileBlocksUntilCancel = false }
        session.systemResume()
        await waitFor(session, .completed)
        XCTAssertEqual(fakeABILock.withLock { fakePrecompileCalls.count }, 2)
    }

    @MainActor
    func testHeadlessPrecompileFallsBackWhenSymbolAbsent() async throws {
        let (bridge, resolver) = precompileBridge(withPrecompile: false)
        let lib = tempRoot.appendingPathComponent("Frameworks/librexgpu-xenos-metal.dylib")
        try write("stub", to: lib)

        XCTAssertFalse(bridge.bindShaderPrecompile(candidateLibraries: [lib, tempRoot.appendingPathComponent("missing.dylib")]))
        XCTAssertEqual(resolver.openedPaths, [lib.path])
        XCTAssertFalse(bridge.supportsHeadlessShaderPrecompile)
        XCTAssertNil(bridge.precompileM360Shaders(m360Path: nil, fallbackSeedDir: nil, cacheDir: "/c", titleID: 0))
        XCTAssertFalse(bridge.cancelShaderPrecompile())

        let session = ShaderPrecompileSession(bridge: bridge, request: precompileRequest)
        session.start()
        XCTAssertEqual(session.phase, .unavailable)
        XCTAssertEqual(fakeABILock.withLock { fakePrecompileCalls.count }, 0)
    }

    @MainActor
    func testHeadlessPrecompileErrorCodeBecomesFailure() async {
        let (bridge, _) = precompileBridge()
        bridge.bindShaderPrecompile(candidateLibraries: [])
        fakeABILock.withLock { fakePrecompileResult = -3 }
        let session = ShaderPrecompileSession(bridge: bridge, request: precompileRequest, pollInterval: 0.01)
        session.start()
        await waitFor(session, .failed(Metal360RuntimeBridge.shaderPrecompileErrorDescription(-3)))
        XCTAssertTrue(session.statusText.contains("No shader seed"))
    }

    func testArchiveSummaryReportsDLCsShaderSeedPrebuildAndCover() throws {
        let m360URL = tempRoot.appendingPathComponent("bo2.m360")
        let dlcRoot = "0000000000000000/415608C3/00000002"
        try writeSyntheticM360(
            to: m360URL,
            dlcCount: 2,
            entries: [
                ("game", "default_mp.xex", Data("XEX2".utf8)),
                ("update", "default_mp.xexp", Data("TU2".utf8)),
                ("content", "\(dlcRoot)/PKG_A/a.ff", Data(count: 100)),
                ("content", "\(dlcRoot)/PKG_A/b.ff", Data(count: 50)),
                ("content", "\(dlcRoot)/PKG_B/c.ff", Data(count: 20)),
                ("meta", "shader_seed/415608C3.xsh", Data(count: 30)),
                ("meta", "shader_seed/415608C3.metal.xpso", Data(count: 12)),
                ("meta", "shader_prebuild/415608C3.binarchive", Data(count: 64)),
                ("meta", "cover.png", Data([0x89, 0x50, 0x4E, 0x47])),
            ]
        )
        let summary = try M360HeaderReader.readSummary(at: m360URL)
        XCTAssertEqual(summary.dlcCount, 2)
        XCTAssertEqual(summary.dlcs, [.init(name: "PKG_A", size: 150), .init(name: "PKG_B", size: 20)])
        XCTAssertEqual(summary.updateLabel, "TU2")
        XCTAssertEqual(summary.shaderSeedFileCount, 2)
        XCTAssertEqual(summary.shaderSeedBytes, 42)
        XCTAssertTrue(summary.hasShaderPrebuild)
        XCTAssertEqual(summary.shaderPrebuildBytes, 64)
        XCTAssertTrue(summary.hasCover)
        XCTAssertEqual(summary.totalSize, try M360HeaderReader.readMetadata(at: m360URL).totalSize)
        XCTAssertTrue(summary.summaryLine.hasSuffix("• TU2 • 2 DLCs • Shader Seed Embedded • Shader Prebuild Embedded"))

        let bare = tempRoot.appendingPathComponent("bare.m360")
        try writeSyntheticM360(to: bare, updateLabel: nil, entries: [("game", "default.xex", Data("XEX2".utf8))])
        let bareSummary = try M360HeaderReader.readSummary(at: bare)
        XCTAssertFalse(bareSummary.hasShaderSeed || bareSummary.hasShaderPrebuild || bareSummary.hasCover)
        XCTAssertNil(bareSummary.updateLabel)
        XCTAssertTrue(bareSummary.dlcs.isEmpty)
    }

    func testStorageBreakdownAndLocalArchiveDeleteKeepsSaves() throws {
        let assets = tempRoot.appendingPathComponent("Documents/Metal360/Games", isDirectory: true)
        let support = tempRoot.appendingPathComponent("Documents/Metal360/Saves/bo2", isDirectory: true)
        let savepoints = tempRoot.appendingPathComponent("Documents/Metal360/SaveStates/bo2", isDirectory: true)
        let archive = assets.appendingPathComponent("bo2.m360")
        try fm.createDirectory(at: assets, withIntermediateDirectories: true)
        try Data(count: 4096).write(to: archive)
        try fm.createDirectory(at: support.appendingPathComponent("cache"), withIntermediateDirectories: true)
        try Data(count: 100).write(to: support.appendingPathComponent("cache/shaders.binarchive"))
        try fm.createDirectory(at: support.appendingPathComponent("saves"), withIntermediateDirectories: true)
        try Data(count: 10).write(to: support.appendingPathComponent("saves/profile.sav"))
        try fm.createDirectory(at: savepoints, withIntermediateDirectories: true)
        try Data(count: 5).write(to: savepoints.appendingPathComponent("slot1.rexsp"))

        let breakdown = GameStorageManager.breakdown(archiveURL: archive, supportURL: support, savepointsURL: savepoints)
        XCTAssertEqual(breakdown, GameStorageBreakdown(archiveBytes: 4096, shaderCacheBytes: 100, savesBytes: 15))
        XCTAssertEqual(breakdown.totalBytes, 4211)

        // Files outside Assets (bookmarked iCloud files, bundled data) and symlinks escaping it are refused.
        let external = tempRoot.appendingPathComponent("iCloud/bo2.m360")
        try fm.createDirectory(at: external.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: 8).write(to: external)
        let link = assets.appendingPathComponent("linked.m360")
        try fm.createSymbolicLink(at: link, withDestinationURL: external)
        for url in [external, link, support.appendingPathComponent("saves/profile.sav")] {
            XCTAssertThrowsError(try GameStorageManager.deleteLocalArchive(url, assetsRoot: assets)) { error in
                XCTAssertEqual(error as? GameStorageManager.StorageError, .notALocalCopy(url.lastPathComponent))
            }
        }
        XCTAssertTrue(fm.fileExists(atPath: external.path))

        XCTAssertTrue(GameStorageManager.isLocalArchiveCopy(archive, assetsRoot: assets))
        XCTAssertEqual(try GameStorageManager.deleteLocalArchive(archive, assetsRoot: assets), 4096)
        XCTAssertFalse(fm.fileExists(atPath: archive.path))
        XCTAssertTrue(fm.fileExists(atPath: support.appendingPathComponent("saves/profile.sav").path))
        XCTAssertTrue(fm.fileExists(atPath: support.appendingPathComponent("cache/shaders.binarchive").path))
        XCTAssertTrue(fm.fileExists(atPath: savepoints.appendingPathComponent("slot1.rexsp").path))
        XCTAssertEqual(
            GameStorageManager.breakdown(archiveURL: nil, supportURL: support, savepointsURL: savepoints),
            GameStorageBreakdown(archiveBytes: 0, shaderCacheBytes: 100, savesBytes: 15)
        )
        XCTAssertNotNil(GameStorageManager.availableCapacityBytes(at: tempRoot))
    }

    func testSaveExportImportRoundTripSkipsShaderCache() throws {
        let support = tempRoot.appendingPathComponent("mac/Support/bo2", isDirectory: true)
        let savepoints = tempRoot.appendingPathComponent("mac/Savepoints/bo2", isDirectory: true)
        let profile = Data((0..<4000).map { UInt8($0 % 7) })
        try fm.createDirectory(at: support.appendingPathComponent("content/0000000000000000"), withIntermediateDirectories: true)
        try profile.write(to: support.appendingPathComponent("content/0000000000000000/profile.sav"))
        try fm.createDirectory(at: support.appendingPathComponent("cache"), withIntermediateDirectories: true)
        try Data(count: 2048).write(to: support.appendingPathComponent("cache/shaders.binarchive"))
        try fm.createDirectory(at: savepoints, withIntermediateDirectories: true)
        try Data("snap".utf8).write(to: savepoints.appendingPathComponent("slot1.rexsp"))

        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.year = 2026; components.month = 12; components.day = 14; components.hour = 12
        let zip = try SaveArchiveManager.exportSaves(
            titleID: "415608C3 [Black Ops II]", supportURL: support, savepointsURL: savepoints,
            to: tempRoot.appendingPathComponent("exports"), date: try XCTUnwrap(components.date)
        )
        XCTAssertEqual(zip.lastPathComponent, "415608C3-saves-20261214.zip")

        // Restore on the "other device", over an older save that must be replaced.
        let phoneSupport = tempRoot.appendingPathComponent("phone/Support/bo2", isDirectory: true)
        let phoneSavepoints = tempRoot.appendingPathComponent("phone/Savepoints/bo2", isDirectory: true)
        try fm.createDirectory(at: phoneSupport.appendingPathComponent("content/0000000000000000"), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: phoneSupport.appendingPathComponent("content/0000000000000000/profile.sav"))
        let restored = try SaveArchiveManager.importSaves(
            from: zip, titleID: "415608C3", supportURL: phoneSupport, savepointsURL: phoneSavepoints
        )
        XCTAssertEqual(restored, 2)
        XCTAssertEqual(try Data(contentsOf: phoneSupport.appendingPathComponent("content/0000000000000000/profile.sav")), profile)
        XCTAssertEqual(try Data(contentsOf: phoneSavepoints.appendingPathComponent("slot1.rexsp")), Data("snap".utf8))
        XCTAssertFalse(fm.fileExists(atPath: phoneSupport.appendingPathComponent("cache").path))

        XCTAssertThrowsError(try SaveArchiveManager.importSaves(
            from: zip, titleID: "454107D9", supportURL: phoneSupport, savepointsURL: phoneSavepoints
        )) { error in
            XCTAssertEqual(error as? SaveArchiveManager.ArchiveError, .wrongGame(expected: "454107D9", found: "415608C3"))
        }

        let empty = tempRoot.appendingPathComponent("empty/Support/x", isDirectory: true)
        try fm.createDirectory(at: empty.appendingPathComponent("cache"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try SaveArchiveManager.exportSaves(
            titleID: "41414141", supportURL: empty, savepointsURL: nil, to: tempRoot
        )) { error in
            XCTAssertEqual(error as? SaveArchiveManager.ArchiveError, .nothingToExport)
        }
    }

    func testSaveImportRejectsZipSlipAndWritesNothing() throws {
        XCTAssertEqual(SaveArchiveManager.safeRelativeComponents("./bo2-saves//support/a.sav"), ["bo2-saves", "support", "a.sav"])
        for bad in ["../evil.sav", "support/../../evil.sav", "/etc/evil", "C:\\evil.sav", "support\\..\\..\\evil"] {
            XCTAssertNil(SaveArchiveManager.safeRelativeComponents(bad), bad)
        }

        let support = tempRoot.appendingPathComponent("Support/bo2", isDirectory: true)
        let zip = tempRoot.appendingPathComponent("evil.zip")
        try writeStoredZip([
            ("support/good.sav", Data("good".utf8)),
            ("support/../../../escaped.sav", Data("evil".utf8)),
        ], to: zip)
        XCTAssertThrowsError(try SaveArchiveManager.importSaves(
            from: zip, titleID: "415608C3", supportURL: support, savepointsURL: nil
        )) { error in
            XCTAssertEqual(error as? SaveArchiveManager.ArchiveError, .unsafePath("support/../../../escaped.sav"))
        }
        XCTAssertFalse(fm.fileExists(atPath: support.appendingPathComponent("good.sav").path))
        XCTAssertFalse(fm.fileExists(atPath: tempRoot.appendingPathComponent("escaped.sav").path))

        // A clean hand-made (stored, no top folder) archive imports fine.
        let clean = tempRoot.appendingPathComponent("clean.zip")
        try writeStoredZip([("support/good.sav", Data("PAYLOAD".utf8)), ("support/cache/skip.bin", Data("x".utf8))], to: clean)
        XCTAssertEqual(try SaveArchiveManager.importSaves(from: clean, titleID: "415608C3", supportURL: support, savepointsURL: nil), 1)
        XCTAssertEqual(try Data(contentsOf: support.appendingPathComponent("good.sav")), Data("PAYLOAD".utf8))

        // Corrupt data (CRC mismatch) is rejected.
        var bytes = try Data(contentsOf: clean)
        let payload = try XCTUnwrap(bytes.range(of: Data("PAYLOAD".utf8)))
        bytes.replaceSubrange(payload, with: Data("TAMPERD".utf8))
        try bytes.write(to: clean)
        XCTAssertThrowsError(try SaveArchiveManager.importSaves(from: clean, titleID: "415608C3", supportURL: support, savepointsURL: nil)) { error in
            XCTAssertEqual(error as? SaveArchiveManager.ArchiveError, .invalidArchive("CRC mismatch for support/good.sav"))
        }
    }

    func testAllSavesBackupRoundTripSkipsCachesAndKeepsUnrelatedFiles() throws {
        let support = tempRoot.appendingPathComponent("Documents/Metal360/Saves", isDirectory: true)
        let savepoints = tempRoot.appendingPathComponent("Documents/Metal360/SaveStates", isDirectory: true)
        let files: [String: Data] = [
            "415608C3/content/0000000000000000/profile.sav": Data((0..<5000).map { UInt8($0 % 251) }),
            "415608C3/achievements/415608C3.json": Data(#"{"unlocked":[1,2]}"#.utf8),
            "454107D9/content/E0000/career.sav": Data("career-41".utf8),
        ]
        for (rel, data) in files {
            let url = support.appendingPathComponent(rel)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        try fm.createDirectory(at: support.appendingPathComponent("415608C3/cache"), withIntermediateDirectories: true)
        try Data(count: 64 * 1024).write(to: support.appendingPathComponent("415608C3/cache/shaders.binarchive"))
        try fm.createDirectory(at: savepoints.appendingPathComponent("bo2"), withIntermediateDirectories: true)
        let snap = Data((0..<3000).map { UInt8($0 % 13) })
        try snap.write(to: savepoints.appendingPathComponent("bo2/slot1.rexsp"))

        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.year = 2026; components.month = 12; components.day = 15; components.hour = 9; components.minute = 5
        let zip = try SaveArchiveManager.exportAllSaves(
            supportRoot: support, savepointsRoot: savepoints,
            to: tempRoot.appendingPathComponent("exports"), date: try XCTUnwrap(components.date))
        XCTAssertEqual(zip.lastPathComponent, "Metal360-Saves-20261215-0905.zip")
        XCTAssertLessThan(GameStorageManager.fileSize(at: zip), 32 * 1024, "the shader cache must not be in the backup")

        // Wipe the saves (app deleted / re-signed), keep one unrelated file that must survive the restore.
        try fm.removeItem(at: support)
        try fm.removeItem(at: savepoints)
        let unrelated = support.appendingPathComponent("4D5307E6/content/other.sav")
        try fm.createDirectory(at: unrelated.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("keep me".utf8).write(to: unrelated)

        XCTAssertEqual(try SaveArchiveManager.restoreAllSaves(from: zip, supportRoot: support, savepointsRoot: savepoints), 4)
        for (rel, data) in files {
            XCTAssertEqual(try Data(contentsOf: support.appendingPathComponent(rel)), data, rel)
        }
        XCTAssertEqual(try Data(contentsOf: savepoints.appendingPathComponent("bo2/slot1.rexsp")), snap)
        XCTAssertEqual(try Data(contentsOf: unrelated), Data("keep me".utf8))
        XCTAssertFalse(fm.fileExists(atPath: support.appendingPathComponent("415608C3/cache").path))

        let empty = tempRoot.appendingPathComponent("empty", isDirectory: true)
        try fm.createDirectory(at: empty.appendingPathComponent("Support/415608C3/cache"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try SaveArchiveManager.exportAllSaves(
            supportRoot: empty.appendingPathComponent("Support"), savepointsRoot: empty.appendingPathComponent("Savepoints"), to: empty
        )) { XCTAssertEqual($0 as? SaveArchiveManager.ArchiveError, .nothingToExport) }
    }

    func testAllSavesRestoreRejectsZipSlipAndIgnoresCache() throws {
        let support = tempRoot.appendingPathComponent("Support", isDirectory: true)
        let savepoints = tempRoot.appendingPathComponent("Savepoints", isDirectory: true)
        for evil in ["Support/415608C3/../../../escaped.sav", "/Support/415608C3/abs.sav", "Savepoints\\..\\..\\escaped.sav"] {
            let zip = tempRoot.appendingPathComponent("evil.zip")
            try writeStoredZip([("Support/415608C3/good.sav", Data("good".utf8)), (evil, Data("evil".utf8))], to: zip)
            XCTAssertThrowsError(try SaveArchiveManager.restoreAllSaves(from: zip, supportRoot: support, savepointsRoot: savepoints)) {
                XCTAssertEqual($0 as? SaveArchiveManager.ArchiveError, .unsafePath(evil))
            }
            XCTAssertFalse(fm.fileExists(atPath: support.path), "nothing is written when any entry is unsafe")
            XCTAssertFalse(fm.fileExists(atPath: tempRoot.appendingPathComponent("escaped.sav").path))
        }

        // Hand-made archive without the top folder: cache entries and unknown folders are ignored.
        let clean = tempRoot.appendingPathComponent("clean.zip")
        try writeStoredZip([
            ("Support/415608C3/good.sav", Data("good".utf8)),
            ("Support/415608C3/cache/shaders.bin", Data("cache".utf8)),
            ("Assets/415608C3.m360", Data("no".utf8)),
            ("Savepoints/bo2/slot.rexsp", Data("snap".utf8)),
        ], to: clean)
        XCTAssertEqual(try SaveArchiveManager.restoreAllSaves(from: clean, supportRoot: support, savepointsRoot: savepoints), 2)
        XCTAssertFalse(fm.fileExists(atPath: support.appendingPathComponent("415608C3/cache").path))

        let junk = tempRoot.appendingPathComponent("junk.zip")
        try writeStoredZip([("readme.txt", Data("hi".utf8))], to: junk)
        XCTAssertThrowsError(try SaveArchiveManager.restoreAllSaves(from: junk, supportRoot: support, savepointsRoot: savepoints)) {
            XCTAssertEqual($0 as? SaveArchiveManager.ArchiveError, .invalidArchive("no Support/ or Savepoints/ files"))
        }
    }

    /// Minimal stored-only zip writer so tests can craft hostile entry names.
    private func writeStoredZip(_ files: [(name: String, data: Data)], to url: URL) throws {
        func le16(_ v: Int) -> Data { withUnsafeBytes(of: UInt16(v).littleEndian) { Data($0) } }
        func le32(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(v).littleEndian) { Data($0) } }
        var out = Data()
        var central = Data()
        for file in files {
            let name = Data(file.name.utf8)
            let crc = Int(M360HeaderReader.crc32(file.data))
            let offset = out.count
            out += le32(0x0403_4B50) + le16(20) + le16(0) + le16(0) + le16(0) + le16(0)
            out += le32(crc) + le32(file.data.count) + le32(file.data.count) + le16(name.count) + le16(0) + name + file.data
            central += le32(0x0201_4B50) + le16(20) + le16(20) + le16(0) + le16(0) + le16(0) + le16(0)
            central += le32(crc) + le32(file.data.count) + le32(file.data.count) + le16(name.count)
            central += le16(0) + le16(0) + le16(0) + le16(0) + le32(0) + le32(offset) + name
        }
        let cdOffset = out.count
        out += central
        out += le32(0x0605_4B50) + le16(0) + le16(0) + le16(files.count) + le16(files.count)
        out += le32(central.count) + le32(cdOffset) + le16(0)
        try out.write(to: url)
    }
}
