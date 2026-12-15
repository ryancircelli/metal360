// SPDX-License-Identifier: 0BSD

import XCTest
@testable import Metal360LauncherCore

final class QuickResumeAndGamertagTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("metal360-qr-tests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    private var supportRoot: URL { root.appendingPathComponent("Documents/Metal360/Support", isDirectory: true) }
    private var store: QuickResumeStore { QuickResumeStore(supportRoot: supportRoot) }

    private func writeBytes(_ url: URL) -> Result<Void, SavepointError> {
        do { try Data("state".utf8).write(to: url); return .success(()) } catch { return .failure(.io("\(error)")) }
    }

    @discardableResult
    private func capture(_ gameID: String = "nfsmw", titleKey: String = "454107D9", at date: Date) throws -> QuickResumeEntry {
        try store.capture(titleKey: titleKey, gameID: gameID, displayName: "Game \(gameID)", now: date, capture: writeBytes).get()
    }

    // MARK: QuickResumeStore

    func testCaptureWritesSlotInSaveStatesFolderAndPersistsEntry() throws {
        let saved = Date(timeIntervalSince1970: 1_800_000_000)
        let entry = try capture(at: saved)
        let file = supportRoot.appendingPathComponent("454107D9/SaveStates/quick-resume.rexsp")
        XCTAssertEqual(store.savepointURL(for: entry).path, file.path)
        XCTAssertEqual(entry.savepointPath, "454107D9/SaveStates/quick-resume.rexsp")
        XCTAssertTrue(fm.fileExists(atPath: file.path))
        XCTAssertFalse(fm.fileExists(atPath: file.deletingLastPathComponent().appendingPathComponent(".pending/quick-resume.rexsp").path))

        // A fresh store instance reads the same entry back from disk.
        let reread = QuickResumeStore(supportRoot: supportRoot).entry(gameID: "nfsmw")
        XCTAssertEqual(reread, QuickResumeEntry(
            titleId: "454107D9", gameId: "nfsmw", displayName: "Game nfsmw", savedAt: saved,
            savepointPath: "454107D9/SaveStates/quick-resume.rexsp"))
        // The slot shows up in the title's normal save-state list too.
        XCTAssertTrue(SavepointStore(supportRoot: supportRoot).list(gameID: "nfsmw", titleKey: "454107D9")
            .contains { $0.name == QuickResumeStore.slot })
    }

    func testEntriesAreNewestFirstAndRecaptureReplaces() throws {
        try capture("a", titleKey: "AAAAAAAA", at: Date(timeIntervalSince1970: 100))
        try capture("b", titleKey: "BBBBBBBB", at: Date(timeIntervalSince1970: 200))
        XCTAssertEqual(store.entries().map(\.gameId), ["b", "a"])
        try capture("a", titleKey: "AAAAAAAA", at: Date(timeIntervalSince1970: 300))
        XCTAssertEqual(store.entries().map(\.gameId), ["a", "b"])
        XCTAssertEqual(store.entries().count, 2)
    }

    func testFailedCaptureKeepsPreviousQuickResume() throws {
        let first = try capture(at: Date(timeIntervalSince1970: 100))
        let result = store.capture(titleKey: "454107D9", gameID: "nfsmw", displayName: "x", now: Date()) { url in
            try? Data("partial".utf8).write(to: url)
            return .failure(.engine("capture failed"))
        }
        XCTAssertEqual(result, .failure(.engine("capture failed")))
        XCTAssertEqual(store.entry(gameID: "nfsmw"), first)
        XCTAssertEqual(try Data(contentsOf: store.savepointURL(for: first)), Data("state".utf8))
    }

    func testMissingOrEmptySavepointIsPruned() throws {
        let gone = try capture("gone", titleKey: "11111111", at: Date(timeIntervalSince1970: 100))
        let empty = try capture("empty", titleKey: "22222222", at: Date(timeIntervalSince1970: 200))
        try capture("kept", titleKey: "33333333", at: Date(timeIntervalSince1970: 300))
        try fm.removeItem(at: store.savepointURL(for: gone))
        try Data().write(to: store.savepointURL(for: empty))

        XCTAssertEqual(store.entries().map(\.gameId), ["kept"])
        // Pruning rewrites the index on disk.
        let index = try JSONSerialization.jsonObject(with: Data(contentsOf: store.indexURL)) as? [String: Any]
        XCTAssertEqual(index?.keys.sorted(), ["kept"])
    }

    func testCorruptIndexAndPathEscapesAreIgnored() throws {
        try fm.createDirectory(at: supportRoot, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: store.indexURL)
        XCTAssertTrue(store.entries().isEmpty)

        let outside = root.appendingPathComponent("outside.rexsp")
        try Data("x".utf8).write(to: outside)
        let evil = ["x": QuickResumeEntry(titleId: "x", gameId: "x", displayName: "x", savedAt: Date(), savepointPath: "../../../outside.rexsp")]
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(evil).write(to: store.indexURL)
        XCTAssertTrue(store.entries().isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: outside.path))
    }

    func testRemoveDeletesEntryFileAndEmptyIndex() throws {
        let entry = try capture(at: Date())
        store.remove(gameID: "nfsmw")
        XCTAssertNil(store.entry(gameID: "nfsmw"))
        XCTAssertFalse(fm.fileExists(atPath: store.savepointURL(for: entry).path))
        XCTAssertFalse(fm.fileExists(atPath: store.indexURL.path))
        store.remove(gameID: "nfsmw")  // a second remove is a no-op
    }

    // MARK: Quick Resume launch

    private func iosGame(assets: URL) -> GameEntry {
        GameEntry(
            gameID: "nfsmw", titleId: "454107D9", displayName: "Game", bundleIdentifier: "x", version: "1",
            source: .iOSModule(
                manifestURL: root.appendingPathComponent("GameModule.json"),
                dylibURL: root.appendingPathComponent("libgame_nfsmw.dylib"),
                assetsURL: assets, assetsImported: true))
    }

    func testQuickResumeLaunchSpecRestoresTheSavepoint() throws {
        let entry = try capture(at: Date())
        let saveState = store.saveState(for: entry)
        XCTAssertEqual(saveState.fileURL, store.savepointURL(for: entry))
        XCTAssertEqual(saveState.sizeBytes, Int64("state".utf8.count))
        XCTAssertEqual(saveState.titleKey, "454107D9")

        let ios = try LaunchSpecBuilder().build(
            game: iosGame(assets: root), mode: .solo(saveState: saveState), settings: LauncherSettings(),
            loadSavepointURL: saveState.fileURL)
        XCTAssertEqual(ios.environment["REX_KERNEL_LOAD_SAVEPOINT"], saveState.fileURL.path)

        let exe = root.appendingPathComponent("Game.app/Contents/MacOS/Game")
        let mac = try LaunchSpecBuilder().build(
            game: GameEntry(gameID: "nfsmw", displayName: "Game", bundleIdentifier: "x", version: "1",
                            source: .macOSBundle(bundleURL: root.appendingPathComponent("Game.app"), executableURL: exe, iconURL: nil)),
            mode: .solo(saveState: saveState), settings: LauncherSettings(), loadSavepointURL: saveState.fileURL)
        XCTAssertTrue(mac.arguments.contains(LaunchSpecBuilder.loadSavepointArgument(saveState.fileURL)))
    }

    // MARK: Settings

    func testLegacySettingsDecodeQuickResumeOnAndEmptyGamertag() throws {
        let decoded = try JSONDecoder().decode(LauncherSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(decoded.quickResumeEnabled)
        XCTAssertEqual(decoded.gamertag, "")
        let wrongTypes = try JSONDecoder().decode(
            LauncherSettings.self, from: Data(#"{"quickResumeEnabled":"yes","gamertag":7}"#.utf8))
        XCTAssertTrue(wrongTypes.quickResumeEnabled)
        XCTAssertEqual(wrongTypes.gamertag, "")

        var settings = LauncherSettings()
        settings.quickResumeEnabled = false
        settings.gamertag = "BigBoss"
        let roundTrip = try JSONDecoder().decode(LauncherSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertFalse(roundTrip.quickResumeEnabled)
        XCTAssertEqual(roundTrip.gamertag, "BigBoss")
    }

    func testGamertagSanitizingMatchesEngine() {
        XCTAssertEqual(LauncherSettings.sanitizeGamertag("  Big Boss  "), "Big Boss")
        XCTAssertEqual(LauncherSettings.sanitizeGamertag("\t\nPlayer"), "Player")
        XCTAssertEqual(LauncherSettings.sanitizeGamertag("ABCDEFGHIJKLMNOPQRST"), "ABCDEFGHIJKLMNO")
        XCTAssertEqual(LauncherSettings.sanitizeGamertag("Zoë🎮Ace"), "ZoAce")
        XCTAssertEqual(LauncherSettings.sanitizeGamertag("   "), "")
        // Cap first, then trim: the engine keeps 15 characters, then drops trailing spaces.
        XCTAssertEqual(LauncherSettings.sanitizeGamertag("ABCDEFGHIJKLMN  Z"), "ABCDEFGHIJKLMN")
        // The text field keeps a trailing space while the player is typing.
        XCTAssertEqual(LauncherSettings.sanitizeGamertag("Big ", trimming: false), "Big ")
        XCTAssertEqual(LauncherSettings.sanitizeGamertag("ABCDEFGHIJKLMNOP", trimming: false).count, 15)
    }

    func testGamertagEnvOmittedWhenEmptyAndOverridesBaseEnv() throws {
        let builder = LaunchSpecBuilder()
        let game = iosGame(assets: root)
        let base = ["REX_USER_GAMERTAG": "Stale", "REX_CVAR_XAM_GAMERTAG": "Stale"]
        for blank in ["", "   ", "🎮"] {
            let spec = try builder.build(
                game: game, mode: .solo(), settings: LauncherSettings(gamertag: blank), baseEnvironment: base)
            XCTAssertNil(spec.environment["REX_USER_GAMERTAG"], blank)
            XCTAssertNil(spec.environment["REX_CVAR_XAM_GAMERTAG"], blank)
        }
        let spec = try builder.build(
            game: game, mode: .solo(), settings: LauncherSettings(gamertag: " Master Chief117 "), baseEnvironment: base)
        XCTAssertEqual(spec.environment["REX_USER_GAMERTAG"], "Master Chief117")
        XCTAssertEqual(spec.environment["REX_CVAR_XAM_GAMERTAG"], "Master Chief117")
    }

    func testGamertagReachesBothAOTAndVMPlans() throws {
        let layout = Metal360IOSLayout(appBundleURL: root.appendingPathComponent("App.app"), documentsURL: root.appendingPathComponent("Documents"))
        let manifest = IOSGameModuleManifest(id: "nfsmw", titleId: "454107D9", displayName: "Bundled", dylibName: "libgame_nfsmw.dylib")
        let manifestURL = layout.gameModulesURL.appendingPathComponent("nfsmw/GameModule.json")
        try fm.createDirectory(at: manifestURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(manifest).write(to: manifestURL)
        try fm.createDirectory(at: layout.frameworksURL, withIntermediateDirectories: true)
        try Data("stub".utf8).write(to: layout.frameworksURL.appendingPathComponent("libgame_nfsmw.dylib"))
        let game = GameEntry(
            gameID: "nfsmw", titleId: "454107D9", displayName: "Bundled", bundleIdentifier: "x", version: "1",
            source: .iOSModule(
                manifestURL: manifestURL,
                dylibURL: layout.frameworksURL.appendingPathComponent("libgame_nfsmw.dylib"),
                assetsURL: layout.assetsRootURL.appendingPathComponent("454107D9.m360"), assetsImported: true))
        let planner = IOSGameLaunchPlanner(layout: layout)

        let aot = try planner.plan(for: game, settings: LauncherSettings(gamertag: "Racer X"), universalVMAvailable: true)
        XCTAssertEqual(aot.executionKind, .nativeAOT)
        XCTAssertEqual(aot.environment["REX_USER_GAMERTAG"], "Racer X")
        XCTAssertEqual(aot.environment["REX_CVAR_XAM_GAMERTAG"], "Racer X")

        let vm = try planner.plan(
            for: game, settings: LauncherSettings(executionEngine: .forceUniversalVM, gamertag: "Racer X"), universalVMAvailable: true)
        XCTAssertEqual(vm.executionKind, .universalVM)
        XCTAssertEqual(vm.environment["REX_USER_GAMERTAG"], "Racer X")
        XCTAssertEqual(vm.environment["REX_CVAR_XAM_GAMERTAG"], "Racer X")

        let plain = try planner.plan(for: game, settings: LauncherSettings(), universalVMAvailable: true)
        XCTAssertNil(plain.environment["REX_USER_GAMERTAG"])
    }
}
