// SPDX-License-Identifier: 0BSD

import XCTest
@testable import Metal360LauncherCore

final class ContentCatalogTests: XCTestCase {
    private let nights = "6AE5772224F8D86683B03E3A1B7509A48D1D4AAE58"

    private func summary(label: String?, packages: [String]) -> M360ArchiveSummary {
        M360ArchiveSummary(
            totalSize: 1, discCount: 1, updateLabel: label, dlcCount: packages.count,
            dlcs: packages.map { .init(name: $0, size: 100) },
            shaderSeedFileCount: 0, shaderSeedBytes: 0, shaderPrebuildFileCount: 0, shaderPrebuildBytes: 0, hasCover: false)
    }

    func testBundledCatalogLoadsAllTitles() throws {
        let catalog = try XCTUnwrap(ContentCatalog.bundled)
        XCTAssertEqual(catalog.titles.count, 12)
        XCTAssertEqual(catalog.titles["415608C3"]?.dlcs.count, 8)
        XCTAssertEqual(catalog.titles["555307D4"]?.dlcs.count, 0)
    }

    func testMissingTitleUpdateWarnsForPeggleNights() throws {
        let audit = try XCTUnwrap(ContentCatalog.bundled?.audit(titleID: "58410889", summary: summary(label: nil, packages: [nights])))
        XCTAssertEqual(audit.status, .missing)
        XCTAssertEqual(audit.badgeText, "Missing TU2 — Required for Peggle Nights DLC")
        XCTAssertEqual(audit.dlcCountLine, "1 of 1 DLCs installed")
    }

    func testCurrentAndOutdatedTitleUpdate() throws {
        let catalog = try XCTUnwrap(ContentCatalog.bundled)
        let current = try XCTUnwrap(catalog.audit(titleID: "58410889", summary: summary(label: "TU2", packages: [nights])))
        XCTAssertEqual(current.status, .upToDate)
        XCTAssertEqual(current.badgeText, "TU2 · Latest")
        let old = try XCTUnwrap(catalog.audit(titleID: "415608c3", summary: summary(label: "TU2", packages: [])))
        XCTAssertEqual(old.status, .outdated)
        XCTAssertEqual(old.badgeText, "TU2 installed · TU18 available")
    }

    func testInstalledVersusMissingDLC() throws {
        let revolution = "303D76C31440625195B6B338D4F88241661B782E41"
        let audit = try XCTUnwrap(ContentCatalog.bundled?.audit(titleID: "415608C3", summary: summary(label: "TU2", packages: [revolution])))
        XCTAssertEqual(audit.installed.map(\.dlc.name), ["Revolution"])
        XCTAssertEqual(audit.missing.count, 7)
        XCTAssertNil(ContentCatalog.bundled?.audit(titleID: "DEADBEEF", summary: summary(label: nil, packages: [])))
    }

    func testSwiftResourceMatchesCanonicalCopy() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let canonical = try Data(contentsOf: root.appendingPathComponent("catalog/content-catalog.json"))
        let url = try XCTUnwrap(Bundle.module.url(forResource: "content-catalog", withExtension: "json"))
        XCTAssertEqual(try Data(contentsOf: url), canonical)
    }
}
