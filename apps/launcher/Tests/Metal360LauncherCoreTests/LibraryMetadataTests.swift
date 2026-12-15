// SPDX-License-Identifier: 0BSD

import XCTest
@testable import Metal360LauncherCore

final class LibraryMetadataTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var coversDir: URL!

    override func setUpWithError() throws {
        suiteName = "metal360.libraryMeta.tests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        coversDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("custom-covers-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: coversDir)
    }

    private func makeStore(now: @escaping () -> Date = Date.init) -> LibraryMetadataStore {
        LibraryMetadataStore(
            userDefaults: defaults,
            customCoversDirectory: coversDir,
            now: now
        )
    }

    private func makeGame(
        id: String,
        titleId: String? = nil,
        name: String,
        installed: Bool = true,
        universalVMOnly: Bool = false
    ) -> GameEntry {
        let dummyURL = URL(fileURLWithPath: "/tmp/\(id)")
        let source: GameSource = .iOSModule(
            manifestURL: dummyURL.appendingPathComponent("manifest.json"),
            dylibURL: dummyURL.appendingPathComponent("libgame.dylib"),
            assetsURL: installed ? dummyURL.appendingPathComponent("game.m360") : nil,
            assetsImported: installed
        )
        return GameEntry(
            gameID: id,
            titleId: titleId,
            displayName: name,
            bundleIdentifier: "io.metal360.\(id)",
            version: "1.0",
            source: source,
            universalVMOnly: universalVMOnly
        )
    }

    private var samplePNGData: Data {
        Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
    }

    private var sampleJPEGData: Data {
        Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46])
    }

    // MARK: - Playtime Formatting & Accumulation

    func testPlaytimeFormatting() {
        XCTAssertEqual(GameUserMetadata.formatPlaytime(0), "Never played")
        XCTAssertEqual(GameUserMetadata.formatPlaytime(-42), "Never played")
        XCTAssertEqual(GameUserMetadata.formatPlaytime(.nan), "Never played")
        XCTAssertEqual(GameUserMetadata.formatPlaytime(1), "<1m")
        XCTAssertEqual(GameUserMetadata.formatPlaytime(59), "<1m")
        XCTAssertEqual(GameUserMetadata.formatPlaytime(60), "1m")
        XCTAssertEqual(GameUserMetadata.formatPlaytime(45 * 60), "45m")
        XCTAssertEqual(GameUserMetadata.formatPlaytime(2 * 3600), "2h")
        XCTAssertEqual(GameUserMetadata.formatPlaytime(12 * 3600 + 40 * 60), "12h 40m")

        let neverPlayed = GameUserMetadata()
        XCTAssertEqual(neverPlayed.formattedPlaytime, "Never played")

        let quickLaunch = GameUserMetadata(totalPlaySeconds: 0, launchCount: 1)
        XCTAssertEqual(quickLaunch.formattedPlaytime, "<1m")
    }

    func testSessionAccumulationAndLaunchCount() {
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)
        let store = makeStore(now: { currentTime })

        XCTAssertFalse(store.isSessionActive(for: "415608C3"))
        XCTAssertEqual(store.endSession(titleKey: "415608C3"), 0)

        // Session 1: 45 minutes
        store.beginSession(titleKey: "415608c3")
        XCTAssertTrue(store.isSessionActive(for: "415608C3"))
        XCTAssertEqual(store.metadata(for: "415608C3").launchCount, 1)

        currentTime = currentTime.addingTimeInterval(45 * 60)
        let elapsed1 = store.endSession(titleKey: "415608C3")
        XCTAssertEqual(elapsed1, 45 * 60, accuracy: 0.001)
        XCTAssertFalse(store.isSessionActive(for: "415608C3"))
        XCTAssertEqual(store.formattedPlaytime(for: "415608C3"), "45m")
        XCTAssertEqual(store.metadata(for: "415608C3").lastPlayedAt, currentTime)

        // Session 2: 11 hours 55 minutes -> total 12h 40m
        currentTime = currentTime.addingTimeInterval(3600)
        store.beginSession(titleKey: "415608C3")
        currentTime = currentTime.addingTimeInterval(11 * 3600 + 55 * 60)
        let elapsed2 = store.endSession(titleKey: "415608C3")
        XCTAssertEqual(elapsed2, 11 * 3600 + 55 * 60, accuracy: 0.001)
        XCTAssertEqual(store.metadata(for: "415608C3").launchCount, 2)
        XCTAssertEqual(store.formattedPlaytime(for: "415608C3"), "12h 40m")
    }

    func testOverlappingBeginSessionClosesPreviousCleanly() {
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)
        let store = makeStore(now: { currentTime })

        store.beginSession(titleKey: "58410889")
        currentTime = currentTime.addingTimeInterval(120)
        store.beginSession(titleKey: "58410889")
        currentTime = currentTime.addingTimeInterval(180)
        _ = store.endSession(titleKey: "58410889")

        let meta = store.metadata(for: "58410889")
        XCTAssertEqual(meta.launchCount, 2)
        XCTAssertEqual(meta.totalPlaySeconds, 300, accuracy: 0.001)
        XCTAssertEqual(meta.formattedPlaytime, "5m")
    }

    // MARK: - Favorites

    func testFavoritesToggleAndNormalization() {
        let store = makeStore()
        XCTAssertFalse(store.isFavorite(titleKey: "415608C3"))

        XCTAssertTrue(store.toggleFavorite(titleKey: "415608c3"))
        XCTAssertTrue(store.isFavorite(titleKey: "415608C3"))

        XCTAssertFalse(store.toggleFavorite(titleKey: "415608C3"))
        XCTAssertFalse(store.isFavorite(titleKey: "415608c3"))

        store.setFavorite(true, for: "zephyr")
        XCTAssertTrue(store.isFavorite(titleKey: "zephyr"))
        store.setFavorite(false, for: "zephyr")
        XCTAssertFalse(store.isFavorite(titleKey: "zephyr"))
    }

    // MARK: - Sort Orders & Filters

    func testAllSortOrdersAndFilters() {
        let store = makeStore()
        let gAlpha = makeGame(id: "alpha", titleId: "41560001", name: "Alpha Quest", installed: true, universalVMOnly: false)
        let gBravo = makeGame(id: "bravo", titleId: "41560002", name: "Bravo Racer", installed: false, universalVMOnly: true)
        let gCharlie = makeGame(id: "charlie", titleId: "41560003", name: "Charlie Tactics", installed: true, universalVMOnly: true)
        let gDelta = makeGame(id: "delta", titleId: "41560004", name: "Delta Arena", installed: false, universalVMOnly: false)
        let games = [gCharlie, gDelta, gAlpha, gBravo]

        let t1 = Date(timeIntervalSince1970: 1_700_000_100)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)
        let t3 = Date(timeIntervalSince1970: 1_700_000_300)

        // Alpha: played earliest, most playtime (5000s), not favorite
        store.addPlaytime(5000, for: gAlpha.titleKey, playedAt: t1)
        // Bravo: played second, medium playtime (1200s), favorite
        store.addPlaytime(1200, for: gBravo.titleKey, playedAt: t2)
        store.setFavorite(true, for: gBravo.titleKey)
        // Charlie: played most recently, least playtime (300s), not favorite
        store.addPlaytime(300, for: gCharlie.titleKey, playedAt: t3)
        // Delta: never played, favorite
        store.setFavorite(true, for: gDelta.titleKey)

        // Sort: .recent -> Charlie (t3), Bravo (t2), Alpha (t1), Delta (unplayed)
        XCTAssertEqual(
            store.sortAndFilter(games, filter: .all, sortOrder: .recent).map(\.gameID),
            ["charlie", "bravo", "alpha", "delta"]
        )

        // Sort: .alphabetical -> Alpha, Bravo, Charlie, Delta
        XCTAssertEqual(
            store.sortAndFilter(games, filter: .all, sortOrder: .alphabetical).map(\.gameID),
            ["alpha", "bravo", "charlie", "delta"]
        )

        // Sort: .mostPlayed -> Alpha (5000), Bravo (1200), Charlie (300), Delta (0)
        XCTAssertEqual(
            store.sortAndFilter(games, filter: .all, sortOrder: .mostPlayed).map(\.gameID),
            ["alpha", "bravo", "charlie", "delta"]
        )

        // Sort: .favoritesFirst -> Favorites (Bravo t2, Delta nil), then non-favorites (Charlie t3, Alpha t1)
        XCTAssertEqual(
            store.sortAndFilter(games, filter: .all, sortOrder: .favoritesFirst).map(\.gameID),
            ["bravo", "delta", "charlie", "alpha"]
        )

        // Filter: .favorites -> Bravo, Delta
        XCTAssertEqual(
            store.sortAndFilter(games, filter: .favorites, sortOrder: .alphabetical).map(\.gameID),
            ["bravo", "delta"]
        )

        // Filter: .installed -> Alpha, Charlie
        XCTAssertEqual(
            store.sortAndFilter(games, filter: .installed, sortOrder: .alphabetical).map(\.gameID),
            ["alpha", "charlie"]
        )

        // Filter: .universalVM -> Bravo, Charlie
        XCTAssertEqual(
            store.sortAndFilter(games, filter: .universalVM, sortOrder: .alphabetical).map(\.gameID),
            ["bravo", "charlie"]
        )
    }

    // MARK: - Custom Cover Art

    func testCustomCoverSaveLoadAndReset() throws {
        let store = makeStore()
        let titleKey = "415608c3"

        XCTAssertFalse(store.hasCustomCover(for: titleKey))
        XCTAssertNil(store.existingCustomCoverURL(for: titleKey))
        XCTAssertNil(store.loadCustomCoverData(for: titleKey))
        XCTAssertEqual(store.coverRevision, 0)

        // Save PNG
        let pngURL = try store.saveCustomCover(samplePNGData, for: titleKey)
        XCTAssertEqual(pngURL.lastPathComponent, "415608C3.png")
        XCTAssertTrue(store.hasCustomCover(for: "415608C3"))
        XCTAssertEqual(store.existingCustomCoverURL(for: "415608C3"), pngURL)
        XCTAssertEqual(store.loadCustomCoverData(for: "415608C3"), samplePNGData)
        XCTAssertEqual(store.coverRevision, 1)

        // Overwrite with JPEG
        _ = try store.saveCustomCover(sampleJPEGData, for: titleKey)
        XCTAssertEqual(store.loadCustomCoverData(for: titleKey), sampleJPEGData)
        XCTAssertEqual(store.coverRevision, 2)

        // Reset back to default
        try store.removeCustomCover(for: titleKey)
        XCTAssertFalse(store.hasCustomCover(for: titleKey))
        XCTAssertNil(store.loadCustomCoverData(for: titleKey))
        XCTAssertEqual(store.coverRevision, 3)

        // Removing again is a safe no-op
        try store.removeCustomCover(for: titleKey)
        XCTAssertEqual(store.coverRevision, 3)
    }

    func testCustomCoverValidationErrors() {
        let store = makeStore()

        XCTAssertThrowsError(try store.saveCustomCover(Data(), for: "415608C3")) { error in
            XCTAssertEqual(error as? CustomCoverError, .emptyData)
        }

        let invalidData = Data("not an image".utf8)
        XCTAssertThrowsError(try store.saveCustomCover(invalidData, for: "415608C3")) { error in
            XCTAssertEqual(error as? CustomCoverError, .unsupportedImageFormat)
        }

        var oversized = samplePNGData
        oversized.append(Data(count: LibraryMetadataStore.maxCoverSizeBytes))
        XCTAssertThrowsError(try store.saveCustomCover(oversized, for: "415608C3")) { error in
            XCTAssertEqual(
                error as? CustomCoverError,
                .fileTooLarge(bytes: oversized.count, maxBytes: LibraryMetadataStore.maxCoverSizeBytes)
            )
        }

        // Sanitized path prevents traversal
        let traversalURL = store.customCoverURL(for: "../evil/title")
        XCTAssertEqual(traversalURL.deletingLastPathComponent(), coversDir)
        XCTAssertFalse(traversalURL.lastPathComponent.contains("/"))
    }

    // MARK: - Persistence Round-Trip

    func testPersistenceRoundTrip() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let store1 = makeStore(now: { t0 })
        store1.toggleFavorite(titleKey: "415608C3")
        store1.beginSession(titleKey: "415608C3", at: t0)
        _ = store1.endSession(titleKey: "415608C3", at: t0.addingTimeInterval(2700))
        store1.sortOrder = .mostPlayed
        store1.filter = .favorites

        let store2 = makeStore()
        XCTAssertEqual(store2.sortOrder, .mostPlayed)
        XCTAssertEqual(store2.filter, .favorites)
        let meta = store2.metadata(for: "415608C3")
        XCTAssertTrue(meta.isFavorite)
        XCTAssertEqual(meta.launchCount, 1)
        XCTAssertEqual(meta.totalPlaySeconds, 2700, accuracy: 0.001)
        XCTAssertEqual(meta.lastPlayedAt, t0.addingTimeInterval(2700))
        XCTAssertEqual(meta.formattedPlaytime, "45m")
    }
}
