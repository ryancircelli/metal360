// SPDX-License-Identifier: 0BSD

import XCTest
@testable import Metal360LauncherCore

final class GamePatchTests: XCTestCase {
    private var tempRoot: URL!
    private var supportDir: URL!
    private var cacheDir: URL!
    private var defaultsSuiteName: String!
    private var userDefaults: UserDefaults!

    private let sampleShaA = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    private let sampleShaB = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
    private let sampleTitleID = "454107D9"

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("metal360-patch-tests-\(UUID().uuidString)", isDirectory: true)
        supportDir = tempRoot.appendingPathComponent("Support", isDirectory: true)
        cacheDir = tempRoot.appendingPathComponent("Cache", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        defaultsSuiteName = "metal360.gamepatch.tests.\(UUID().uuidString)"
        userDefaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuiteName))
    }

    override func tearDownWithError() throws {
        userDefaults?.removePersistentDomain(forName: defaultsSuiteName)
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func makeStore() -> GamePatchStore {
        GamePatchStore(
            supportDirectory: supportDir,
            cacheDirectory: cacheDir,
            userDefaults: userDefaults
        )
    }

    // MARK: - TOML Parsing (All Data Types)

    func testParsesAllSupportedWriteTypesAndMetadata() throws {
        let toml = """
        # Full schema exercise with comments and underscores
        title_name = "Example Title"
        title_id = "454107d9" # lowercase accepted and canonicalized
        xex_sha256 = "\(sampleShaA.uppercased())" # uppercase accepted and canonicalized

        [[patch]]
        name = "60 FPS Unlock"
        author = "Community"
        category = "framerate"
        description = "Removes 30 FPS cap.\\nTested on TU1."
        is_enabled = false

        [[patch.be8]]
        address = 0x8200_0001
        value = 0x7F

        [[patch.be16]]
        address = 0x8200_0010
        value = 0x1234

        [[patch.be32]]
        address = 0x8200_1234
        value = 0x6000_0000 # PPC nop

        [[patch.be64]]
        address = 0x8200_2000
        value = 0x0123_4567_89AB_CDEF

        [[patch.f32]]
        address = 0x8200_3000
        value = 60.0

        [[patch.f64]]
        address = 0x8200_3100
        value = 0.016666666666666666

        [[patch.bytes]]
        address = 0x9000_0400 # valid auxiliary module address
        value = "48 00 00 10 DE AD BE EF"

        [[patch]]
        name = 'Skip Intro Logos'
        author = "CleanRoom"
        category = "qol"
        description = "Skips startup splash sequence."
        is_enabled = true

        [[patch.be32]]
        address = 0x8200_4000
        value = 0x38600001
        """

        let doc = try GamePatchDocument.parse(toml: toml, sourceFileName: "example.patch.toml")
        XCTAssertEqual(doc.titleName, "Example Title")
        XCTAssertEqual(doc.titleID, "454107D9")
        XCTAssertEqual(doc.xexSha256, sampleShaA)
        XCTAssertEqual(doc.sourceFileName, "example.patch.toml")
        XCTAssertEqual(doc.patches.count, 2)

        let first = doc.patches[0]
        XCTAssertEqual(first.name, "60 FPS Unlock")
        XCTAssertEqual(first.author, "Community")
        XCTAssertEqual(first.category, .framerate)
        XCTAssertEqual(first.description, "Removes 30 FPS cap.\nTested on TU1.")
        XCTAssertFalse(first.defaultEnabled)
        XCTAssertEqual(first.writes.count, 7)

        XCTAssertEqual(first.writes[0], GamePatchWrite(address: 0x8200_0001, value: .be8(0x7F)))
        XCTAssertEqual(first.writes[1], GamePatchWrite(address: 0x8200_0010, value: .be16(0x1234)))
        XCTAssertEqual(first.writes[2], GamePatchWrite(address: 0x8200_1234, value: .be32(0x6000_0000)))
        XCTAssertEqual(first.writes[3], GamePatchWrite(address: 0x8200_2000, value: .be64(0x0123_4567_89AB_CDEF)))
        XCTAssertEqual(first.writes[4], GamePatchWrite(address: 0x8200_3000, value: .f32(60.0)))
        XCTAssertEqual(first.writes[5], GamePatchWrite(address: 0x8200_3100, value: .f64(0.016666666666666666)))
        XCTAssertEqual(
            first.writes[6],
            GamePatchWrite(address: 0x9000_0400, value: .bytes([0x48, 0x00, 0x00, 0x10, 0xDE, 0xAD, 0xBE, 0xEF]))
        )

        let second = doc.patches[1]
        XCTAssertEqual(second.name, "Skip Intro Logos")
        XCTAssertEqual(second.category, .qol)
        XCTAssertTrue(second.defaultEnabled)
        XCTAssertEqual(second.writes, [GamePatchWrite(address: 0x8200_4000, value: .be32(0x3860_0001))])
    }

    func testAllCategoriesParseAndRoundTrip() throws {
        let toml = """
        title_name = "Category Test"
        title_id = "\(sampleTitleID)"
        xex_sha256 = "\(sampleShaA)"

        [[patch]]
        name = "FPS"
        category = "framerate"
        [[patch.be32]]
        address = 0x82001000
        value = 0x60000000

        [[patch]]
        name = "FOV"
        category = "visuals"
        [[patch.f32]]
        address = 0x82001010
        value = 90.0

        [[patch]]
        name = "Skip Intro"
        category = "qol"
        [[patch.be8]]
        address = 0x82001020
        value = 1

        [[patch]]
        name = "Audio Fix"
        category = "audio"
        [[patch.be16]]
        address = 0x82001030
        value = 0x0100
        """

        let doc = try GamePatchDocument.parse(toml: toml)
        XCTAssertEqual(doc.patches.map(\.category), [.framerate, .visuals, .qol, .audio])

        let serialized = doc.serializedTOML()
        let reparsed = try GamePatchDocument.parse(toml: serialized)
        XCTAssertEqual(reparsed, doc)
    }

    // MARK: - Strict Validation & Rejection Tests

    func testRejectsInvalidTitleIDAndSha256() {
        let badTitleID = """
        title_name = "Test"
        title_id = "454107"
        xex_sha256 = "\(sampleShaA)"

        [[patch]]
        name = "P1"
        [[patch.be32]]
        address = 0x82001000
        value = 0x60000000
        """
        XCTAssertThrowsError(try GamePatchDocument.parse(toml: badTitleID)) { error in
            XCTAssertEqual(error as? GamePatchParseError, .invalidTitleID("454107", line: 2))
        }

        let shortSha = """
        title_name = "Test"
        title_id = "\(sampleTitleID)"
        xex_sha256 = "0123456789abcdef"

        [[patch]]
        name = "P1"
        [[patch.be32]]
        address = 0x82001000
        value = 0x60000000
        """
        XCTAssertThrowsError(try GamePatchDocument.parse(toml: shortSha)) { error in
            XCTAssertEqual(error as? GamePatchParseError, .invalidXexSha256("0123456789abcdef", line: 3))
        }

        let nonHexSha = """
        title_name = "Test"
        title_id = "\(sampleTitleID)"
        xex_sha256 = "\(String(repeating: "z", count: 64))"

        [[patch]]
        name = "P1"
        [[patch.be32]]
        address = 0x82001000
        value = 0x60000000
        """
        XCTAssertThrowsError(try GamePatchDocument.parse(toml: nonHexSha)) { error in
            XCTAssertEqual(error as? GamePatchParseError, .invalidXexSha256(String(repeating: "z", count: 64), line: 3))
        }

        let missingSha = """
        title_name = "Test"
        title_id = "\(sampleTitleID)"

        [[patch]]
        name = "P1"
        [[patch.be32]]
        address = 0x82001000
        value = 0x60000000
        """
        XCTAssertThrowsError(try GamePatchDocument.parse(toml: missingSha)) { error in
            XCTAssertEqual(error as? GamePatchParseError, .missingRequiredField(field: "xex_sha256", context: "root header"))
        }
    }

    func testRejectsOutOfBoundsAndStraddlingAddresses() {
        let lowAddress = """
        title_name = "Test"
        title_id = "\(sampleTitleID)"
        xex_sha256 = "\(sampleShaA)"

        [[patch]]
        name = "Kernel Write"
        [[patch.be32]]
        address = 0x81FF_FFFC
        value = 0x60000000
        """
        XCTAssertThrowsError(try GamePatchDocument.parse(toml: lowAddress)) { error in
            XCTAssertEqual(
                error as? GamePatchParseError,
                .addressOutOfBounds(address: 0x81FF_FFFC, byteWidth: 4, line: 8)
            )
        }

        let highAddress = """
        title_name = "Test"
        title_id = "\(sampleTitleID)"
        xex_sha256 = "\(sampleShaA)"

        [[patch]]
        name = "MMIO Write"
        [[patch.be32]]
        address = 0xA000_0000
        value = 0x60000000
        """
        XCTAssertThrowsError(try GamePatchDocument.parse(toml: highAddress)) { error in
            XCTAssertEqual(
                error as? GamePatchParseError,
                .addressOutOfBounds(address: 0xA000_0000, byteWidth: 4, line: 8)
            )
        }

        let straddlingBoundary = """
        title_name = "Test"
        title_id = "\(sampleTitleID)"
        xex_sha256 = "\(sampleShaA)"

        [[patch]]
        name = "Straddle"
        [[patch.be32]]
        address = 0x8FFF_FFFE
        value = 0x60000000
        """
        XCTAssertThrowsError(try GamePatchDocument.parse(toml: straddlingBoundary)) { error in
            XCTAssertEqual(
                error as? GamePatchParseError,
                .addressOutOfBounds(address: 0x8FFF_FFFE, byteWidth: 4, line: 8)
            )
        }
    }

    func testRejectsMalformedValuesCategoriesAndEmptyPatches() {
        let be8Overflow = """
        title_name = "Test"
        title_id = "\(sampleTitleID)"
        xex_sha256 = "\(sampleShaA)"

        [[patch]]
        name = "Overflow"
        [[patch.be8]]
        address = 0x82001000
        value = 0x100
        """
        XCTAssertThrowsError(try GamePatchDocument.parse(toml: be8Overflow)) { error in
            XCTAssertEqual(error as? GamePatchParseError, .invalidValue(type: "be8", raw: "0x100", line: 9))
        }

        let oddBytes = """
        title_name = "Test"
        title_id = "\(sampleTitleID)"
        xex_sha256 = "\(sampleShaA)"

        [[patch]]
        name = "Odd Hex"
        [[patch.bytes]]
        address = 0x82001000
        value = "ABC"
        """
        XCTAssertThrowsError(try GamePatchDocument.parse(toml: oddBytes)) { error in
            XCTAssertEqual(error as? GamePatchParseError, .invalidValue(type: "bytes", raw: "\"ABC\"", line: 9))
        }

        let badCategory = """
        title_name = "Test"
        title_id = "\(sampleTitleID)"
        xex_sha256 = "\(sampleShaA)"

        [[patch]]
        name = "Weird"
        category = "cheats"
        [[patch.be32]]
        address = 0x82001000
        value = 0x60000000
        """
        XCTAssertThrowsError(try GamePatchDocument.parse(toml: badCategory)) { error in
            XCTAssertEqual(error as? GamePatchParseError, .invalidCategory("cheats", line: 7))
        }

        let emptyPatch = """
        title_name = "Test"
        title_id = "\(sampleTitleID)"
        xex_sha256 = "\(sampleShaA)"

        [[patch]]
        name = "No Writes"
        """
        XCTAssertThrowsError(try GamePatchDocument.parse(toml: emptyPatch)) { error in
            XCTAssertEqual(error as? GamePatchParseError, .emptyPatch(name: "No Writes"))
        }

        let noPatches = """
        title_name = "Test"
        title_id = "\(sampleTitleID)"
        xex_sha256 = "\(sampleShaA)"
        """
        XCTAssertThrowsError(try GamePatchDocument.parse(toml: noPatches)) { error in
            XCTAssertEqual(error as? GamePatchParseError, .noPatchesDefined)
        }
    }

    // MARK: - SHA-256 Gating, Persistence, and Active-Patches Export

    func testTogglePersistenceAcrossStoreInstances() throws {
        let toml = """
        title_name = "Example Title"
        title_id = "\(sampleTitleID)"
        xex_sha256 = "\(sampleShaA)"

        [[patch]]
        name = "60 FPS Unlock"
        category = "framerate"
        is_enabled = false
        [[patch.be32]]
        address = 0x82001234
        value = 0x60000000

        [[patch]]
        name = "Wide FOV"
        category = "visuals"
        is_enabled = true
        [[patch.f32]]
        address = 0x82002000
        value = 95.0
        """

        let store1 = makeStore()
        _ = try store1.importPatch(tomlText: toml, fileName: "community.patch.toml", expectedTitleKey: sampleTitleID)

        let initialItems = store1.items(for: sampleTitleID, activeXexSha256: sampleShaA)
        XCTAssertEqual(initialItems.count, 2)
        XCTAssertFalse(initialItems[0].isEnabled)
        XCTAssertTrue(initialItems[1].isEnabled)

        // Toggle both patches in store1
        store1.setEnabled(true, patchName: "60 FPS Unlock", titleKey: sampleTitleID, xexSha256: sampleShaA)
        store1.setEnabled(false, patchName: "Wide FOV", titleKey: sampleTitleID, xexSha256: sampleShaA)

        // Reload in a brand-new store instance sharing the same UserDefaults
        let store2 = makeStore()
        let reloadedItems = store2.items(for: sampleTitleID, activeXexSha256: sampleShaA)
        XCTAssertEqual(reloadedItems.count, 2)
        XCTAssertTrue(reloadedItems[0].isEnabled)
        XCTAssertFalse(reloadedItems[1].isEnabled)

        // Safety reset disables everything (including is_enabled = true defaults)
        store2.disableAll(for: sampleTitleID)
        let afterReset = makeStore().items(for: sampleTitleID, activeXexSha256: sampleShaA)
        XCTAssertTrue(afterReset.allSatisfy { !$0.isEnabled })
    }

    func testSha256MismatchGatingAndActivePatchesFileExport() throws {
        let tu1Toml = """
        title_name = "Example Title"
        title_id = "\(sampleTitleID)"
        xex_sha256 = "\(sampleShaA)"

        [[patch]]
        name = "60 FPS Unlock"
        author = "Community"
        category = "framerate"
        description = "Unlocks framerate on TU1."
        is_enabled = false
        [[patch.be32]]
        address = 0x82001234
        value = 0x60000000

        [[patch]]
        name = "FOV 90"
        author = "Community"
        category = "visuals"
        is_enabled = false
        [[patch.f32]]
        address = 0x82002200
        value = 90.0
        """

        let tu2Toml = """
        title_name = "Example Title"
        title_id = "\(sampleTitleID)"
        xex_sha256 = "\(sampleShaB)"

        [[patch]]
        name = "60 FPS Unlock TU2"
        author = "Community"
        category = "framerate"
        description = "Unlocks framerate on TU2."
        is_enabled = true
        [[patch.be32]]
        address = 0x82009990
        value = 0x60000000
        """

        let store = makeStore()
        _ = try store.importPatch(tomlText: tu1Toml, fileName: "tu1.patch.toml", expectedTitleKey: sampleTitleID)
        _ = try store.importPatch(tomlText: tu2Toml, fileName: "tu2.patch.toml", expectedTitleKey: sampleTitleID)

        // When active title is TU1 (sampleShaA), TU2 patches must show mismatch and never emit
        let itemsForTU1 = store.items(for: sampleTitleID, activeXexSha256: sampleShaA)
        XCTAssertEqual(itemsForTU1.count, 3)
        XCTAssertEqual(itemsForTU1.filter { $0.hashStatus == .matched }.count, 2)
        XCTAssertEqual(itemsForTU1.filter { $0.hashStatus.isMismatch }.count, 1)

        // Even though TU2 has is_enabled = true, 0 TU1 patches are enabled -> empty env dict!
        let envNoEnabledTU1 = store.launchEnvironmentOverrides(for: sampleTitleID, xexSha256: sampleShaA)
        XCTAssertTrue(envNoEnabledTU1.isEmpty)

        // Unknown / nil SHA-256 also emits nothing for safety
        let envNilSha = store.launchEnvironmentOverrides(for: sampleTitleID, xexSha256: nil)
        XCTAssertTrue(envNilSha.isEmpty)

        // Enable one TU1 patch and verify merged active-patches TOML export
        store.setEnabled(true, patchName: "60 FPS Unlock", titleKey: sampleTitleID, xexSha256: sampleShaA)
        let envTU1 = store.launchEnvironmentOverrides(for: sampleTitleID, xexSha256: sampleShaA)
        let activePath = try XCTUnwrap(envTU1[GamePatchStore.environmentKey])
        let activeURL = URL(fileURLWithPath: activePath)
        XCTAssertEqual(activeURL.lastPathComponent, "\(sampleTitleID).active-patches.toml")
        XCTAssertTrue(FileManager.default.fileExists(atPath: activePath))

        let exportedDoc = try GamePatchDocument.parse(contentsOf: activeURL)
        XCTAssertEqual(exportedDoc.titleID, sampleTitleID)
        XCTAssertEqual(exportedDoc.xexSha256, sampleShaA)
        XCTAssertEqual(exportedDoc.patches.map(\.name), ["60 FPS Unlock"])
        XCTAssertTrue(exportedDoc.patches[0].defaultEnabled)
        XCTAssertEqual(
            exportedDoc.patches[0].writes,
            [GamePatchWrite(address: 0x8200_1234, value: .be32(0x6000_0000))]
        )

        // Switching to TU2 emits ONLY the TU2 patch
        let envTU2 = store.launchEnvironmentOverrides(for: sampleTitleID, xexSha256: sampleShaB)
        let activeTU2URL = URL(fileURLWithPath: try XCTUnwrap(envTU2[GamePatchStore.environmentKey]))
        let exportedTU2 = try GamePatchDocument.parse(contentsOf: activeTU2URL)
        XCTAssertEqual(exportedTU2.xexSha256, sampleShaB)
        XCTAssertEqual(exportedTU2.patches.map(\.name), ["60 FPS Unlock TU2"])

        // Disabling all cleans up the cached active-patches file and returns empty env dict
        store.disableAll(for: sampleTitleID)
        let envAfterDisable = store.launchEnvironmentOverrides(for: sampleTitleID, xexSha256: sampleShaA)
        XCTAssertTrue(envAfterDisable.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: activePath))
    }

    func testImportFromFileURLRejectsMismatchedTitleIDAndSurfacesMalformedFiles() throws {
        let store = makeStore()

        let wrongTitleToml = """
        title_name = "Other Game"
        title_id = "415608C3"
        xex_sha256 = "\(sampleShaA)"

        [[patch]]
        name = "P1"
        [[patch.be32]]
        address = 0x82001000
        value = 0x60000000
        """
        let externalURL = tempRoot.appendingPathComponent("other.patch.toml")
        try Data(wrongTitleToml.utf8).write(to: externalURL)

        XCTAssertThrowsError(
            try store.importPatch(from: externalURL, expectedTitleKey: sampleTitleID)
        ) { error in
            XCTAssertEqual(
                error as? GamePatchStoreError,
                .titleIDMismatch(expected: sampleTitleID, actual: "415608C3")
            )
        }

        // Drop a malformed file directly into Patches/<TITLE_ID>/ and verify reload reports a load issue
        let titlePatchesDir = store.patchesDirectory(for: sampleTitleID)
        try FileManager.default.createDirectory(at: titlePatchesDir, withIntermediateDirectories: true)
        let brokenURL = titlePatchesDir.appendingPathComponent("broken.patch.toml")
        try Data("title_name = \"Broken\"\ntitle_id = \"INVALID\"\n".utf8).write(to: brokenURL)

        let docs = store.reload(for: sampleTitleID)
        XCTAssertTrue(docs.isEmpty)
        let issues = store.loadIssues(for: sampleTitleID)
        XCTAssertEqual(issues.count, 1)
        XCTAssertEqual(issues[0].fileURL.lastPathComponent, "broken.patch.toml")
    }
}
