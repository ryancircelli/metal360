// SPDX-License-Identifier: 0BSD

import Foundation

/// Per-title user metadata tracked by the launcher (favorites, playtime, recency, launch count).
public struct GameUserMetadata: Codable, Equatable, Hashable, Sendable {
    public var isFavorite: Bool
    public var totalPlaySeconds: TimeInterval
    public var lastPlayedAt: Date?
    public var launchCount: Int

    public init(
        isFavorite: Bool = false,
        totalPlaySeconds: TimeInterval = 0,
        lastPlayedAt: Date? = nil,
        launchCount: Int = 0
    ) {
        self.isFavorite = isFavorite
        self.totalPlaySeconds = max(0, totalPlaySeconds.isFinite ? totalPlaySeconds : 0)
        self.lastPlayedAt = lastPlayedAt
        self.launchCount = max(0, launchCount)
    }

    private enum CodingKeys: String, CodingKey {
        case isFavorite
        case totalPlaySeconds
        case lastPlayedAt
        case launchCount
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.isFavorite = try container.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        let rawSeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .totalPlaySeconds) ?? 0
        self.totalPlaySeconds = max(0, rawSeconds.isFinite ? rawSeconds : 0)
        self.lastPlayedAt = try container.decodeIfPresent(Date.self, forKey: .lastPlayedAt)
        self.launchCount = max(0, try container.decodeIfPresent(Int.self, forKey: .launchCount) ?? 0)
    }

    /// Human-readable playtime summary (e.g., `"12h 40m"`, `"45m"`, `"<1m"`, `"Never played"`).
    public var formattedPlaytime: String {
        if totalPlaySeconds <= 0 && launchCount == 0 {
            return "Never played"
        }
        if totalPlaySeconds < 60 {
            return "<1m"
        }
        return Self.formatPlaytime(totalPlaySeconds)
    }

    /// Formats a raw duration in seconds into a compact display label.
    public static func formatPlaytime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else {
            return "Never played"
        }
        if seconds < 60 {
            return "<1m"
        }
        let totalMinutes = Int(seconds / 60)
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return "\(minutes)m"
    }
}

/// Ordering options for the Games Library.
public enum LibrarySortOrder: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case recent
    case alphabetical
    case mostPlayed
    case favoritesFirst

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .recent: return "Recent"
        case .alphabetical: return "A–Z"
        case .mostPlayed: return "Most Played"
        case .favoritesFirst: return "Favorites First"
        }
    }

    public var systemImage: String {
        switch self {
        case .recent: return "clock.arrow.circlepath"
        case .alphabetical: return "textformat.abc"
        case .mostPlayed: return "hourglass"
        case .favoritesFirst: return "star.fill"
        }
    }
}

/// Filter chips for narrowing the Games Library.
public enum LibraryFilter: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case all
    case favorites
    case installed
    case universalVM

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .all: return "All"
        case .favorites: return "Favorites"
        case .installed: return "Installed"
        case .universalVM: return "Zero-JIT VM"
        }
    }

    public var systemImage: String {
        switch self {
        case .all: return "square.grid.2x2.fill"
        case .favorites: return "star.fill"
        case .installed: return "checkmark.circle.fill"
        case .universalVM: return "cpu.fill"
        }
    }
}

/// Errors raised when saving or removing custom cover art.
public enum CustomCoverError: Error, Equatable, LocalizedError, Sendable {
    case emptyData
    case fileTooLarge(bytes: Int, maxBytes: Int)
    case unsupportedImageFormat
    case io(String)

    public var errorDescription: String? {
        switch self {
        case .emptyData:
            return "The selected image file is empty."
        case .fileTooLarge(let bytes, let maxBytes):
            let actual = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
            let limit = ByteCountFormatter.string(fromByteCount: Int64(maxBytes), countStyle: .file)
            return "Custom cover art is too large (\(actual); maximum is \(limit))."
        case .unsupportedImageFormat:
            return "Unsupported image format. Please choose a PNG or JPEG image."
        case .io(let message):
            return "Could not update custom cover art: \(message)"
        }
    }
}

/// Persists per-title favorites, playtime tracking, library sort/filter state, and custom cover art.
/// Mutate on the main thread when driving SwiftUI.
public final class LibraryMetadataStore: ObservableObject {
    public static let shared = LibraryMetadataStore()

    public static let defaultMetadataKey = "metal360.libraryMetadata.entries.v1"
    public static let defaultSortOrderKey = "metal360.libraryMetadata.sortOrder.v1"
    public static let defaultFilterKey = "metal360.libraryMetadata.filter.v1"
    public static let customCoversFolderName = "CustomCovers"
    public static let maxCoverSizeBytes = 16 * 1024 * 1024

    @Published public private(set) var entries: [String: GameUserMetadata]
    @Published public var sortOrder: LibrarySortOrder {
        didSet {
            guard sortOrder != oldValue else { return }
            userDefaults.set(sortOrder.rawValue, forKey: sortOrderKey)
        }
    }
    @Published public var filter: LibraryFilter {
        didSet {
            guard filter != oldValue else { return }
            userDefaults.set(filter.rawValue, forKey: filterKey)
        }
    }
    /// Monotonically incremented whenever a custom cover is saved or removed so SwiftUI previews refresh.
    @Published public private(set) var coverRevision: Int = 0

    public let customCoversDirectory: URL

    private let userDefaults: UserDefaults
    private let metadataKey: String
    private let sortOrderKey: String
    private let filterKey: String
    private let fileManager: FileManager
    private let now: () -> Date
    private var activeSessions: [String: Date] = [:]

    public init(
        userDefaults: UserDefaults = .standard,
        metadataKey: String = LibraryMetadataStore.defaultMetadataKey,
        sortOrderKey: String = LibraryMetadataStore.defaultSortOrderKey,
        filterKey: String = LibraryMetadataStore.defaultFilterKey,
        customCoversDirectory: URL? = nil,
        fileManager: FileManager = .default,
        now: @escaping () -> Date = Date.init
    ) {
        self.userDefaults = userDefaults
        self.metadataKey = metadataKey
        self.sortOrderKey = sortOrderKey
        self.filterKey = filterKey
        self.fileManager = fileManager
        self.now = now
        self.customCoversDirectory = customCoversDirectory ?? Self.defaultCustomCoversDirectory(fileManager: fileManager)

        if let data = userDefaults.data(forKey: metadataKey) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            self.entries = (try? decoder.decode([String: GameUserMetadata].self, from: data)) ?? [:]
        } else {
            self.entries = [:]
        }

        if let rawSort = userDefaults.string(forKey: sortOrderKey),
           let decodedSort = LibrarySortOrder(rawValue: rawSort) {
            self.sortOrder = decodedSort
        } else {
            self.sortOrder = .recent
        }

        if let rawFilter = userDefaults.string(forKey: filterKey),
           let decodedFilter = LibraryFilter(rawValue: rawFilter) {
            self.filter = decodedFilter
        } else {
            self.filter = .all
        }
    }

    public static func defaultCustomCoversDirectory(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(
                fileURLWithPath: (LauncherSettings.defaultApplicationSupportDirectoryPath() as NSString).expandingTildeInPath,
                isDirectory: true
            )
        return base
            .appendingPathComponent("Metal360", isDirectory: true)
            .appendingPathComponent(customCoversFolderName, isDirectory: true)
    }

    /// Canonical storage key for a title (uppercases valid 8-hex Xbox 360 title IDs).
    public static func normalizedKey(_ titleKey: String) -> String {
        let trimmed = titleKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = TitleID.parse(trimmed) {
            return parsed
        }
        return trimmed
    }

    // MARK: - Metadata & Favorites

    public func metadata(for titleKey: String) -> GameUserMetadata {
        entries[Self.normalizedKey(titleKey)] ?? GameUserMetadata()
    }

    public func isFavorite(titleKey: String) -> Bool {
        metadata(for: titleKey).isFavorite
    }

    @discardableResult
    public func toggleFavorite(titleKey: String) -> Bool {
        let key = Self.normalizedKey(titleKey)
        var current = entries[key] ?? GameUserMetadata()
        current.isFavorite.toggle()
        entries[key] = current
        persistEntries()
        return current.isFavorite
    }

    public func setFavorite(_ isFavorite: Bool, for titleKey: String) {
        let key = Self.normalizedKey(titleKey)
        var current = entries[key] ?? GameUserMetadata()
        guard current.isFavorite != isFavorite else { return }
        current.isFavorite = isFavorite
        entries[key] = current
        persistEntries()
    }

    public func formattedPlaytime(for titleKey: String) -> String {
        metadata(for: titleKey).formattedPlaytime
    }

    // MARK: - Playtime Sessions

    /// Marks the start of a play session for `titleKey`, incrementing launch count and updating recency.
    public func beginSession(titleKey: String, at date: Date? = nil) {
        let key = Self.normalizedKey(titleKey)
        let startDate = date ?? now()
        if activeSessions[key] != nil {
            _ = endSession(titleKey: key, at: startDate)
        }
        activeSessions[key] = startDate

        var current = entries[key] ?? GameUserMetadata()
        current.launchCount += 1
        if let existing = current.lastPlayedAt {
            current.lastPlayedAt = max(existing, startDate)
        } else {
            current.lastPlayedAt = startDate
        }
        entries[key] = current
        persistEntries()
    }

    /// Ends an active play session for `titleKey` and accumulates elapsed seconds.
    @discardableResult
    public func endSession(titleKey: String, at date: Date? = nil) -> TimeInterval {
        let key = Self.normalizedKey(titleKey)
        guard let startDate = activeSessions.removeValue(forKey: key) else {
            return 0
        }
        let endDate = date ?? now()
        let elapsed = max(0, endDate.timeIntervalSince(startDate))

        var current = entries[key] ?? GameUserMetadata()
        current.totalPlaySeconds += elapsed
        if let existing = current.lastPlayedAt {
            current.lastPlayedAt = max(existing, endDate)
        } else {
            current.lastPlayedAt = endDate
        }
        entries[key] = current
        persistEntries()
        return elapsed
    }

    /// Directly adds playtime seconds to `titleKey` (useful for imports or manual adjustments).
    public func addPlaytime(_ seconds: TimeInterval, for titleKey: String, playedAt: Date? = nil) {
        guard seconds.isFinite, seconds > 0 else { return }
        let key = Self.normalizedKey(titleKey)
        var current = entries[key] ?? GameUserMetadata()
        current.totalPlaySeconds += seconds
        if let playedAt {
            if let existing = current.lastPlayedAt {
                current.lastPlayedAt = max(existing, playedAt)
            } else {
                current.lastPlayedAt = playedAt
            }
        }
        entries[key] = current
        persistEntries()
    }

    public func isSessionActive(for titleKey: String) -> Bool {
        activeSessions[Self.normalizedKey(titleKey)] != nil
    }

    // MARK: - Sorting & Filtering

    /// Filters and sorts `games` using this store's current metadata (and optional filter/sort overrides).
    public func sortAndFilter(
        _ games: [GameEntry],
        filter: LibraryFilter? = nil,
        sortOrder: LibrarySortOrder? = nil
    ) -> [GameEntry] {
        Self.sortAndFilter(
            games,
            metadata: entries,
            filter: filter ?? self.filter,
            sortOrder: sortOrder ?? self.sortOrder
        )
    }

    /// Pure filtering and sorting helper over a list of `GameEntry` values.
    public static func sortAndFilter(
        _ games: [GameEntry],
        metadata: [String: GameUserMetadata],
        filter: LibraryFilter,
        sortOrder: LibrarySortOrder
    ) -> [GameEntry] {
        let lookup: (GameEntry) -> GameUserMetadata = { game in
            metadata[Self.normalizedKey(game.titleKey)] ?? metadata[game.titleKey] ?? GameUserMetadata()
        }

        let filtered: [GameEntry]
        switch filter {
        case .all:
            filtered = games
        case .favorites:
            filtered = games.filter { lookup($0).isFavorite }
        case .installed:
            filtered = games.filter { $0.source.isReadyToLaunch }
        case .universalVM:
            filtered = games.filter { $0.isUniversalVMOnly }
        }

        return filtered.sorted { lhs, rhs in
            let metaL = lookup(lhs)
            let metaR = lookup(rhs)
            switch sortOrder {
            case .recent:
                if let cmp = compareOptionalDatesDescending(metaL.lastPlayedAt, metaR.lastPlayedAt) {
                    return cmp
                }
                return compareNamesAscending(lhs, rhs)

            case .alphabetical:
                return compareNamesAscending(lhs, rhs)

            case .mostPlayed:
                if metaL.totalPlaySeconds != metaR.totalPlaySeconds {
                    return metaL.totalPlaySeconds > metaR.totalPlaySeconds
                }
                if let cmp = compareOptionalDatesDescending(metaL.lastPlayedAt, metaR.lastPlayedAt) {
                    return cmp
                }
                return compareNamesAscending(lhs, rhs)

            case .favoritesFirst:
                if metaL.isFavorite != metaR.isFavorite {
                    return metaL.isFavorite && !metaR.isFavorite
                }
                if let cmp = compareOptionalDatesDescending(metaL.lastPlayedAt, metaR.lastPlayedAt) {
                    return cmp
                }
                return compareNamesAscending(lhs, rhs)
            }
        }
    }

    // MARK: - Custom Cover Art

    /// Destination URL for a title's custom cover: `<Support>/CustomCovers/<TITLE_ID>.png`.
    public func customCoverURL(for titleKey: String) -> URL {
        let safeName = Self.safeCoverFilename(for: titleKey)
        return customCoversDirectory.appendingPathComponent("\(safeName).png", isDirectory: false)
    }

    public func hasCustomCover(for titleKey: String) -> Bool {
        fileManager.fileExists(atPath: customCoverURL(for: titleKey).path)
    }

    /// Returns the custom cover URL only when a custom cover file exists on disk.
    public func existingCustomCoverURL(for titleKey: String) -> URL? {
        let url = customCoverURL(for: titleKey)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    public func loadCustomCoverData(for titleKey: String) -> Data? {
        let url = customCoverURL(for: titleKey)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        return try? Data(contentsOf: url)
    }

    /// Validates PNG/JPEG data and byte size, then writes atomically to `<Support>/CustomCovers/<TITLE_ID>.png`.
    @discardableResult
    public func saveCustomCover(_ data: Data, for titleKey: String) throws -> URL {
        guard !data.isEmpty else {
            throw CustomCoverError.emptyData
        }
        guard data.count <= Self.maxCoverSizeBytes else {
            throw CustomCoverError.fileTooLarge(bytes: data.count, maxBytes: Self.maxCoverSizeBytes)
        }
        guard Self.isSupportedImageData(data) else {
            throw CustomCoverError.unsupportedImageFormat
        }

        let destination = customCoverURL(for: titleKey)
        do {
            try fileManager.createDirectory(at: customCoversDirectory, withIntermediateDirectories: true)
            try data.write(to: destination, options: .atomic)
        } catch {
            throw CustomCoverError.io(error.localizedDescription)
        }
        coverRevision &+= 1
        return destination
    }

    /// Removes the custom cover file for `titleKey` (falling back to the `.m360` embedded cover).
    /// Succeeds silently if no custom cover exists.
    public func removeCustomCover(for titleKey: String) throws {
        let destination = customCoverURL(for: titleKey)
        guard fileManager.fileExists(atPath: destination.path) else { return }
        do {
            try fileManager.removeItem(at: destination)
        } catch {
            throw CustomCoverError.io(error.localizedDescription)
        }
        coverRevision &+= 1
    }

    /// Checks for PNG (`89 50 4E 47 0D 0A 1A 0A`) or JPEG (`FF D8 FF`) magic bytes.
    public static func isSupportedImageData(_ data: Data) -> Bool {
        let bytes = [UInt8](data.prefix(8))
        let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        if bytes.count >= 8 && Array(bytes[0..<8]) == pngSignature {
            return true
        }
        if bytes.count >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
            return true
        }
        return false
    }

    // MARK: - Private Helpers

    private func persistEntries() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(entries) else { return }
        userDefaults.set(data, forKey: metadataKey)
    }

    private static func safeCoverFilename(for titleKey: String) -> String {
        let key = normalizedKey(titleKey)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let sanitized = String(key.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        return sanitized.isEmpty ? "UNKNOWN" : sanitized
    }

    private static func compareOptionalDatesDescending(_ lhs: Date?, _ rhs: Date?) -> Bool? {
        switch (lhs, rhs) {
        case (let l?, let r?):
            if l != r { return l > r }
            return nil
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        case (nil, nil):
            return nil
        }
    }

    private static func compareNamesAscending(_ lhs: GameEntry, _ rhs: GameEntry) -> Bool {
        let order = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
        if order != .orderedSame {
            return order == .orderedAscending
        }
        return lhs.titleKey.localizedCaseInsensitiveCompare(rhs.titleKey) == .orderedAscending
    }
}
