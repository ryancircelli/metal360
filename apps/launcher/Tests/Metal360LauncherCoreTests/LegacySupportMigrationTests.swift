// SPDX-License-Identifier: 0BSD

import XCTest
@testable import Metal360LauncherCore

final class LegacySupportMigrationTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("m360-mig-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() { try? fm.removeItem(at: root) }

    private func write(_ rel: String, _ text: String) throws {
        let url = root.appendingPathComponent(rel)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func read(_ rel: String) -> String? {
        try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)
    }

    func testFreshRename() throws {
        try write("bo2-360-nx/save/a.bin", "A")
        let log = LegacySupportMigration.migrateSupportFolders(in: root)
        XCTAssertEqual(read("415608C3/save/a.bin"), "A")
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("bo2-360-nx").path))
        XCTAssertEqual(log.count, 1)
    }

    func testMergeNeverOverwritesAndSkipsSymlinks() throws {
        try write("nfsmw/same.bin", "old")
        try write("nfsmw/only-old.bin", "O")
        try write("nfsmw/sub/x.bin", "X")
        try write("454107D9/same.bin", "new")
        try write("454107D9/sub/y.bin", "Y")
        try write("outside/secret.bin", "S")
        try fm.createSymbolicLink(at: root.appendingPathComponent("nfsmw/link"),
                                  withDestinationURL: root.appendingPathComponent("outside"))
        LegacySupportMigration.migrateSupportFolders(in: root)
        XCTAssertEqual(read("454107D9/same.bin"), "new")
        XCTAssertEqual(read("454107D9/only-old.bin"), "O")
        XCTAssertEqual(read("454107D9/sub/x.bin"), "X")
        XCTAssertEqual(read("454107D9/sub/y.bin"), "Y")
        XCTAssertNil(read("454107D9/link/secret.bin"))
        XCTAssertEqual(read("outside/secret.bin"), "S")
        XCTAssertEqual(read("nfsmw/same.bin"), "old")   // conflicting file stays; dir kept
    }

    func testSymlinkedLegacyDirIsIgnored() throws {
        try write("elsewhere/f.bin", "F")
        try fm.createSymbolicLink(at: root.appendingPathComponent("halo3"),
                                  withDestinationURL: root.appendingPathComponent("elsewhere"))
        LegacySupportMigration.migrateSupportFolders(in: root)
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("4D5307E6").path))
    }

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
