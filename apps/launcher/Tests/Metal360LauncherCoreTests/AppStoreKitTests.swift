// SPDX-License-Identifier: 0BSD

import XCTest
@testable import Metal360BladesUI
@testable import Metal360LauncherCore

final class AppStoreKitTests: XCTestCase {
    func testDisplayStringsAreTrademarkFree() {
        for s in AppStoreCompliance.DisplayString.allCases {
            XCTAssertTrue(AppStoreCompliance.trademarkHits(in: s.text).isEmpty, s.text)
        }
        XCTAssertEqual(AppStoreCompliance.DisplayString.guide.text, "Console Guide")
        XCTAssertEqual(AppStoreCompliance.trademarkHits(in: "Xbox Live"), ["xbox", "xbox live"])
    }

    func testEngineEnvironmentFollowsBuildFlavour() {
        let expected = AppStoreCompliance.isAppStoreBuild ? "false" : "true"
        XCTAssertEqual(AppStoreCompliance.engineEnvironment["REX_CVAR_GPU_METAL_ALLOW_EXTERNAL_PREBUILD"], expected)
        XCTAssertEqual(AppStoreCompliance.allowsExternalGameModules, !AppStoreCompliance.isAppStoreBuild)
    }

    func testPackArgumentsForFolderAndISO() throws {
        var b = MacPackerCommandBuilder()
        XCTAssertThrowsError(try b.packArguments())
        b.source = URL(fileURLWithPath: "/g/Disc")
        b.output = URL(fileURLWithPath: "/o/game.m360")
        b.extraPackages = [URL(fileURLWithPath: "/u/tu2")]
        b.shaderSeedDir = URL(fileURLWithPath: "/s")
        XCTAssertEqual(try b.packArguments(), ["pack-m360", "--game-dir", "/g/Disc", "--stfs", "/u/tu2", "--shader-seed-dir", "/s", "-o", "/o/game.m360"])
        b.includeShaderSeed = false
        b.source = URL(fileURLWithPath: "/g/disc.ISO")
        XCTAssertEqual(try b.packArguments(), ["pack-m360", "--iso", "/g/disc.ISO", "--stfs", "/u/tu2", "-o", "/o/game.m360"])
    }

    func testPushArguments() throws {
        var b = MacPackerCommandBuilder()
        XCTAssertThrowsError(try b.pushArguments())
        b.output = URL(fileURLWithPath: "/o/game.m360")
        XCTAssertEqual(try b.pushArguments(), ["push", "/o/game.m360"])
        b.host = " 192.168.1.5:8765 "
        XCTAssertEqual(try b.pushArguments(), ["push", "/o/game.m360", "--host", "192.168.1.5:8765"])
        b.pin = " 4821 "
        XCTAssertEqual(try b.pushArguments(), ["push", "/o/game.m360", "--host", "192.168.1.5:8765", "--pin", "4821"])
        b.host = ""
        XCTAssertEqual(try b.pushArguments(), ["push", "/o/game.m360", "--pin", "4821"])
    }

    func testStagingStripsSystemUpdate() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("l110-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let disc = root.appendingPathComponent("disc")
        for n in ["default.xex", "$SystemUpdate"] { try fm.createDirectory(at: disc.appendingPathComponent(n), withIntermediateDirectories: true) }
        var b = MacPackerCommandBuilder()
        b.source = disc
        let staged = try XCTUnwrap(b.stageGameDir(in: root))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: staged.path), ["default.xex"])
        b.stripSystemUpdate = false
        XCTAssertNil(try b.stageGameDir(in: root))
        XCTAssertEqual(b.stagedEntries(of: ["a", "$SystemUpdate"]), ["a", "$SystemUpdate"])
    }

    func testAcknowledgementsCoverLGPLComponentsAndAreClean() {
        let names = OpenSourceNotices.components.map(\.name)
        XCTAssertEqual(Set(names).count, names.count)
        for lgpl in ["FFmpeg", "libmspack"] {
            XCTAssertTrue(OpenSourceNotices.components.contains { $0.name == lgpl && $0.license.hasPrefix("LGPL-2.1") })
        }
        XCTAssertTrue(OpenSourceNotices.components.allSatisfy { $0.url.scheme == "https" })
        XCTAssertEqual(OpenSourceNotices.components.flatMap { AppStoreCompliance.trademarkHits(in: $0.name) }, [])
    }
}
