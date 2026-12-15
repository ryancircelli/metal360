// SPDX-License-Identifier: 0BSD

import XCTest
@testable import Metal360LauncherCore

final class AchievementAndUpscaleTests: XCTestCase {
    private func game() -> GameEntry {
        GameEntry(
            gameID: "zephyr",
            titleId: "5A455048",
            displayName: "Zephyr Racer",
            bundleIdentifier: "io.metal360.test.zephyr",
            version: "1.0.0",
            source: .macOSBundle(
                bundleURL: URL(fileURLWithPath: "/tmp/Zephyr.app"),
                executableURL: URL(fileURLWithPath: "/tmp/Zephyr.app/Contents/MacOS/Zephyr"),
                iconURL: nil
            )
        )
    }

    private func tempFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ach-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("achievements.json")
    }

    func testLegacyJSONDecodesUpscaleDefaults() throws {
        let s = try JSONDecoder().decode(LauncherSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(s.upscaleMode, .off)
        XCTAssertEqual(s.metalRenderScale, .s100)
        let o = try JSONDecoder().decode(PerGameSettingsOverride.self, from: Data("{\"showFPS\":true}".utf8))
        XCTAssertNil(o.upscaleMode)
        XCTAssertNil(o.metalRenderScale)
        let bad = try JSONDecoder().decode(PerGameSettingsOverride.self, from: Data("{\"upscaleMode\":\"bogus\"}".utf8))
        XCTAssertNil(bad.upscaleMode)
    }

    func testUpscaleRoundTripAndIsEmpty() throws {
        let o = PerGameSettingsOverride(upscaleMode: .metalFX, metalRenderScale: .s150)
        XCTAssertFalse(o.isEmpty)
        XCTAssertEqual(try JSONDecoder().decode(PerGameSettingsOverride.self, from: JSONEncoder().encode(o)), o)
    }

    func testLaunchSpecEnvAndPerGameOverride() throws {
        var settings = LauncherSettings()
        var env = try LaunchSpecBuilder().build(game: game(), mode: .solo(saveState: nil), settings: settings).environment
        XCTAssertEqual(env["REX_METAL_UPSCALE_MODE"], "off")
        XCTAssertEqual(env["REX_METAL_RENDER_SCALE"], "1.0")
        settings.upscaleMode = .metalFX
        settings.gameOverrides["5A455048"] = PerGameSettingsOverride(metalRenderScale: .s075)
        env = try LaunchSpecBuilder().build(game: game(), mode: .solo(saveState: nil), settings: settings).environment
        XCTAssertEqual(env["REX_METAL_UPSCALE_MODE"], "metalfx")
        XCTAssertEqual(env["REX_METAL_RENDER_SCALE"], "0.75")
        XCTAssertEqual(settings.upscaleEnvironment(for: "OTHER")["REX_METAL_RENDER_SCALE"], "1.0")
    }

    func testStorePersistsDedupsAndSumsGamerscore() {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = AchievementStore(fileURL: url)
        XCTAssertTrue(store.recordUnlock(titleKey: "T", UnlockedAchievement(id: 1, name: "A", detail: "", gamerscore: 10)))
        XCTAssertFalse(store.recordUnlock(titleKey: "T", UnlockedAchievement(id: 1, name: "A", detail: "", gamerscore: 10)))
        XCTAssertTrue(store.recordUnlock(titleKey: "T", UnlockedAchievement(id: 2, name: "B", detail: "d", gamerscore: 25)))
        XCTAssertTrue(store.recordUnlock(titleKey: "U", UnlockedAchievement(id: 1, name: "A", detail: "", gamerscore: 5)))
        XCTAssertEqual(store.gamerscore(for: "T"), 35)
        XCTAssertEqual(store.gamerscore(for: "U"), 5)
        let reloaded = AchievementStore(fileURL: url)
        XCTAssertEqual(reloaded.gamerscore(for: "T"), 35)
        XCTAssertEqual(reloaded.achievements(for: "T").count, 2)
    }

    func testToastQueueOrderingAndNoToastOnDuplicate() {
        let store = AchievementStore(fileURL: nil)
        store.recordUnlock(titleKey: "T", UnlockedAchievement(id: 1, name: "A", detail: "", gamerscore: 10))
        store.recordUnlock(titleKey: "T", UnlockedAchievement(id: 2, name: "B", detail: "", gamerscore: 10))
        store.recordUnlock(titleKey: "T", UnlockedAchievement(id: 1, name: "A", detail: "", gamerscore: 10))
        XCTAssertEqual(store.currentToast?.id, 1)
        XCTAssertEqual(store.toastQueue.map(\.id), [2])
        store.advanceToast()
        XCTAssertEqual(store.currentToast?.id, 2)
        store.advanceToast()
        XCTAssertNil(store.currentToast)
    }

    func testEngineFileImportMergesWithoutToast() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let json = "[{\"achievement_id\":7,\"name\":\"X\",\"description\":\"y\",\"gamerscore\":30,\"unlocked_at\":1700000000},{\"id\":8,\"unlocked\":false}]"
        try Data(json.utf8).write(to: url)
        let store = AchievementStore(fileURL: nil)
        XCTAssertEqual(store.importEngineFile(titleKey: "T", at: url), 1)
        XCTAssertEqual(store.importEngineFile(titleKey: "T", at: url), 0)
        XCTAssertEqual(store.gamerscore(for: "T"), 30)
        XCTAssertNil(store.currentToast)
    }

    func testAchievementHandlerNoOpWithoutSymbol() {
        struct NoSymbols: RuntimeSymbolResolving {
            func openLibrary(atPath path: String) -> Bool { false }
            func resolve(_ symbol: String) -> UnsafeMutableRawPointer? { nil }
        }
        XCTAssertFalse(Metal360RuntimeBridge(resolver: NoSymbols()).setAchievementHandler { _, _, _, _, _ in })
    }
}
