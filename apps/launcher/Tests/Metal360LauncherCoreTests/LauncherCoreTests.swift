// SPDX-License-Identifier: 0BSD

import Foundation
import Metal360LauncherCore
import XCTest

final class LauncherCoreTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("metal360-launcher-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    // MARK: - Helpers

    @discardableResult
    private func makeFixtureApp(
        in launchersDir: URL,
        bundleName: String,
        plist: [String: Any],
        createExecutable: Bool = true,
        executablePermissions: Int = 0o755,
        iconFileName: String? = nil
    ) throws -> URL {
        let fm = FileManager.default
        let appURL = launchersDir.appendingPathComponent("\(bundleName).app", isDirectory: true)
        let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        let resources = contents.appendingPathComponent("Resources", isDirectory: true)
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)

        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contents.appendingPathComponent("Info.plist"))

        if createExecutable, let exeName = plist["CFBundleExecutable"] as? String {
            let exeURL = macOS.appendingPathComponent(exeName)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: exeURL)
            try fm.setAttributes([.posixPermissions: executablePermissions], ofItemAtPath: exeURL.path)
        }

        if let iconFileName {
            try Data("fixture-icon".utf8).write(to: resources.appendingPathComponent(iconFileName))
        }

        return appURL
    }

    private func writeMinimalM360(to url: URL, gameID: String, titleID: String, displayName: String) throws {
        let align = 4096
        var buf = Data(count: align)
        let payload = Data("XEX2".utf8)
        let payloadOffset = buf.count
        buf.append(payload)
        let tocOffset = ((buf.count + align - 1) / align) * align
        if tocOffset > buf.count { buf.append(Data(count: tocOffset - buf.count)) }
        let tocObj: [String: Any] = [
            "version": 1,
            "game_id": gameID,
            "title_id": titleID,
            "display_name": displayName,
            "disc_count": 1,
            "mounts": ["game"],
            "dlc_count": 0,
            "entries": [["mount": "game", "path": "default.xex", "offset": payloadOffset, "size": payload.count]],
        ]
        let tocData = try JSONSerialization.data(withJSONObject: tocObj, options: [.sortedKeys])
        let crc = M360HeaderReader.crc32(tocData)
        buf.append(tocData)
        let totalSize = UInt64(buf.count)
        buf[0] = 0x4D; buf[1] = 0x33; buf[2] = 0x36; buf[3] = 0x30
        buf[4] = 1; buf[5] = 0; buf[6] = 0; buf[7] = 0
        for i in 0..<8 { buf[8 + i] = UInt8((UInt64(tocOffset) >> UInt64(i * 8)) & 0xFF) }
        for i in 0..<8 { buf[16 + i] = UInt8((UInt64(tocData.count) >> UInt64(i * 8)) & 0xFF) }
        for i in 0..<4 { buf[24 + i] = UInt8((crc >> UInt32(i * 8)) & 0xFF) }
        for i in 0..<4 { buf[28 + i] = UInt8((UInt32(align) >> UInt32(i * 8)) & 0xFF) }
        for i in 0..<8 { buf[32 + i] = UInt8((totalSize >> UInt64(i * 8)) & 0xFF) }
        try buf.write(to: url)
    }

    // MARK: - Tests

    func testScanMacOSLibraryFindsValidBundlesAndIgnoresInvalid() throws {
        let launchersDir = tempRoot.appendingPathComponent("Launchers", isDirectory: true)
        let supportDir = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: launchersDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)

        // Valid game #1 (custom support name + build stamp + icon)
        try makeFixtureApp(
            in: launchersDir,
            bundleName: "Zephyr Racer",
            plist: [
                "CFBundleDisplayName": "Zephyr Racer",
                "CFBundleExecutable": "ZephyrRacer",
                "CFBundleIdentifier": "io.metal360.test.zephyr",
                "CFBundleShortVersionString": "1.2.0",
                "CFBundleIconFile": "AppIcon",
                "Metal360Game": "zephyr",
                "Metal360TitleID": "5A455048 [Zephyr Racer]",
                "Metal360Build": "{\"rev\":\"abc123\",\"sdk\":\"0.11\"}",
            ],
            iconFileName: "AppIcon.icns"
        )

        // Valid game #2 (support name falls back to Metal360Game)
        try makeFixtureApp(
            in: launchersDir,
            bundleName: "Alpine Rally",
            plist: [
                "CFBundleName": "Alpine Rally",
                "CFBundleExecutable": "AlpineRally",
                "CFBundleIdentifier": "io.metal360.test.alpine",
                "CFBundleVersion": "0.9.4",
                "Metal360Game": "alpine",
            ]
        )

        // Non-Metal360 bundle (should be ignored)
        try makeFixtureApp(
            in: launchersDir,
            bundleName: "Legacy Helper",
            plist: [
                "CFBundleName": "Legacy Helper",
                "CFBundleExecutable": "LegacyHelper",
                "CFBundleIdentifier": "io.example.legacy",
            ]
        )

        // Broken bundle with non-executable binary (should be ignored)
        try makeFixtureApp(
            in: launchersDir,
            bundleName: "Broken Game",
            plist: [
                "CFBundleName": "Broken Game",
                "CFBundleExecutable": "BrokenGame",
                "Metal360Game": "broken",
            ],
            createExecutable: true,
            executablePermissions: 0o644
        )

        let scanner = LauncherLibraryScanner()
        let games = scanner.scanMacOSLibrary(
            launchersDirectory: launchersDir,
            applicationSupportDirectory: supportDir
        )

        XCTAssertEqual(games.count, 2)
        XCTAssertEqual(games[0].displayName, "Alpine Rally")
        XCTAssertEqual(games[0].gameID, "alpine")
        XCTAssertEqual(games[0].titleKey, "alpine")   // no title id: the game id keys the support folder
        XCTAssertEqual(games[0].version, "0.9.4")

        XCTAssertEqual(games[1].displayName, "Zephyr Racer")
        XCTAssertEqual(games[1].gameID, "zephyr")
        XCTAssertEqual(games[1].titleKey, "5A455048")
        XCTAssertEqual(games[1].titleId, "5A455048")
        XCTAssertEqual(games[1].buildStamp["rev"], "abc123")
        if case .macOSBundle(_, _, let iconURL) = games[1].source {
            XCTAssertEqual(iconURL?.lastPathComponent, "AppIcon.icns")
        } else {
            XCTFail("Expected macOSBundle source")
        }
    }

    func testScanSaveStatesFindsRexspAndSidecarMetadata() throws {
        let launchersDir = tempRoot.appendingPathComponent("Launchers", isDirectory: true)
        let supportDir = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
        let savepointsDir = supportDir
            .appendingPathComponent("5A455048", isDirectory: true)
            .appendingPathComponent("savepoints", isDirectory: true)
        try FileManager.default.createDirectory(at: launchersDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: savepointsDir, withIntermediateDirectories: true)

        try makeFixtureApp(
            in: launchersDir,
            bundleName: "Zephyr Racer",
            plist: [
                "CFBundleDisplayName": "Zephyr Racer",
                "CFBundleExecutable": "ZephyrRacer",
                "Metal360Game": "zephyr",
                "Metal360TitleID": "5A455048 [Zephyr Racer]",
            ]
        )

        let olderURL = savepointsDir.appendingPathComponent("checkpoint_1.rexsp")
        let newerURL = savepointsDir.appendingPathComponent("finish_line.rexsp")
        let ignoredURL = savepointsDir.appendingPathComponent("notes.txt")
        let sidecarURL = savepointsDir.appendingPathComponent("finish_line.json")

        try Data(repeating: 0xAB, count: 1024).write(to: olderURL)
        try Data(repeating: 0xCD, count: 2048).write(to: newerURL)
        try Data("ignore me".utf8).write(to: ignoredURL)
        try Data("{\"scene\":\"Final Lap\"}".utf8).write(to: sidecarURL)

        let olderDate = Date(timeIntervalSince1970: 1_700_000_000)
        let newerDate = Date(timeIntervalSince1970: 1_700_005_000)
        try FileManager.default.setAttributes([.modificationDate: olderDate], ofItemAtPath: olderURL.path)
        try FileManager.default.setAttributes([.modificationDate: newerDate], ofItemAtPath: newerURL.path)

        let games = LauncherLibraryScanner().scanMacOSLibrary(
            launchersDirectory: launchersDir,
            applicationSupportDirectory: supportDir
        )

        XCTAssertEqual(games.count, 1)
        let saves = games[0].saveStates
        XCTAssertEqual(saves.count, 2)
        XCTAssertEqual(saves[0].name, "finish_line")
        XCTAssertEqual(saves[0].sceneLabel, "Final Lap")
        XCTAssertEqual(saves[0].sizeBytes, 2048)
        XCTAssertEqual(saves[1].name, "checkpoint_1")
        XCTAssertNil(saves[1].sceneLabel)
    }

    func testLaunchSpecBuilderSoloAndSaveStateResume() throws {
        let game = GameEntry(
            gameID: "zephyr",
            displayName: "Zephyr Racer",
            bundleIdentifier: "io.metal360.test.zephyr",
            version: "1.0.0",
            source: .macOSBundle(
                bundleURL: tempRoot.appendingPathComponent("Zephyr.app"),
                executableURL: tempRoot.appendingPathComponent("Zephyr.app/Contents/MacOS/Zephyr"),
                iconURL: nil
            )
        )
        let save = SaveStateEntry(
            gameID: "zephyr",
            titleKey: "5A455048",
            name: "slot1",
            fileURL: tempRoot.appendingPathComponent("slot1.rexsp"),
            sizeBytes: 4096,
            modifiedAt: Date()
        )

        var settings = LauncherSettings()
        settings.video = VideoDefaults(fullscreen: true, vsync: true, renderScale: 1.5, showFPS: true)
        settings.performanceProfile = .quiet

        let builder = LaunchSpecBuilder()
        let soloSpec = try builder.build(game: game, mode: .solo(saveState: nil), settings: settings)
        XCTAssertEqual(soloSpec.environment["METAL360_NO_DIALOG"], "1")
        XCTAssertEqual(soloSpec.environment["REX_UI_FULLSCREEN"], "true")
        XCTAssertEqual(soloSpec.environment["REX_GPU_VSYNC"], "true")
        XCTAssertEqual(soloSpec.environment["REX_RENDER_SCALE"], "1.50")
        XCTAssertEqual(soloSpec.environment["REX_CVAR_UI_SHOW_FPS"], "true")
        XCTAssertEqual(soloSpec.environment["REX_UI_SHOW_FPS"], "true")
        XCTAssertEqual(soloSpec.arguments, ["--ui.show_fps=true"])
        XCTAssertEqual(soloSpec.environment["METAL360_QUIET_MODE"], "1")
        XCTAssertNil(soloSpec.environment["REX_SPLIT_SCREEN_COPIES"])
        XCTAssertNil(soloSpec.environment["REX_KERNEL_LOAD_SAVEPOINT"])

        // Legacy persisted VideoDefaults without showFPS key still decodes cleanly as false.
        let legacyJSON = Data("{\"fullscreen\":false,\"vsync\":true,\"renderScale\":1.0}".utf8)
        let decodedLegacy = try JSONDecoder().decode(VideoDefaults.self, from: legacyJSON)
        XCTAssertFalse(decodedLegacy.showFPS)

        let resumeSpec = try builder.build(game: game, mode: .solo(saveState: save), settings: settings)
        XCTAssertEqual(resumeSpec.environment["REX_KERNEL_LOAD_SAVEPOINT"], save.fileURL.path)
    }

    func testLaunchSpecBuilderSplitScreenCopiesAndAudioModes() throws {
        let game = GameEntry(
            gameID: "zephyr",
            displayName: "Zephyr Racer",
            bundleIdentifier: "io.metal360.test.zephyr",
            version: "1.0.0",
            source: .macOSBundle(
                bundleURL: tempRoot.appendingPathComponent("Zephyr.app"),
                executableURL: tempRoot.appendingPathComponent("Zephyr.app/Contents/MacOS/Zephyr"),
                iconURL: nil
            )
        )

        let settings = LauncherSettings()
        let builder = LaunchSpecBuilder()

        let twoPlayer = try builder.build(
            game: game,
            mode: .splitScreen(SplitScreenConfig(copies: 2, audioMode: .firstCopyOnly)),
            settings: settings
        )
        XCTAssertEqual(twoPlayer.environment["REX_SPLIT_SCREEN_COPIES"], "2")
        XCTAssertEqual(twoPlayer.environment["REX_UI_SPLIT_SCREEN_AUDIO"], "first_only")
        XCTAssertEqual(twoPlayer.environment["REX_UI_FULLSCREEN"], "false")

        let fourPlayer = try builder.build(
            game: game,
            mode: .splitScreen(SplitScreenConfig(copies: 4, audioMode: .allCopies)),
            settings: settings
        )
        XCTAssertEqual(fourPlayer.environment["REX_SPLIT_SCREEN_COPIES"], "4")
        XCTAssertEqual(fourPlayer.environment["REX_UI_SPLIT_SCREEN_AUDIO"], "all")

        // Clamping check
        XCTAssertEqual(SplitScreenConfig(copies: 1).copies, 2)
        XCTAssertEqual(SplitScreenConfig(copies: 9).copies, 4)
    }

    func testScanIOSModulesAndLaunchValidation() throws {
        let fm = FileManager.default
        let modulesDir = tempRoot.appendingPathComponent("GameModules", isDirectory: true)
        let frameworksDir = tempRoot.appendingPathComponent("Frameworks", isDirectory: true)
        let docsDir = tempRoot.appendingPathComponent("Documents", isDirectory: true)

        try fm.createDirectory(at: modulesDir.appendingPathComponent("rally"), withIntermediateDirectories: true)
        try fm.createDirectory(at: modulesDir.appendingPathComponent("arena"), withIntermediateDirectories: true)
        try fm.createDirectory(at: frameworksDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: docsDir.appendingPathComponent("Metal360/Games"), withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        let rallyManifest = IOSGameModuleManifest(
            id: "rally",
            titleId: "52414C31",
            displayName: "Alpine Rally iOS",
            dylibName: "libgame_rally.dylib",
            version: "1.0.0",
            requiredAssetMarker: "data_ready.txt"
        )
        let arenaManifest = IOSGameModuleManifest(
            id: "arena",
            titleId: "41524E32",
            displayName: "Orbit Arena iOS",
            dylibName: "libgame_arena.dylib",
            version: "1.0.0",
            requiredAssetMarker: "data_ready.txt"
        )

        try encoder.encode(rallyManifest).write(to: modulesDir.appendingPathComponent("rally/GameModule.json"))
        try encoder.encode(arenaManifest).write(to: modulesDir.appendingPathComponent("arena/GameModule.json"))
        try Data("stub-dylib".utf8).write(to: frameworksDir.appendingPathComponent("libgame_rally.dylib"))
        try Data("stub-dylib".utf8).write(to: frameworksDir.appendingPathComponent("libgame_arena.dylib"))

        let rallyM360 = docsDir.appendingPathComponent("Metal360/Games/rally.m360")
        try writeMinimalM360(to: rallyM360, gameID: "rally", titleID: "52414C31", displayName: "Alpine Rally iOS")

        let games = LauncherLibraryScanner().scanIOSModules(
            modulesDirectory: modulesDir,
            frameworksDirectory: frameworksDir,
            documentsDirectory: docsDir
        )

        XCTAssertEqual(games.count, 2)
        let rally = try XCTUnwrap(games.first { $0.gameID == "rally" })
        let arena = try XCTUnwrap(games.first { $0.gameID == "arena" })

        XCTAssertEqual(rally.titleId, "52414C31")
        XCTAssertTrue(rally.source.isReadyToLaunch)
        XCTAssertFalse(arena.source.isReadyToLaunch)

        let builder = LaunchSpecBuilder()
        let settings = LauncherSettings()

        let rallySpec = try builder.build(game: rally, mode: .solo(saveState: nil), settings: settings)
        XCTAssertEqual(rallySpec.environment["METAL360_IOS_MODULE_DYLIB"], frameworksDir.appendingPathComponent("libgame_rally.dylib").path)
        XCTAssertEqual(rallySpec.environment["METAL360_IOS_ASSETS_DIR"], rallyM360.path)

        XCTAssertThrowsError(try builder.build(game: arena, mode: .solo(saveState: nil), settings: settings)) { error in
            XCTAssertEqual(error as? LaunchSpecError, .missingIOSAssets(gameID: "arena"))
        }

        XCTAssertThrowsError(try builder.build(game: rally, mode: .splitScreen(SplitScreenConfig(copies: 2)), settings: settings)) { error in
            XCTAssertEqual(error as? LaunchSpecError, .splitScreenUnsupportedOnIOS)
        }
    }

    func testTouchPadLayoutAutoHideClampingAndCodable() throws {
        var layout = TouchPadLayout(opacity: 2.0, controlScale: 0.1, thumbstickMode: .fixed, autoHideWithHardwareController: true)
        XCTAssertEqual(layout.opacity, TouchPadLayout.opacityRange.upperBound, accuracy: 0.0001)
        XCTAssertEqual(layout.controlScale, TouchPadLayout.scaleRange.lowerBound, accuracy: 0.0001)

        XCTAssertTrue(layout.shouldDisplayOverlay(hardwareControllerConnected: false))
        XCTAssertFalse(layout.shouldDisplayOverlay(hardwareControllerConnected: true))

        layout.autoHideWithHardwareController = false
        XCTAssertTrue(layout.shouldDisplayOverlay(hardwareControllerConnected: true))

        layout.setOffset(NormalizedOffset(x: 0.8, y: -0.9), for: .faceButtons)
        XCTAssertEqual(layout.offset(for: .faceButtons), NormalizedOffset(x: 0.25, y: -0.25))

        let encoded = try JSONEncoder().encode(layout)
        let decoded = try JSONDecoder().decode(TouchPadLayout.self, from: encoded)
        XCTAssertEqual(decoded, layout)

        layout.resetToDefaults()
        XCTAssertEqual(layout.thumbstickMode, .floating)
        XCTAssertTrue(layout.autoHideWithHardwareController)
        XCTAssertEqual(layout.offset(for: .faceButtons), .zero)
    }

    func testBladeTabNavigationBounds() {
        XCTAssertEqual(BladeTab.home.previous(), .home)
        XCTAssertEqual(BladeTab.home.next(), .games)
        XCTAssertEqual(BladeTab.games.previous(), .home)
        XCTAssertEqual(BladeTab.games.next(), .saveStates)
        XCTAssertEqual(BladeTab.saveStates.next(), .splitScreen)
        XCTAssertEqual(BladeTab.splitScreen.next(), .settings)
        XCTAssertEqual(BladeTab.settings.next(), .settings)
        XCTAssertEqual(BladeTab.settings.previous(), .splitScreen)
        XCTAssertEqual(BladeTab.allCases.count, 5)
    }

    // MARK: - DiagnosticLogStore

    private func diagnosticClock(start: Date) -> (@Sendable () -> Date, TestClock) {
        let clock = TestClock(now: start)
        return ({ clock.now }, clock)
    }

    func testDiagnosticLogStoreWritesRotatesAndLinksLatest() throws {
        let fm = FileManager.default
        let logsDir = tempRoot.appendingPathComponent("Library/Application Support/Metal360/Logs", isDirectory: true)
        let (now, clock) = diagnosticClock(start: Date(timeIntervalSince1970: 1_800_000_000))
        let store = DiagnosticLogStore(logsDirectory: logsDir, maxLogFiles: 3, clock: now)

        var created: [URL] = []
        for i in 0..<5 {
            if i != 2 { clock.advance(by: 61) } // session 2 lands in the same second as session 1
            created.append(try store.startSession())
            store.log("session \(i) line", category: "test")
        }
        XCTAssertNotEqual(created[1], created[2], "same-second sessions get unique names")
        XCTAssertTrue(created[2].lastPathComponent.hasSuffix("-2.log"))
        XCTAssertEqual(store.previousLogURL, created[3])

        // Rotation keeps the newest 3 per-launch logs.
        let remaining = store.sessionLogs()
        XCTAssertEqual(remaining.map(\.lastPathComponent), created.suffix(3).map(\.lastPathComponent))
        XCTAssertFalse(fm.fileExists(atPath: created[0].path))
        XCTAssertTrue(created.allSatisfy { $0.lastPathComponent.hasPrefix("metal360-") })
        XCTAssertNotNil(created[0].lastPathComponent.range(of: #"^metal360-\d{8}-\d{6}\.log$"#, options: .regularExpression))

        // latest.log points at the newest session and carries structured lines.
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: store.latestLogURL.path), created[4].lastPathComponent)
        let latest = try String(contentsOf: store.latestLogURL, encoding: .utf8)
        XCTAssertTrue(latest.contains("=== Metal360 Launcher session \(created[4].lastPathComponent) ==="))
        XCTAssertTrue(latest.contains("[test] session 4 line"))
        XCTAssertFalse(latest.contains("session 3 line"))

        store.logEnvironment(frameworksURL: tempRoot.appendingPathComponent("NoFrameworks"))
        let tail = store.tailLines(of: created[4], count: 25)
        XCTAssertTrue(tail.contains { $0.contains("[env] physical_memory_bytes: \(ProcessInfo.processInfo.physicalMemory)") })
        XCTAssertTrue(tail.contains { $0.contains("[env] device_model: ") })
        XCTAssertTrue(tail.contains { $0.contains("frameworks (0)") })
        XCTAssertNil(store.previousRunFailureReport(), "no crash marker -> no banner")
    }

    func testDiagnosticLogStoreSurfacesCrashMarkerAndExportsBundle() throws {
        let fm = FileManager.default
        let logsDir = tempRoot.appendingPathComponent("Logs", isDirectory: true)
        let (now, clock) = diagnosticClock(start: Date(timeIntervalSince1970: 1_800_000_000))

        // Run 1: logs a few lines, then "crashes" (breadcrumb as written by the signal handler).
        let run1 = DiagnosticLogStore(logsDirectory: logsDir, clock: now)
        let crashedLog = try run1.startSession()
        for i in 0..<30 { run1.log("engine line \(i)", category: "stdio") }
        run1.installCrashHandlers()
        try Data("Metal360 crash breadcrumb\nsignal: 11\nunix_time: 1800000000\nsession_log: \(crashedLog.lastPathComponent)\n".utf8)
            .write(to: run1.crashMarkerURL)

        // Run 2: next launch surfaces the previous run's crash with its last 25 lines.
        clock.advance(by: 120)
        let run2 = DiagnosticLogStore(logsDirectory: logsDir, clock: now)
        try run2.startSession()
        let report = try XCTUnwrap(run2.previousRunFailureReport())
        XCTAssertTrue(report.crashMarker?.contains("signal: 11") == true)
        XCTAssertEqual(report.logURL?.lastPathComponent, crashedLog.lastPathComponent)
        XCTAssertEqual(report.tailLines.count, 25)
        XCTAssertTrue(report.tailLines.last?.contains("engine line 29") == true)

        run2.log("launch failed: dlopen libgame_nfsmw.dylib: image not found", category: "dyld")
        let bundle = try run2.makeExportBundle()
        let text = try String(contentsOf: bundle, encoding: .utf8)
        XCTAssertTrue(text.contains("===== last-crash.txt ====="))
        XCTAssertTrue(text.contains("===== previous run: \(crashedLog.lastPathComponent) ====="))
        XCTAssertTrue(text.contains("engine line 0"))
        XCTAssertTrue(text.contains("===== latest.log"))
        XCTAssertTrue(text.contains("image not found"))
        XCTAssertEqual(bundle.pathExtension, "txt")

        let current = run2.currentFailureReport(title: "failed")
        XCTAssertTrue(current.tailLines.last?.contains("image not found") == true)

        run2.acknowledgeCrash()
        XCTAssertNil(run2.pendingCrashMarker())
        XCTAssertTrue(fm.fileExists(atPath: logsDir.appendingPathComponent(DiagnosticLogStore.acknowledgedCrashName).path))
        XCTAssertNil(run2.previousRunFailureReport())

        // iCloud mirror never fails without the entitlement (test host has none).
        let mirrored = expectation(description: "mirror completes")
        run2.mirrorToUbiquityContainerIfAvailable { _ in mirrored.fulfill() }
        wait(for: [mirrored], timeout: 10)
    }

    func testDiagnosticExportBundleWithoutCrash() throws {
        let store = DiagnosticLogStore(logsDirectory: tempRoot.appendingPathComponent("Logs", isDirectory: true))
        _ = try store.startSession()
        store.log("clean run, nothing crashed", category: "host")
        let bundle = try store.makeExportBundle()
        let text = try String(contentsOf: bundle, encoding: .utf8)
        XCTAssertEqual(bundle.pathExtension, "txt")
        XCTAssertTrue(text.contains("===== latest.log"))
        XCTAssertTrue(text.contains("clean run, nothing crashed"))
        XCTAssertFalse(text.contains("last-crash.txt"))
        XCTAssertFalse(text.contains("===== previous run"))
    }

    func testDiagnosticLogStoreCapturesStdoutAndStderr() throws {
        let store = DiagnosticLogStore(logsDirectory: tempRoot.appendingPathComponent("Logs", isDirectory: true))
        let url = try store.startSession()
        XCTAssertTrue(store.beginOutputCapture())
        XCTAssertTrue(store.isCapturingOutput)
        XCTAssertFalse(store.beginOutputCapture(), "capture is not re-entrant")
        FileHandle.standardError.write(Data("rexglue: metal pipeline error 42\n".utf8))
        print("sdl3: stdout line captured")
        store.endOutputCapture()
        XCTAssertFalse(store.isCapturingOutput)

        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("rexglue: metal pipeline error 42"))
        XCTAssertTrue(text.contains("sdl3: stdout line captured"))
        XCTAssertTrue(text.contains("stdout/stderr capture ended"))
    }

    // MARK: - macOS Launcher Packaging Smoke Checks

    func testMacOSPackagerScriptMetadataContract() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Metal360LauncherCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // apps/launcher
        let scriptURL = packageRoot
            .appendingPathComponent("scripts", isDirectory: true)
            .appendingPathComponent("build_macos_app.sh", isDirectory: false)

        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: scriptURL.path), "build_macos_app.sh must be executable")
        let contents = try String(contentsOf: scriptURL, encoding: .utf8)

        let requiredFragments = [
            "SPDX-License-Identifier: 0BSD",
            "taskpolicy -c background",
            "Metal360LauncherMac",
            "io.metal360.launcher",
            "CFBundleDisplayName",
            "LSMinimumSystemVersion",
            "14.0",
            "NSHighResolutionCapable",
            "GCSupportedGameControllers",
            "ExtendedGamepad",
            "MicroGamepad",
            "GCSupportsControllerUserInteraction",
            "GCSupportsGameMode",
            "generate_app_icon.py",
            "iconutil -c icns",
            "plutil -lint",
            "codesign --force --deep --sign -",
            "codesign --verify --deep --strict",
        ]
        for fragment in requiredFragments {
            XCTAssertTrue(contents.contains(fragment), "build_macos_app.sh missing required fragment: \(fragment)")
        }
    }

    func testMacOSLauncherAppIgnoredAlongsideDiscoverableGameBundlesAndSavepoints() throws {
        let fm = FileManager.default
        let launchersDir = tempRoot.appendingPathComponent("Launchers", isDirectory: true)
        let supportDir = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
        try fm.createDirectory(at: launchersDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: supportDir, withIntermediateDirectories: true)

        // The standalone Metal360.app launcher bundle itself has no Metal360Game key and must be ignored.
        try makeFixtureApp(
            in: launchersDir,
            bundleName: "Metal360",
            plist: [
                "CFBundleDisplayName": "Metal360",
                "CFBundleExecutable": "Metal360Launcher",
                "CFBundleIdentifier": "io.metal360.launcher",
                "LSMinimumSystemVersion": "14.0",
                "NSHighResolutionCapable": true,
                "GCSupportsControllerUserInteraction": true,
                "GCSupportsGameMode": true,
            ],
            iconFileName: "AppIcon.icns"
        )

        // Discoverable game bundle with savepoint + sidecar.
        try makeFixtureApp(
            in: launchersDir,
            bundleName: "Demo Title",
            plist: [
                "CFBundleDisplayName": "Demo Title",
                "CFBundleExecutable": "DemoTitle",
                "CFBundleIdentifier": "io.metal360.test.demo",
                "CFBundleShortVersionString": "0.1.0",
                "CFBundleIconFile": "AppIcon",
                "Metal360Game": "demo",
                "Metal360TitleID": "44454D4F",
            ],
            iconFileName: "AppIcon.icns"
        )

        let savepointsDir = supportDir
            .appendingPathComponent("44454D4F", isDirectory: true)
            .appendingPathComponent("savepoints", isDirectory: true)
        try fm.createDirectory(at: savepointsDir, withIntermediateDirectories: true)
        let saveURL = savepointsDir.appendingPathComponent("checkpoint-01.rexsp")
        try Data(repeating: 0x5A, count: 64).write(to: saveURL)
        try Data("{\"scene\":\"Arena\"}".utf8).write(to: savepointsDir.appendingPathComponent("checkpoint-01.json"))

        let scanner = LauncherLibraryScanner()
        let games = scanner.scanMacOSLibrary(
            launchersDirectory: launchersDir,
            applicationSupportDirectory: supportDir
        )

        XCTAssertEqual(games.count, 1)
        let game = try XCTUnwrap(games.first)
        XCTAssertEqual(game.gameID, "demo")
        XCTAssertEqual(game.saveStates.count, 1)
        XCTAssertEqual(game.saveStates.first?.sceneLabel, "Arena")

        let builder = LaunchSpecBuilder()
        let soloSpec = try builder.build(
            game: game,
            mode: .solo(saveState: game.saveStates.first),
            settings: LauncherSettings()
        )
        let resolvedSavePath = try XCTUnwrap(soloSpec.environment["REX_KERNEL_LOAD_SAVEPOINT"])
        XCTAssertEqual(
            URL(fileURLWithPath: resolvedSavePath).resolvingSymlinksInPath().path,
            saveURL.resolvingSymlinksInPath().path
        )

        let splitSpec = try builder.build(
            game: game,
            mode: .splitScreen(SplitScreenConfig(copies: 2, audioMode: .firstCopyOnly)),
            settings: LauncherSettings()
        )
        XCTAssertEqual(splitSpec.environment["REX_SPLIT_SCREEN_COPIES"], "2")
        XCTAssertEqual(splitSpec.environment["REX_UI_SPLIT_SCREEN_AUDIO"], "first_only")
        XCTAssertEqual(splitSpec.environment["REX_UI_FULLSCREEN"], "false")
    }

    // MARK: - L42 Per-Game Settings Overrides & Shader Cache Tests

    func testLauncherSettingsBackwardCompatibleDecodingWithoutGameOverrides() throws {
        let legacyJSON = """
        {
          "launchersDirectoryPath": "~/Games/Launchers",
          "applicationSupportDirectoryPath": "~/Library/Application Support",
          "video": {
            "fullscreen": true,
            "vsync": true,
            "renderScale": 1.5,
            "showFPS": true
          },
          "performanceProfile": "performance",
          "splitScreen": {
            "copies": 2,
            "audioMode": "first_only"
          },
          "touchPad": {
            "opacity": 0.62,
            "controlScale": 1.0,
            "thumbstickMode": "floating",
            "hapticFeedbackEnabled": true,
            "autoHideWithHardwareController": true,
            "clusterOffsets": {}
          }
        }
        """
        let decoded = try JSONDecoder().decode(LauncherSettings.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.gameOverrides, [:])
        XCTAssertTrue(decoded.video.showFPS)
        XCTAssertFalse(decoded.video.precompileShadersBeforePlay)
        XCTAssertEqual(decoded.video.renderScale, 1.5, accuracy: 0.001)
    }

    func testPerGameOverridePrecedenceAndForcePrecompileInLaunchSpecBuilder() throws {
        let game = GameEntry(
            gameID: "bo2",
            titleId: "415608C3",
            displayName: "Black Ops II",
            bundleIdentifier: "io.metal360.bo2",
            version: "1.0.0",
            source: .macOSBundle(
                bundleURL: tempRoot.appendingPathComponent("BO2.app"),
                executableURL: tempRoot.appendingPathComponent("BO2.app/Contents/MacOS/BO2"),
                iconURL: nil
            )
        )

        var settings = LauncherSettings(
            video: VideoDefaults(
                fullscreen: false,
                vsync: true,
                renderScale: 1.0,
                showFPS: false,
                precompileShadersBeforePlay: false
            )
        )
        settings.gameOverrides[game.titleKey] = PerGameSettingsOverride(
            showFPS: true,
            precompileShadersBeforePlay: true,
            renderScale: 1.5,
            touchControlsOverride: "always"
        )

        let builder = LaunchSpecBuilder()
        let spec = try builder.build(game: game, mode: .solo(), settings: settings)
        XCTAssertEqual(spec.environment["REX_CVAR_UI_SHOW_FPS"], "true")
        XCTAssertEqual(spec.environment["REX_UI_SHOW_FPS"], "true")
        XCTAssertEqual(spec.environment["REX_CVAR_METAL_SHADER_SEED_PRECOMPILE_BLOCKING"], "true")
        XCTAssertEqual(spec.environment["REX_RENDER_SCALE"], "1.50")
        XCTAssertTrue(spec.arguments.contains("--ui.show_fps=true"))
        XCTAssertTrue(spec.arguments.contains("--gpu.metal.shader_seed_precompile_blocking=true"))
        XCTAssertEqual(settings.effectiveTouchControlsOverride(for: game), true)

        // Explicit `false` per-game override beats global `true`.
        settings.video.showFPS = true
        settings.video.precompileShadersBeforePlay = true
        settings.gameOverrides[game.titleKey] = PerGameSettingsOverride(
            showFPS: false,
            precompileShadersBeforePlay: false,
            renderScale: 0.75,
            touchControlsOverride: "hidden"
        )
        let overriddenOffSpec = try builder.build(game: game, mode: .solo(), settings: settings)
        XCTAssertEqual(overriddenOffSpec.environment["REX_CVAR_UI_SHOW_FPS"], "false")
        XCTAssertEqual(overriddenOffSpec.environment["REX_CVAR_METAL_SHADER_SEED_PRECOMPILE_BLOCKING"], "false")
        XCTAssertEqual(overriddenOffSpec.environment["REX_RENDER_SCALE"], "0.75")
        XCTAssertFalse(overriddenOffSpec.arguments.contains("--ui.show_fps=true"))
        XCTAssertFalse(overriddenOffSpec.arguments.contains("--gpu.metal.shader_seed_precompile_blocking=true"))
        XCTAssertEqual(settings.effectiveTouchControlsOverride(for: game), false)

        // One-shot forcePrecompileShaders enables blocking precompile without mutating settings.
        let forcedSpec = try builder.build(
            game: game,
            mode: .solo(),
            settings: settings,
            forcePrecompileShaders: true
        )
        XCTAssertEqual(forcedSpec.environment["REX_CVAR_METAL_SHADER_SEED_PRECOMPILE_BLOCKING"], "true")
        XCTAssertTrue(forcedSpec.arguments.contains("--gpu.metal.shader_seed_precompile_blocking=true"))
        XCTAssertEqual(settings.gameOverrides[game.titleKey]?.precompileShadersBeforePlay, false)
    }

    func testShaderCacheSizeAndSafeClearLeavesSavesUntouched() throws {
        let fm = FileManager.default
        let supportDir = tempRoot.appendingPathComponent("Support/bo2", isDirectory: true)
        let cacheDir = ShaderCacheManager.cacheDirectoryURL(supportURL: supportDir)
        let nestedCacheDir = cacheDir.appendingPathComponent("metal_pipelines", isDirectory: true)
        let savesDir = supportDir.appendingPathComponent("Savepoints", isDirectory: true)
        let profileFile = supportDir.appendingPathComponent("profile.bin")
        let saveFile = savesDir.appendingPathComponent("mission1.rexsp")

        try fm.createDirectory(at: nestedCacheDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: savesDir, withIntermediateDirectories: true)
        try Data(repeating: 0xAA, count: 4096).write(to: cacheDir.appendingPathComponent("shaders.metallib"))
        try Data(repeating: 0xBB, count: 2048).write(to: nestedCacheDir.appendingPathComponent("archive.bin"))
        try Data("PROFILE_DATA".utf8).write(to: profileFile)
        try Data("SAVE_DATA".utf8).write(to: saveFile)

        XCTAssertEqual(ShaderCacheManager.cacheSizeBytes(at: cacheDir), 6144)
        XCTAssertTrue(ShaderCacheManager.formattedCacheStatus(at: cacheDir).hasPrefix("Compiled cache:"))

        // Safety guard refuses non-cache directories.
        XCTAssertThrowsError(try ShaderCacheManager.clearCache(at: savesDir))

        let freed = try ShaderCacheManager.clearCache(at: cacheDir)
        XCTAssertEqual(freed, 6144)
        XCTAssertEqual(ShaderCacheManager.cacheSizeBytes(at: cacheDir), 0)
        XCTAssertEqual(ShaderCacheManager.formattedCacheStatus(at: cacheDir), "Not yet compiled")

        // Sibling saves and profile files are completely untouched.
        XCTAssertTrue(fm.fileExists(atPath: profileFile.path))
        XCTAssertTrue(fm.fileExists(atPath: saveFile.path))
        XCTAssertEqual(try Data(contentsOf: saveFile), Data("SAVE_DATA".utf8))
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(now: Date) { current = now }
    var now: Date { lock.withLock { current } }
    func advance(by seconds: TimeInterval) { lock.withLock { current += seconds } }
}
