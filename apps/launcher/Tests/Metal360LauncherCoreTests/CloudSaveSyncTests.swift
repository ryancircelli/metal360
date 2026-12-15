// SPDX-License-Identifier: 0BSD

import Foundation
import XCTest
@testable import Metal360LauncherCore

final class CloudSaveSyncTests: XCTestCase {
    private var root: URL!
    private var local: URL!
    private var cloud: URL!
    private var sync: CloudSaveSync!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("cloud-sync-\(UUID().uuidString)")
        local = root.appendingPathComponent("local")
        cloud = root.appendingPathComponent("cloud")
        try fm.createDirectory(at: local, withIntermediateDirectories: true)
        sync = CloudSaveSync(savesRoot: cloud, coordinated: false)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    private func write(_ url: URL, _ text: String, age: TimeInterval = 0) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
    }

    private func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
    private var remote: URL { cloud.appendingPathComponent("415608C3") }

    func testFreshUpload() throws {
        try write(local.appendingPathComponent("a/slot.sav"), "one")
        try write(local.appendingPathComponent("cache/shader.bin"), "skip")
        let report = sync.syncTitle("415608C3", localDirectory: local)
        XCTAssertEqual(report.uploaded, 1)
        XCTAssertNil(report.error)
        XCTAssertEqual(read(remote.appendingPathComponent("a/slot.sav")), "one")
        XCTAssertFalse(fm.fileExists(atPath: remote.appendingPathComponent("cache").path))
    }

    func testFreshDownload() throws {
        try write(remote.appendingPathComponent("slot.sav"), "cloud")
        let report = sync.syncTitle("415608C3", localDirectory: local)
        XCTAssertEqual(report.downloaded, 1)
        XCTAssertEqual(read(local.appendingPathComponent("slot.sav")), "cloud")
    }

    func testNewestWinsAndKeepsBackups() throws {
        try write(local.appendingPathComponent("slot.sav"), "new", age: 0)
        try write(remote.appendingPathComponent("slot.sav"), "old", age: 100)
        var report = sync.syncTitle("415608C3", localDirectory: local)
        XCTAssertEqual(report.conflictsBackedUp, 1)
        XCTAssertEqual(read(remote.appendingPathComponent("slot.sav")), "new")
        let backups = try fm.contentsOfDirectory(atPath: remote.appendingPathComponent(".sync-conflicts").path)
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(read(remote.appendingPathComponent(".sync-conflicts/\(backups[0])")), "old")

        // Remote newer: local copy is backed up locally, then replaced.
        try write(remote.appendingPathComponent("slot.sav"), "newest", age: -50)
        report = sync.syncTitle("415608C3", localDirectory: local)
        XCTAssertEqual(report.downloaded, 1)
        XCTAssertEqual(read(local.appendingPathComponent("slot.sav")), "newest")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: local.appendingPathComponent(".sync-conflicts").path).count, 1)
    }

    func testOnlyLastFiveBackupsKept() throws {
        for i in 0..<8 {
            try write(local.appendingPathComponent("slot.sav"), "v\(i)", age: Double(100 - i * 10))
            try write(remote.appendingPathComponent("slot.sav"), "r\(i)", age: Double(200 - i))
            _ = sync.syncTitle("415608C3", localDirectory: local)
            Thread.sleep(forTimeInterval: 0.01)
        }
        let backups = try fm.contentsOfDirectory(atPath: remote.appendingPathComponent(".sync-conflicts").path)
        XCTAssertEqual(backups.count, CloudSaveSync.keptBackups)
    }

    func testSymlinkAndHiddenSkipped() throws {
        try write(root.appendingPathComponent("outside.txt"), "x")
        try fm.createSymbolicLink(at: local.appendingPathComponent("link.sav"), withDestinationURL: root.appendingPathComponent("outside.txt"))
        try write(local.appendingPathComponent(".tmp.sav"), "hidden")
        let report = sync.syncTitle("415608C3", localDirectory: local)
        XCTAssertEqual(report.uploaded, 0)
        XCTAssertFalse(fm.fileExists(atPath: remote.appendingPathComponent("link.sav").path))
        XCTAssertFalse(fm.fileExists(atPath: remote.appendingPathComponent(".tmp.sav").path))
    }

    func testSecondSyncIsNoOp() throws {
        try write(local.appendingPathComponent("slot.sav"), "one")
        try write(remote.appendingPathComponent("other.sav"), "two")
        _ = sync.syncTitle("415608C3", localDirectory: local)
        let report = sync.syncTitle("415608C3", localDirectory: local)
        XCTAssertEqual([report.uploaded, report.downloaded, report.conflictsBackedUp, report.skipped], [0, 0, 0, 0])
        XCTAssertFalse(fm.fileExists(atPath: local.appendingPathComponent(".sync-conflicts").path))
    }

    func testDisabledByDefault() {
        UserDefaults.standard.removeObject(forKey: CloudSaveSync.enabledKey)
        XCTAssertFalse(CloudSaveSync.isEnabled)
    }

    func testPickedFolderIsUsedAndBackgroundSyncReports() throws {
        defer {
            UserDefaults.standard.removeObject(forKey: CloudSaveSync.enabledKey)
            UserDefaults.standard.removeObject(forKey: CloudSaveSync.customSyncRootBookmarkKey)
        }
        try fm.createDirectory(at: cloud, withIntermediateDirectories: true)
        try CloudSaveSync.setCustomSyncRoot(cloud)
        XCTAssertEqual(CloudSaveSync.withSavesRoot { $0.resolvingSymlinksInPath().path }, cloud.resolvingSymlinksInPath().path)

        CloudSaveSync.isEnabled = true
        try write(local.appendingPathComponent("slot.sav"), "one")
        let done = expectation(description: "sync")
        CloudSaveSync.syncInBackground(titleKey: "415608C3", localDirectory: local, timeout: 30) { report, timedOut in
            XCTAssertFalse(timedOut)
            XCTAssertEqual(report?.uploaded, 1)
            done.fulfill()
        }
        wait(for: [done], timeout: 30)
        XCTAssertEqual(read(cloud.appendingPathComponent("415608C3/slot.sav")), "one")
    }
}
