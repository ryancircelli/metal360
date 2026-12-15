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
}
