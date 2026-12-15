// SPDX-License-Identifier: 0BSD

import XCTest
@testable import Metal360LauncherCore

final class LegacySupportMigrationTests: XCTestCase {
    func testGameOverrideKeysNormalizedWithoutClobbering() throws {
        let legacy = PerGameSettingsOverride(showFPS: true)
        let canonical = PerGameSettingsOverride(showFPS: false)
        let settings = LauncherSettings(gameOverrides: ["bo2": legacy, "nfsmw": legacy, "454107D9": canonical])
        let decoded = try JSONDecoder().decode(LauncherSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded.gameOverrides["415608C3"], legacy)
        XCTAssertEqual(decoded.gameOverrides["454107D9"], canonical)
        XCTAssertNil(decoded.gameOverrides["bo2"])
        XCTAssertNil(decoded.gameOverrides["nfsmw"])
    }
}
