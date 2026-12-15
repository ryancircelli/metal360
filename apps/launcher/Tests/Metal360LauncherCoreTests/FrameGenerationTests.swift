// SPDX-License-Identifier: 0BSD

import XCTest
@testable import Metal360LauncherCore

final class FrameGenerationTests: XCTestCase {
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

    func testLegacySettingsDecodeDefaultsFrameGenerationOff() throws {
        let decoded = try JSONDecoder().decode(LauncherSettings.self, from: Data("{}".utf8))
        XCTAssertFalse(decoded.frameGeneration)
        let override = try JSONDecoder().decode(PerGameSettingsOverride.self, from: Data("{\"showFPS\":true}".utf8))
        XCTAssertNil(override.frameGeneration)
    }

    func testTriStateResolution() {
        var settings = LauncherSettings()
        XCTAssertFalse(settings.effectiveFrameGeneration(for: "5A455048"))
        settings.frameGeneration = true
        XCTAssertTrue(settings.effectiveFrameGeneration(for: "5A455048"))
        settings.gameOverrides["5A455048"] = PerGameSettingsOverride(frameGeneration: false)
        XCTAssertFalse(settings.effectiveFrameGeneration(for: "5A455048"))
        XCTAssertTrue(settings.effectiveFrameGeneration(for: "OTHER"))
        settings.frameGeneration = false
        settings.gameOverrides["5A455048"] = PerGameSettingsOverride(frameGeneration: true)
        XCTAssertTrue(settings.effectiveFrameGeneration(for: "5A455048"))
        XCTAssertFalse(settings.gameOverrides["5A455048"]!.isEmpty)
    }

    func testLaunchSpecEnvWiring() throws {
        var settings = LauncherSettings()
        let builder = LaunchSpecBuilder()
        var spec = try builder.build(game: game(), mode: .solo(saveState: nil), settings: settings)
        XCTAssertEqual(spec.environment["REX_METAL_FRAME_GEN"], "false")
        settings.frameGeneration = true
        spec = try builder.build(game: game(), mode: .solo(saveState: nil), settings: settings)
        XCTAssertEqual(spec.environment["REX_METAL_FRAME_GEN"], "true")
        settings.gameOverrides["5A455048"] = PerGameSettingsOverride(frameGeneration: false)
        spec = try builder.build(game: game(), mode: .solo(saveState: nil), settings: settings)
        XCTAssertEqual(spec.environment["REX_METAL_FRAME_GEN"], "false")
    }

    func testGuestRefreshRateCodableDefaultsAndInheritance() throws {
        XCTAssertEqual(LauncherSettings.refreshRateEnvKey, "REX_CVAR_UI_VIDEO_MODE_REFRESH_RATE")
        // Settings saved before the key existed (and unknown values) decode to the 60 Hz console default.
        XCTAssertEqual(try JSONDecoder().decode(LauncherSettings.self, from: Data("{}".utf8)).guestRefreshRate, .hz60)
        XCTAssertEqual(try JSONDecoder().decode(LauncherSettings.self, from: Data(#"{"guestRefreshRate":75}"#.utf8)).guestRefreshRate, .hz60)
        XCTAssertNil(try JSONDecoder().decode(PerGameSettingsOverride.self, from: Data("{}".utf8)).guestRefreshRate)

        var settings = LauncherSettings(guestRefreshRate: .hz120)
        settings.gameOverrides["5A455048"] = PerGameSettingsOverride(guestRefreshRate: .hz60)
        let decoded = try JSONDecoder().decode(LauncherSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded, settings)
        XCTAssertEqual(decoded.effectiveGuestRefreshRate(for: "5A455048"), .hz60)
        XCTAssertEqual(decoded.effectiveGuestRefreshRate(for: "OTHER"), .hz120)
        XCTAssertFalse(PerGameSettingsOverride(guestRefreshRate: .hz120).isEmpty)
    }

    func testLaunchSpecEmitsGuestRefreshRate() throws {
        let key = LauncherSettings.refreshRateEnvKey
        var settings = LauncherSettings()
        let builder = LaunchSpecBuilder()
        XCTAssertEqual(try builder.build(game: game(), mode: .solo(saveState: nil), settings: settings).environment[key], "60")
        settings.guestRefreshRate = .hz120
        XCTAssertEqual(try builder.build(game: game(), mode: .solo(saveState: nil), settings: settings).environment[key], "120")
        settings.gameOverrides["5A455048"] = PerGameSettingsOverride(guestRefreshRate: .hz60)
        XCTAssertEqual(try builder.build(game: game(), mode: .solo(saveState: nil), settings: settings).environment[key], "60")
    }
}
