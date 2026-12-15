// SPDX-License-Identifier: 0BSD

import XCTest
@testable import Metal360LauncherCore

private let fakeVMRun: RexIOSRunTitleFunction = { _, _ in 42 }
private let fakeGetFps: Metal360RuntimeBridge.RuntimeGetFpsFunction = { out in
    guard let raw = out else { return }
    let out = raw.assumingMemoryBound(to: RexFpsTelemetry.self)
    out.pointee.gameFps = 30
    out.pointee.displayFps = 60
    out.pointee.frameGenActive = 1
    out.pointee.upscaleActive = 1
    out.pointee.frameCount = 9
}
private let fakeGetFpsEmpty: Metal360RuntimeBridge.RuntimeGetFpsFunction = { _ in }

private final class VMResolver: RuntimeSymbolResolving, @unchecked Sendable {
    var symbols: [String: UnsafeMutableRawPointer] = [:]
    var afterOpen: [String: UnsafeMutableRawPointer] = [:]
    var opened: [String] = []
    func openLibrary(atPath path: String) -> Bool { opened.append(path); symbols.merge(afterOpen) { $1 }; return true }
    func resolve(_ symbol: String) -> UnsafeMutableRawPointer? { symbols[symbol] }
}

final class UniversalVMTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("metal360-vm-tests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    private var layout: Metal360IOSLayout {
        Metal360IOSLayout(appBundleURL: root.appendingPathComponent("App.app"), documentsURL: root.appendingPathComponent("Documents"))
    }

    /// Minimal valid `.m360` (header + JSON TOC, no payload).
    private func writeM360(to url: URL, titleID: String, name: String) throws {
        let align = 4096
        var buf = Data(count: align)
        let toc = try JSONSerialization.data(withJSONObject: [
            "version": 1, "game_id": "g", "title_id": titleID, "display_name": name,
            "disc_count": 1, "mounts": ["game"], "dlc_count": 0, "entries": [[String: Any]](),
        ] as [String: Any], options: [.sortedKeys])
        buf.append(toc)
        func put(_ off: Int, _ v: UInt64, _ n: Int) { for i in 0..<n { buf[off + i] = UInt8((v >> UInt64(i * 8)) & 0xFF) } }
        buf.replaceSubrange(0..<4, with: [0x4D, 0x33, 0x36, 0x30])
        put(4, 1, 2); put(6, 0, 2)
        put(8, UInt64(align), 8); put(16, UInt64(toc.count), 8)
        put(24, UInt64(M360HeaderReader.crc32(toc)), 4); put(28, UInt64(align), 4)
        put(32, UInt64(buf.count), 8)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try buf.write(to: url)
    }

    private func entry(vmOnly: Bool, titleID: String = "4D5307E6") -> GameEntry {
        let l = layout
        return GameEntry(
            gameID: titleID, titleId: titleID, displayName: "Peggle Nights", bundleIdentifier: "x.\(titleID)", version: "1",
            source: .iOSModule(
                manifestURL: l.gameModulesURL.appendingPathComponent("\(titleID)/GameModule.json"),
                dylibURL: l.frameworksURL.appendingPathComponent("libgame_\(titleID).dylib"),
                assetsURL: l.assetsRootURL.appendingPathComponent("\(titleID).m360"),
                assetsImported: true),
            universalVMOnly: vmOnly)
    }

    private func bundleAOT(id: String, titleID: String) throws {
        let l = layout
        let manifest = IOSGameModuleManifest(id: id, titleId: titleID, displayName: "Bundled", dylibName: "libgame_\(id).dylib")
        let url = l.gameModulesURL.appendingPathComponent("\(id)/GameModule.json")
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(manifest).write(to: url)
        try fm.createDirectory(at: l.frameworksURL, withIntermediateDirectories: true)
        try Data("stub".utf8).write(to: l.frameworksURL.appendingPathComponent("libgame_\(id).dylib"))
    }

    // MARK: Planning

    func testUnknownM360FallsBackToUniversalVM() throws {
        let plan = try IOSGameLaunchPlanner(layout: layout).plan(for: entry(vmOnly: true), universalVMAvailable: true)
        XCTAssertEqual(plan.executionKind, .universalVM)
        XCTAssertEqual(plan.entrySymbol, "rex_ios_run_title_vm")
        XCTAssertEqual(plan.dylibURL.lastPathComponent, "librexppc-vm.dylib")
        XCTAssertTrue(plan.arguments.contains { $0.hasPrefix("--user_data_root=") })
        XCTAssertTrue(plan.arguments.contains { $0.hasPrefix("--cache_root=") })
        XCTAssertTrue(plan.arguments.contains { $0.hasPrefix("--game_data_root=") && $0.hasSuffix("4D5307E6.m360") })
        XCTAssertTrue(plan.launchModules.isEmpty)
    }

    func testVMPlanEmitsGuestRefreshRate() throws {
        let planner = IOSGameLaunchPlanner(layout: layout)
        let key = LauncherSettings.refreshRateEnvKey
        XCTAssertEqual(try planner.plan(for: entry(vmOnly: true), universalVMAvailable: true).environment[key], "60")
        var settings = LauncherSettings(guestRefreshRate: .hz120)
        XCTAssertEqual(try planner.plan(for: entry(vmOnly: true), settings: settings, universalVMAvailable: true).environment[key], "120")
        settings.gameOverrides["4D5307E6"] = PerGameSettingsOverride(guestRefreshRate: .hz60)
        XCTAssertEqual(try planner.plan(for: entry(vmOnly: true), settings: settings, universalVMAvailable: true).environment[key], "60")
    }

    func testUnknownM360WithoutVMEngineThrows() {
        XCTAssertThrowsError(try IOSGameLaunchPlanner(layout: layout).plan(for: entry(vmOnly: true), universalVMAvailable: false)) {
            XCTAssertEqual($0 as? IOSGameSessionError, .universalVMUnavailable)
        }
    }

    func testBundledGameDefaultsToNativeAOTAndHonorsVMOverride() throws {
        try bundleAOT(id: "nfsmw", titleID: "454107D9")
        var game = entry(vmOnly: false, titleID: "454107D9")
        // Re-point the entry at the bundled module's real paths.
        game = GameEntry(
            gameID: "nfsmw", titleId: "454107D9", displayName: "Bundled", bundleIdentifier: "x", version: "1",
            source: .iOSModule(
                manifestURL: layout.gameModulesURL.appendingPathComponent("nfsmw/GameModule.json"),
                dylibURL: layout.frameworksURL.appendingPathComponent("libgame_nfsmw.dylib"),
                assetsURL: layout.assetsRootURL.appendingPathComponent("454107D9.m360"), assetsImported: true))
        let planner = IOSGameLaunchPlanner(layout: layout)
        let auto = try planner.plan(for: game, universalVMAvailable: true)
        XCTAssertEqual(auto.executionKind, .nativeAOT)
        XCTAssertEqual(auto.entrySymbol, "rex_ios_run_title")

        var settings = LauncherSettings()
        settings.gameOverrides["454107D9"] = PerGameSettingsOverride(executionMode: .universalVM)
        let vm = try planner.plan(for: game, settings: settings, universalVMAvailable: true)
        XCTAssertEqual(vm.executionKind, .universalVM)
        XCTAssertEqual(vm.entrySymbol, "rex_ios_run_title_vm")
        XCTAssertThrowsError(try planner.plan(for: game, settings: settings, universalVMAvailable: false))
    }

    private func bundledGame() throws -> GameEntry {
        try bundleAOT(id: "nfsmw", titleID: "454107D9")
        return GameEntry(
            gameID: "nfsmw", titleId: "454107D9", displayName: "Bundled", bundleIdentifier: "x", version: "1",
            source: .iOSModule(
                manifestURL: layout.gameModulesURL.appendingPathComponent("nfsmw/GameModule.json"),
                dylibURL: layout.frameworksURL.appendingPathComponent("libgame_nfsmw.dylib"),
                assetsURL: layout.assetsRootURL.appendingPathComponent("454107D9.m360"), assetsImported: true))
    }

    func testGlobalForceVMRoutesBundledGameToVMAndAutoKeepsAOT() throws {
        let game = try bundledGame()
        let planner = IOSGameLaunchPlanner(layout: layout)

        let forced = try planner.plan(
            for: game, settings: LauncherSettings(executionEngine: .forceUniversalVM), universalVMAvailable: true)
        XCTAssertEqual(forced.executionKind, .universalVM)
        XCTAssertEqual(forced.entrySymbol, "rex_ios_run_title_vm")
        XCTAssertEqual(forced.dylibURL.lastPathComponent, "librexppc-vm.dylib")
        XCTAssertNil(forced.executionNote)

        let auto = try planner.plan(for: game, settings: LauncherSettings(executionEngine: .auto), universalVMAvailable: true)
        XCTAssertEqual(auto.executionKind, .nativeAOT)
        XCTAssertEqual(auto.dylibURL.lastPathComponent, "libgame_nfsmw.dylib")
    }

    func testGlobalForceVMFallsBackToAOTWithNoteWhenVMMissing() throws {
        let game = try bundledGame()
        let plan = try IOSGameLaunchPlanner(layout: layout).plan(
            for: game, settings: LauncherSettings(executionEngine: .forceUniversalVM), universalVMAvailable: false)
        XCTAssertEqual(plan.executionKind, .nativeAOT)
        XCTAssertNotNil(plan.executionNote)
    }

    func testPerGameOverrideBeatsGlobalForceVM() throws {
        let game = try bundledGame()
        var settings = LauncherSettings(executionEngine: .forceUniversalVM)
        settings.gameOverrides["454107D9"] = PerGameSettingsOverride(executionMode: .nativeAOT)
        let plan = try IOSGameLaunchPlanner(layout: layout).plan(for: game, settings: settings, universalVMAvailable: true)
        XCTAssertEqual(plan.executionKind, .nativeAOT)
    }

    func testExecutionEngineSettingCodable() throws {
        XCTAssertEqual(LauncherSettings().executionEngine, .auto)
        // Settings saved before the toggle existed, and unknown values, decode to .auto.
        let old = try JSONDecoder().decode(LauncherSettings.self, from: Data(#"{"hapticsEnabled":false}"#.utf8))
        XCTAssertEqual(old.executionEngine, .auto)
        XCTAssertFalse(old.hapticsEnabled)
        let bogus = try JSONDecoder().decode(LauncherSettings.self, from: Data(#"{"executionEngine":"warp"}"#.utf8))
        XCTAssertEqual(bogus.executionEngine, .auto)
        let round = try JSONDecoder().decode(
            LauncherSettings.self, from: JSONEncoder().encode(LauncherSettings(executionEngine: .forceUniversalVM)))
        XCTAssertEqual(round.executionEngine, .forceUniversalVM)
        XCTAssertEqual(ExecutionEngineMode.allCases.map(\.label), ["Auto (AOT + VM Fallback)", "Force Zero-JIT VM"])
    }

    func testResolveExecutionMatrix() {
        typealias P = IOSGameLaunchPlanner
        XCTAssertEqual(P.resolveExecution(mode: .auto, aotBundled: true, universalVMAvailable: true), .nativeAOT)
        XCTAssertEqual(P.resolveExecution(mode: .auto, aotBundled: false, universalVMAvailable: true), .universalVM)
        XCTAssertNil(P.resolveExecution(mode: .auto, aotBundled: false, universalVMAvailable: false))
        XCTAssertNil(P.resolveExecution(mode: .nativeAOT, aotBundled: false, universalVMAvailable: true))
        XCTAssertEqual(P.resolveExecution(mode: .universalVM, aotBundled: true, universalVMAvailable: true), .universalVM)
    }

    func testLegacySettingsDecodeWithoutExecutionMode() throws {
        let legacy = #"{"showFPS":true,"frameGeneration":false}"#
        let decoded = try JSONDecoder().decode(PerGameSettingsOverride.self, from: Data(legacy.utf8))
        XCTAssertNil(decoded.executionMode)
        XCTAssertEqual(decoded.showFPS, true)
        let bogus = try JSONDecoder().decode(PerGameSettingsOverride.self, from: Data(#"{"executionMode":"warp"}"#.utf8))
        XCTAssertNil(bogus.executionMode)
        let round = try JSONDecoder().decode(
            PerGameSettingsOverride.self, from: JSONEncoder().encode(PerGameSettingsOverride(executionMode: .nativeAOT)))
        XCTAssertEqual(round.executionMode, .nativeAOT)
        XCTAssertFalse(round.isEmpty)
    }

    // MARK: Scanner

    func testScannerSurfacesUnknownM360AsVMOnlyCardAndSkipsKnownTitles() throws {
        try bundleAOT(id: "nfsmw", titleID: "454107D9")
        try writeM360(to: layout.assetsRootURL.appendingPathComponent("peggle.m360"), titleID: "4D5307E6", name: "Peggle Nights")
        try writeM360(to: layout.assetsRootURL.appendingPathComponent("nfs.m360"), titleID: "454107D9", name: "NFS")
        func scan(_ vm: Bool) -> [GameEntry] {
            LauncherLibraryScanner().scanIOSModules(
                modulesDirectory: layout.gameModulesURL, frameworksDirectory: layout.frameworksURL,
                documentsDirectory: layout.documentsURL, includeUniversalVMArchives: vm)
        }
        XCTAssertEqual(scan(false).map(\.gameID), ["nfsmw"])
        let games = scan(true)
        XCTAssertEqual(Set(games.map(\.gameID)), ["nfsmw", "4D5307E6"])
        let vmGame = try XCTUnwrap(games.first { $0.gameID == "4D5307E6" })
        XCTAssertTrue(vmGame.isUniversalVMOnly)
        XCTAssertEqual(vmGame.displayName, "Peggle Nights")
        XCTAssertEqual(games.first { $0.gameID == "nfsmw" }?.isUniversalVMOnly, false)
        XCTAssertTrue(vmGame.source.isReadyToLaunch)
    }

    // MARK: Bridge

    func testBridgeBindsUniversalVMOnDemandAndRuns() throws {
        let lib = root.appendingPathComponent("librexppc-vm.dylib")
        try Data("x".utf8).write(to: lib)
        let resolver = VMResolver()
        resolver.afterOpen[Metal360RuntimeSymbol.iosRunTitleVM] = unsafeBitCast(fakeVMRun, to: UnsafeMutableRawPointer.self)
        let bridge = Metal360RuntimeBridge(resolver: resolver)
        XCTAssertFalse(bridge.isUniversalVMAvailable)
        XCTAssertNil(bridge.runTitleVM(argv: ["x"]))
        XCTAssertFalse(bridge.bindUniversalVM(candidateLibraries: [root.appendingPathComponent("missing.dylib")]))
        XCTAssertTrue(bridge.bindUniversalVM(candidateLibraries: [lib]))
        XCTAssertEqual(resolver.opened, [lib.path])
        XCTAssertTrue(bridge.isUniversalVMAvailable)
        XCTAssertEqual(bridge.runTitleVM(argv: ["g", "--a=b"]), 42)
    }

    // MARK: Framework / dylib layouts

    func testLibraryURLsListFrameworkLayoutThenDylib() {
        let frameworks = root.appendingPathComponent("Frameworks", isDirectory: true)
        let urls = Metal360RuntimeBridge.libraryURLs(named: "librexppc-vm.dylib", in: frameworks)
        XCTAssertEqual(urls.map { $0.path.replacingOccurrences(of: frameworks.path + "/", with: "") },
                       ["rexppc-vm.framework/rexppc-vm", "librexppc-vm.dylib"])
    }

    func testResolveLibraryPrefersWhicheverLayoutExists() throws {
        let frameworks = root.appendingPathComponent("Frameworks", isDirectory: true)
        let bundleDir = frameworks.appendingPathComponent("rexbase.framework", isDirectory: true)
        try fm.createDirectory(at: bundleDir, withIntermediateDirectories: true)
        let name = Metal360RuntimeBridge.engineBaseLibraryName
        // Neither exists: falls back to the loose dylib path (so the "missing" error names a real file).
        XCTAssertEqual(Metal360RuntimeBridge.resolveLibrary(named: name, in: frameworks).lastPathComponent, name)
        let dylib = frameworks.appendingPathComponent(name)
        try Data("x".utf8).write(to: dylib)
        XCTAssertEqual(Metal360RuntimeBridge.resolveLibrary(named: name, in: frameworks), dylib)
        let binary = bundleDir.appendingPathComponent("rexbase")
        try Data("x".utf8).write(to: binary)
        XCTAssertEqual(Metal360RuntimeBridge.resolveLibrary(named: name, in: frameworks), binary)
    }

    func testBridgeBindsUniversalVMFromFrameworkBundle() throws {
        let frameworks = root.appendingPathComponent("Frameworks", isDirectory: true)
        let binary = Metal360RuntimeBridge.libraryURLs(named: Metal360RuntimeBridge.enginePpcVmLibraryName, in: frameworks)[0]
        try fm.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: binary)
        let resolver = VMResolver()
        resolver.afterOpen[Metal360RuntimeSymbol.iosRunTitleVM] = unsafeBitCast(fakeVMRun, to: UnsafeMutableRawPointer.self)
        let bridge = Metal360RuntimeBridge(resolver: resolver)
        let candidates = Metal360RuntimeBridge.libraryURLs(named: Metal360RuntimeBridge.enginePpcVmLibraryName, in: frameworks)
        XCTAssertTrue(bridge.bindUniversalVM(candidateLibraries: candidates))
        XCTAssertEqual(resolver.opened, [binary.path])
    }

    // MARK: FPS telemetry

    func testRexFpsTelemetryLayoutMatchesCABI() {
        XCTAssertEqual(MemoryLayout<RexFpsTelemetry>.size, 24)
        XCTAssertEqual(MemoryLayout<RexFpsTelemetry>.alignment, 8)
        XCTAssertEqual(MemoryLayout<RexFpsTelemetry>.offset(of: \.frameGenActive), 12)
        XCTAssertEqual(MemoryLayout<RexFpsTelemetry>.offset(of: \.frameCount), 16)
    }

    func testBridgeReadsLiveFpsAndIsNilWhenUnbound() {
        XCTAssertNil(Metal360RuntimeBridge(resolver: VMResolver()).liveFpsTelemetry())
        let resolver = VMResolver()
        resolver.symbols[Metal360RuntimeSymbol.runtimeGetFps] = unsafeBitCast(fakeGetFps, to: UnsafeMutableRawPointer.self)
        let bridge = Metal360RuntimeBridge(resolver: resolver)
        bridge.bindResolvedSymbols()
        let fps = bridge.liveFpsTelemetry()
        XCTAssertEqual(fps, LiveFpsTelemetry(gameFps: 30, displayFps: 60, frameTimeMs: 0, frameGenActive: true, upscaleActive: true, frameCount: 9))
        let emptyResolver = VMResolver()
        emptyResolver.symbols[Metal360RuntimeSymbol.runtimeGetFps] = unsafeBitCast(fakeGetFpsEmpty, to: UnsafeMutableRawPointer.self)
        let emptyBridge = Metal360RuntimeBridge(resolver: emptyResolver)
        emptyBridge.bindResolvedSymbols()
        XCTAssertNil(emptyBridge.liveFpsTelemetry())
    }

    func testPillText() {
        let gen = LiveFpsTelemetry(gameFps: 30, displayFps: 60, frameGenActive: true)
        let plain = LiveFpsTelemetry(gameFps: 60, displayFps: 60)
        XCTAssertEqual(LiveFpsTelemetry.pillText(fps: gen, headroom: 4.6), "30→60 FPS")
        XCTAssertEqual(LiveFpsTelemetry.pillText(fps: gen, headroom: nil), "30→60 FPS")
        XCTAssertEqual(LiveFpsTelemetry.pillText(fps: plain, headroom: 4.6), "60 FPS")
        XCTAssertNil(LiveFpsTelemetry.pillText(fps: nil, headroom: 4.6))
        XCTAssertNil(LiveFpsTelemetry.pillText(fps: LiveFpsTelemetry(gameFps: 0, displayFps: 0), headroom: 4.6))
        XCTAssertNil(LiveFpsTelemetry.pillText(fps: nil, headroom: nil))
    }

    func testDiagnosticsServerFpsLabelAndJSONKeys() throws {
        let snap = LiveFpsSnapshot(from: LiveFpsTelemetry(gameFps: 30, displayFps: 60, frameGenActive: true, upscaleActive: true))
        XCTAssertEqual(LocalDiagnosticsServer.fpsLabel(snap), "30→60 FPS · MFX")
        let json = String(decoding: try JSONEncoder().encode(snap), as: UTF8.self)
        for key in ["game_fps", "display_fps", "frame_gen_active", "upscale_active"] { XCTAssertTrue(json.contains(key), key) }
    }
}
