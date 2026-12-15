// SPDX-License-Identifier: 0BSD

import Foundation

/// On-device locations used by the iOS host (`.app` bundle + sandbox `Documents/`).
///
/// ```
/// Metal360Launcher.app/
///   Frameworks/lib*.dylib, libgame_<id>.dylib   (engine + signed game modules)
///   GameModules/<id>/GameModule.json
///   Data/<id>/                                  (optional read-only pre-packed assets)
///   GameData/<TITLE_ID>.m360                    (standalone apps: the embedded, read-only game archive)
///   SeedSupport/<support_name>/                 (optional first-launch support/save seed)
///   ShaderPrebuild/<id>/                        (optional prebuilt shader cache)
/// Documents/Metal360/
///   Assets/<id>/  Support/<support_name>/  Savepoints/<id>/
/// ```
public struct Metal360IOSLayout: Equatable, Sendable {
    public let appBundleURL: URL
    public let documentsURL: URL

    public init(appBundleURL: URL, documentsURL: URL) {
        self.appBundleURL = appBundleURL
        self.documentsURL = documentsURL
    }

    /// Layout for the running app (`Bundle.main` + user Documents), if available.
    public static func current(bundle: Bundle = .main, fileManager: FileManager = .default) -> Metal360IOSLayout? {
        guard let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        return Metal360IOSLayout(appBundleURL: bundle.bundleURL, documentsURL: docs)
    }

    public var frameworksURL: URL { appBundleURL.appendingPathComponent("Frameworks", isDirectory: true) }
    public var gameModulesURL: URL { appBundleURL.appendingPathComponent("GameModules", isDirectory: true) }
    public var bundledDataRootURL: URL { appBundleURL.appendingPathComponent("Data", isDirectory: true) }
    /// `GameData/`: the `.m360` embedded by `pack_ios_game_ipa.py --standalone --embed-m360`.
    public var gameDataURL: URL { appBundleURL.appendingPathComponent("GameData", isDirectory: true) }
    public var seedSupportRootURL: URL { appBundleURL.appendingPathComponent("SeedSupport", isDirectory: true) }
    public var shaderPrebuildRootURL: URL { appBundleURL.appendingPathComponent("ShaderPrebuild", isDirectory: true) }
    /// Bundled shader seeds (`<TID>.xsh` + `<TID>.metal.xpso`) packed by `pack_ios_game_ipa.py --shader-seed-dir`.
    public var bundledShaderSeedURL: URL { appBundleURL.appendingPathComponent("shader_seed", isDirectory: true) }

    public var metal360RootURL: URL { documentsURL.appendingPathComponent("Metal360", isDirectory: true) }
    public var assetsRootURL: URL { metal360RootURL.appendingPathComponent("Assets", isDirectory: true) }
    public var supportRootURL: URL { metal360RootURL.appendingPathComponent("Support", isDirectory: true) }
    public var savepointsRootURL: URL { metal360RootURL.appendingPathComponent("Savepoints", isDirectory: true) }
    public var bookmarksRootURL: URL { metal360RootURL.appendingPathComponent("Bookmarks", isDirectory: true) }
    public var logsRootURL: URL { metal360RootURL.appendingPathComponent("Logs", isDirectory: true) }

    /// `Assets/<title_id>/` (a folder import); an archive sits beside it as `Assets/<title_id>.m360`.
    public func assetsURL(for titleID: String) -> URL { assetsRootURL.appendingPathComponent(titleID, isDirectory: true) }
    /// `Support/<title_id>/`: saves, settings and caches for one title.
    public func supportURL(for titleID: String) -> URL { supportRootURL.appendingPathComponent(titleID, isDirectory: true) }
    public func savepointsURL(for gameID: String) -> URL { savepointsRootURL.appendingPathComponent(gameID, isDirectory: true) }
    public func bookmarkURL(for gameID: String) -> URL { bookmarksRootURL.appendingPathComponent("\(gameID).bookmark", isDirectory: false) }
    public func bundledDataURL(for gameID: String) -> URL { bundledDataRootURL.appendingPathComponent(gameID, isDirectory: true) }
    public func shaderPrebuildURL(for gameID: String) -> URL { shaderPrebuildRootURL.appendingPathComponent(gameID, isDirectory: true) }

    /// Creates `Documents/Metal360/{Assets,Support,Savepoints,Bookmarks}` so they show up in Files.
    public func ensureDocumentDirectories(fileManager fm: FileManager = .default) throws {
        for dir in [assetsRootURL, supportRootURL, savepointsRootURL, bookmarksRootURL] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}

/// Where a title's retail assets were found.
public enum IOSAssetSource: String, Equatable, Codable, Sendable {
    /// User-imported `Documents/Metal360/Assets/<id>/` (writable, preferred).
    case documents
    /// Linked in-place via a persistent iOS Security-Scoped Bookmark (e.g. iCloud Drive).
    case bookmarked
    /// Read-only pre-packed `<App>.app/Data/<id>/` (personal sideload builds).
    case bundled
    /// No usable assets yet.
    case missing
}

/// Outcome of smartly locating a game's data root inside a user-selected folder.
public struct IOSResolvedGameFolder: Equatable, Sendable {
    public let dataRootURL: URL
    /// Relative subpath from the picked folder to `dataRootURL` (`""` when directly at root).
    public let relativeSubpath: String
    /// Whether the required marker (e.g. `default.xex`) is already present on disk.
    public let markerFound: Bool
    /// Non-nil when an iCloud `.icloud` placeholder (e.g. `.default.xex.icloud`) was detected.
    public let iCloudPlaceholderURL: URL?

    public init(
        dataRootURL: URL,
        relativeSubpath: String,
        markerFound: Bool,
        iCloudPlaceholderURL: URL? = nil
    ) {
        self.dataRootURL = dataRootURL
        self.relativeSubpath = relativeSubpath
        self.markerFound = markerFound
        self.iCloudPlaceholderURL = iCloudPlaceholderURL
    }
}

/// Persistent storage for iOS Security-Scoped Bookmarks (`Documents/Metal360/Bookmarks/<gameID>.bookmark`).
public struct IOSAssetBookmarkStore: Sendable {
    private struct Metadata: Codable {
        let relativeSubpath: String
        let lastKnownPath: String
    }

    public struct ResolvedBookmark: Equatable, Sendable {
        /// The bookmarked security-scoped URL (call `startAccessingSecurityScopedResource()` on this URL).
        public let securityScopedRootURL: URL
        /// The resolved game data root (either `securityScopedRootURL` or a subdirectory like `game/` or `<gameID>/`).
        public let dataRootURL: URL
        public let relativeSubpath: String
        public let wasStale: Bool
    }

    public let bookmarksDirectory: URL
    private let userDefaultsSuiteName: String?

    public init(bookmarksDirectory: URL, useUserDefaultsFallback: Bool = false) {
        self.bookmarksDirectory = bookmarksDirectory
        self.userDefaultsSuiteName = useUserDefaultsFallback ? "" : nil
    }

    private func defaultsKey(for gameID: String) -> String {
        "io.metal360.ios.assetBookmark.v1.\(gameID)"
    }

    private func metaKey(for gameID: String) -> String {
        "io.metal360.ios.assetBookmarkMeta.v1.\(gameID)"
    }

    public func bookmarkFileURL(for gameID: String) -> URL {
        bookmarksDirectory.appendingPathComponent("\(gameID).bookmark", isDirectory: false)
    }

    public func metadataFileURL(for gameID: String) -> URL {
        bookmarksDirectory.appendingPathComponent("\(gameID).bookmark.json", isDirectory: false)
    }

    /// Saves a persistent minimal security-scoped bookmark for `pickedRootURL` along with the resolved subpath.
    public func saveBookmark(
        for pickedRootURL: URL,
        gameID: String,
        relativeSubpath: String = "",
        fileManager fm: FileManager = .default
    ) throws {
        let data = try pickedRootURL.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        try fm.createDirectory(at: bookmarksDirectory, withIntermediateDirectories: true)
        try data.write(to: bookmarkFileURL(for: gameID), options: .atomic)
        let meta = Metadata(relativeSubpath: relativeSubpath, lastKnownPath: pickedRootURL.path)
        if let metaData = try? JSONEncoder().encode(meta) {
            try? metaData.write(to: metadataFileURL(for: gameID), options: .atomic)
            if userDefaultsSuiteName != nil {
                UserDefaults.standard.set(metaData, forKey: metaKey(for: gameID))
            }
        }
        if userDefaultsSuiteName != nil {
            UserDefaults.standard.set(data, forKey: defaultsKey(for: gameID))
        }
    }

    /// Resolves a previously saved bookmark for `gameID`.
    /// Note: The caller is responsible for calling `startAccessingSecurityScopedResource()` on `securityScopedRootURL`.
    public func resolveBookmark(
        for gameID: String,
        requiredMarker: String? = "default.xex",
        fileManager fm: FileManager = .default
    ) -> ResolvedBookmark? {
        let data: Data
        if let fileData = try? Data(contentsOf: bookmarkFileURL(for: gameID)) {
            data = fileData
        } else if userDefaultsSuiteName != nil, let udData = UserDefaults.standard.data(forKey: defaultsKey(for: gameID)) {
            data = udData
        } else {
            return nil
        }

        var isStale = false
        guard let rootURL = try? URL(
            resolvingBookmarkData: data,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return nil
        }

        var savedSubpath = ""
        if let metaData = try? Data(contentsOf: metadataFileURL(for: gameID)),
           let meta = try? JSONDecoder().decode(Metadata.self, from: metaData) {
            savedSubpath = meta.relativeSubpath
        } else if userDefaultsSuiteName != nil,
                  let metaData = UserDefaults.standard.data(forKey: metaKey(for: gameID)),
                  let meta = try? JSONDecoder().decode(Metadata.self, from: metaData) {
            savedSubpath = meta.relativeSubpath
        }

        let scoped = rootURL.startAccessingSecurityScopedResource()
        defer { if scoped { rootURL.stopAccessingSecurityScopedResource() } }

        let dataRoot = savedSubpath.isEmpty
            ? rootURL
            : rootURL.appendingPathComponent(savedSubpath, isDirectory: false)

        if isStale {
            try? saveBookmark(for: rootURL, gameID: gameID, relativeSubpath: savedSubpath, fileManager: fm)
        }

        return ResolvedBookmark(
            securityScopedRootURL: rootURL,
            dataRootURL: dataRoot,
            relativeSubpath: savedSubpath,
            wasStale: isStale
        )
    }

    public func hasBookmark(for gameID: String, fileManager fm: FileManager = .default) -> Bool {
        if fm.fileExists(atPath: bookmarkFileURL(for: gameID).path) {
            return true
        }
        if userDefaultsSuiteName != nil, UserDefaults.standard.data(forKey: defaultsKey(for: gameID)) != nil {
            return true
        }
        return false
    }

    public func removeBookmark(for gameID: String, fileManager fm: FileManager = .default) {
        try? fm.removeItem(at: bookmarkFileURL(for: gameID))
        try? fm.removeItem(at: metadataFileURL(for: gameID))
        if userDefaultsSuiteName != nil {
            UserDefaults.standard.removeObject(forKey: defaultsKey(for: gameID))
            UserDefaults.standard.removeObject(forKey: metaKey(for: gameID))
        }
    }
}

/// Resolves a title's `.m360` single-file game container on iOS:
/// saved Security-Scoped Bookmark first, then local Documents `.m360` files (matching `title_id` or `game_id`),
/// then read-only bundled `<App>.app/Data/<stem>.m360` (or pre-packed read-only `Data/<id>/`).
public enum IOSAssetResolver {
    /// Returns `true` when `url` has an `.m360` extension (case-insensitive).
    public static func isM360File(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "m360"
    }

    /// Returns `true` when `url` is an iCloud placeholder for an `.m360` file (e.g. `.bo2.m360.icloud`).
    public static func isICloudM360Placeholder(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return name.hasPrefix(".") && name.hasSuffix(".m360.icloud")
    }

    /// Loads all installed embedded `GameModule.json` manifests from `modulesDirectory`.
    public static func loadInstalledManifests(
        in modulesDirectory: URL,
        fileManager fm: FileManager = .default
    ) -> [IOSGameModuleManifest] {
        guard let folders = try? fm.contentsOfDirectory(
            at: modulesDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        let decoder = JSONDecoder()
        var manifests: [IOSGameModuleManifest] = []
        for folder in folders.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let manifestURL = folder.appendingPathComponent("GameModule.json", isDirectory: false)
            guard let data = try? Data(contentsOf: manifestURL),
                  let manifest = try? decoder.decode(IOSGameModuleManifest.self, from: data)
            else {
                continue
            }
            manifests.append(manifest)
        }
        return manifests
    }

    /// Resolves ALL installed game modules that match `metadata`:
    /// 1. Case-insensitive hex `title_id` match (e.g. `415608C3` matches BOTH `bo2mp` and `bo2`; `454107D9` matches `nfsmw`),
    /// 2. Fallback `game_id` match when `titleId` is absent on either side.
    ///
    /// Never falls back to an unrelated selected module.
    public static func matchingModules(
        for metadata: M360ArchiveMetadata,
        in manifests: [IOSGameModuleManifest]
    ) -> [IOSGameModuleManifest] {
        let archiveTitleID = metadata.titleID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let archiveGameID = metadata.gameID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // 1. Primary: exact case-insensitive Title ID routing across all installed modules.
        if !archiveTitleID.isEmpty {
            let byTitleID = manifests.filter { manifest in
                manifest.titleId == archiveTitleID
            }
            if !byTitleID.isEmpty {
                return byTitleID
            }
        }

        // 2. Fallback: game_id match (only for manifests without a conflicting titleId).
        var matched: [IOSGameModuleManifest] = []
        for manifest in manifests {
            if !archiveTitleID.isEmpty, manifest.titleId != archiveTitleID {
                continue
            }
            let modID = manifest.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !archiveGameID.isEmpty && modID == archiveGameID {
                matched.append(manifest)
            } else if metadata.matches(gameID: manifest.id, titleID: manifest.titleId) {
                matched.append(manifest)
            }
        }
        return matched
    }

    /// Preferred `.m360` filename stems for a given `gameID` (prioritizing `bo2.m360` for Black Ops II).
    public static func preferredM360Stems(for gameID: String, titleID: String? = nil) -> [String] {
        let lower = gameID.lowercased()
        var stems = titleID.map { [$0] } ?? []   // `<title_id>.m360` first; any `<title_id> [name].m360` is found by header
        if lower == "bo2" || lower == "bo2-sp" || lower == "bo2-zombies" || lower == "bo2mp" || lower == "bo2-plain" {
            stems += ["bo2", gameID, "bo2-zombies"]
        } else {
            stems.append(gameID)
        }
        var seen = Set<String>()
        return stems.filter { seen.insert($0.lowercased()).inserted }
    }

    /// Candidate directories searched for local `.m360` archives under Documents:
    /// `Documents/Metal360/Assets/`, `Documents/Metal360/`, `Documents/Assets/`, `Documents/`, `Documents/Inbox/`
    /// (where iOS drops "Open in Metal360" copies).
    public static func candidateDocumentArchiveDirectories(
        documentsDirectory: URL?,
        documentsAssetsURL: URL
    ) -> [URL] {
        var dirs: [URL] = [documentsAssetsURL.deletingLastPathComponent()]
        if let documentsDirectory {
            dirs.append(documentsDirectory.appendingPathComponent("Metal360", isDirectory: true))
            dirs.append(documentsDirectory.appendingPathComponent("Assets", isDirectory: true))
            dirs.append(documentsDirectory)
            dirs.append(documentsDirectory.appendingPathComponent("Inbox", isDirectory: true))
        }
        var seen = Set<String>()
        return dirs.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    /// Candidate local `.m360` file paths auto-discovered under Documents (ordered by priority).
    public static func candidateDocumentM360Files(
        documentsDirectory: URL?,
        documentsAssetsURL: URL,
        gameID: String,
        titleID: String? = nil
    ) -> [URL] {
        let stems = preferredM360Stems(for: gameID, titleID: titleID)
        let dirs = candidateDocumentArchiveDirectories(
            documentsDirectory: documentsDirectory,
            documentsAssetsURL: documentsAssetsURL
        )
        var candidates: [URL] = []
        for dir in dirs {
            for stem in stems {
                candidates.append(dir.appendingPathComponent("\(stem).m360", isDirectory: false))
            }
        }
        var seen = Set<String>()
        return candidates.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    /// Scans `dir` for any valid, non-truncated `.m360` file whose TOC matches `titleID` or `gameID`.
    private static func findMatchingM360File(
        in dir: URL,
        gameID: String,
        titleID: String?,
        fileManager fm: FileManager
    ) -> URL? {
        guard let items = try? fm.contentsOfDirectory(atPath: dir.path) else { return nil }
        for item in items.sorted() {
            guard item.lowercased().hasSuffix(".m360"), !item.hasPrefix(".") else { continue }
            let url = dir.appendingPathComponent(item, isDirectory: false)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            guard !isUbiquitousItemNotDownloaded(url) else { continue }
            if let meta = try? M360HeaderReader.readMetadata(at: url),
               meta.matches(gameID: gameID, titleID: titleID) {
                return url
            }
        }
        return nil
    }

    /// Returns whether `url` is an iCloud ubiquitous item whose local copy is not yet downloaded.
    public static func isUbiquitousItemNotDownloaded(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
              values.isUbiquitousItem == true,
              let status = values.ubiquitousItemDownloadingStatus
        else {
            return false
        }
        return status == .notDownloaded
    }

    /// Finds a sibling `.name.icloud` placeholder for a file URL (e.g. `.bo2.m360.icloud`).
    public static func siblingICloudPlaceholder(for fileURL: URL, fileManager fm: FileManager = .default) -> URL? {
        let dir = fileURL.deletingLastPathComponent()
        let exactName = ".\(fileURL.lastPathComponent).icloud"
        let exactURL = dir.appendingPathComponent(exactName, isDirectory: false)
        if fm.fileExists(atPath: exactURL.path) {
            return exactURL
        }
        guard let items = try? fm.contentsOfDirectory(atPath: dir.path) else { return nil }
        let lowered = exactName.lowercased()
        if let match = items.first(where: { $0.lowercased() == lowered }) {
            return dir.appendingPathComponent(match, isDirectory: false)
        }
        return nil
    }

    /// Canonical family key for comparing whether two game IDs refer to the same retail title.
    public static func gameFamily(for gameID: String) -> String {
        let lower = gameID.lowercased()
        switch lower {
        case "bo2", "bo2mp", "bo2-sp", "bo2-zombies", "bo2-plain":
            return "bo2"
        default:
            return lower
        }
    }

    /// Friendly short display name for known game IDs.
    public static func displayNameForKnownGame(_ gameID: String) -> String {
        switch gameFamily(for: gameID) {
        case "nfsmw":
            return "Need for Speed: Most Wanted"
        case "bo2":
            return "Call of Duty: Black Ops II"
        default:
            return gameID
        }
    }

    /// Produces a compact 1-line summary of files/folders inside `documentsDirectory` (up to `maxDepth`, `maxItems`)
    /// with human-readable file sizes (KB/MB/GB) for diagnostic `[docs]` logging.
    public static func summarizeDocumentsDirectory(
        _ documentsDirectory: URL,
        maxDepth: Int = 3,
        maxItems: Int = 50,
        fileManager fm: FileManager = .default
    ) -> String {
        var entries: [String] = []
        var totalSeen = 0

        func walk(_ dir: URL, relPrefix: String, depth: Int) {
            guard depth <= maxDepth else { return }
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
            for name in names.sorted() {
                if name == ".DS_Store" { continue }
                let child = dir.appendingPathComponent(name)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: child.path, isDirectory: &isDir) else { continue }
                let relPath = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"
                totalSeen += 1
                if entries.count < maxItems {
                    if isDir.boolValue {
                        entries.append("\(relPath)/")
                    } else {
                        let attrs = try? fm.attributesOfItem(atPath: child.path)
                        let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
                        entries.append("\(relPath) (\(M360ArchiveMetadata.formatByteCount(size)))")
                    }
                }
                if isDir.boolValue && depth < maxDepth {
                    walk(child, relPrefix: relPath, depth: depth + 1)
                }
            }
        }

        walk(documentsDirectory, relPrefix: "", depth: 1)
        if entries.isEmpty {
            return "root=\(documentsDirectory.path) items=0 []"
        }
        let overflow = totalSeen > entries.count ? " ... (+\(totalSeen - entries.count) more)" : ""
        return "root=\(documentsDirectory.path) items=\(totalSeen) [\(entries.joined(separator: ", "))\(overflow)]"
    }

    /// Resolves a regular file at `candidate` case-insensitively inside its parent directory, preserving actual on-disk casing.
    private static func existingRegularFile(at candidate: URL, fileManager fm: FileManager) -> URL? {
        let dir = candidate.deletingLastPathComponent()
        let targetName = candidate.lastPathComponent.lowercased()
        if let items = try? fm.contentsOfDirectory(atPath: dir.path) {
            for item in items where item.lowercased() == targetName {
                let url = dir.appendingPathComponent(item, isDirectory: false)
                var itemIsDir: ObjCBool = false
                if fm.fileExists(atPath: url.path, isDirectory: &itemIsDir), !itemIsDir.boolValue {
                    return url
                }
            }
        }
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue {
            return candidate
        }
        return nil
    }

    public static func resolve(
        gameID: String,
        titleID: String? = nil,
        requiredMarker: String?,
        documentsAssetsURL: URL,
        documentsDirectory: URL? = nil,
        bundledAssetsURL: URL?,
        gameDataDirectory: URL? = nil,
        bookmarksDirectory: URL? = nil,
        useUserDefaultsBookmarkFallback: Bool = false,
        diagnostics: DiagnosticLogStore? = DiagnosticLogStore.shared,
        fileManager fm: FileManager = .default
    ) -> (url: URL?, source: IOSAssetSource) {
        let detailed = resolveDetailed(
            gameID: gameID,
            titleID: titleID,
            requiredMarker: requiredMarker,
            documentsAssetsURL: documentsAssetsURL,
            documentsDirectory: documentsDirectory,
            bundledAssetsURL: bundledAssetsURL,
            gameDataDirectory: gameDataDirectory,
            bookmarksDirectory: bookmarksDirectory,
            useUserDefaultsBookmarkFallback: useUserDefaultsBookmarkFallback,
            diagnostics: diagnostics,
            fileManager: fm
        )
        return (detailed.url, detailed.source)
    }

    public static func resolveDetailed(
        gameID: String,
        titleID: String? = nil,
        requiredMarker: String?,
        documentsAssetsURL: URL,
        documentsDirectory: URL? = nil,
        bundledAssetsURL: URL?,
        gameDataDirectory: URL? = nil,
        bookmarksDirectory: URL? = nil,
        useUserDefaultsBookmarkFallback: Bool = false,
        diagnostics: DiagnosticLogStore? = DiagnosticLogStore.shared,
        fileManager fm: FileManager = .default
    ) -> (url: URL?, source: IOSAssetSource, securityScopedRootURL: URL?) {
        var checkedCandidates: [String] = []

        // 1. Persistent Security-Scoped Bookmark pointing to a valid `.m360` archive.
        if let bookmarksDirectory {
            let store = IOSAssetBookmarkStore(
                bookmarksDirectory: bookmarksDirectory,
                useUserDefaultsFallback: useUserDefaultsBookmarkFallback
            )
            let bookmarkFile = store.bookmarkFileURL(for: gameID)
            if let bookmark = store.resolveBookmark(for: gameID, requiredMarker: requiredMarker, fileManager: fm) {
                let scoped = bookmark.securityScopedRootURL.startAccessingSecurityScopedResource()
                defer { if scoped { bookmark.securityScopedRootURL.stopAccessingSecurityScopedResource() } }
                if isUsableM360(bookmark.dataRootURL, gameID: gameID, titleID: titleID, fileManager: fm) {
                    return (bookmark.dataRootURL, .bookmarked, bookmark.securityScopedRootURL)
                }
                checkedCandidates.append("bookmark:\(bookmark.dataRootURL.path) (unusable)")
            } else {
                checkedCandidates.append("bookmark:\(bookmarkFile.path) (none)")
            }
        }

        // 2. Local Documents candidate `.m360` archives (preferred stem names first, then TOC scan by title_id/game_id).
        let localM360s = candidateDocumentM360Files(
            documentsDirectory: documentsDirectory,
            documentsAssetsURL: documentsAssetsURL,
            gameID: gameID,
            titleID: titleID
        )
        for m360Candidate in localM360s {
            checkedCandidates.append(m360Candidate.path)
            if let existing = existingRegularFile(at: m360Candidate, fileManager: fm),
               isUsableM360(existing, gameID: gameID, titleID: titleID, fileManager: fm) {
                return (existing, .documents, nil)
            }
        }
        for dir in candidateDocumentArchiveDirectories(
            documentsDirectory: documentsDirectory,
            documentsAssetsURL: documentsAssetsURL
        ) {
            if let matched = findMatchingM360File(in: dir, gameID: gameID, titleID: titleID, fileManager: fm) {
                return (matched, .documents, nil)
            }
        }

        // 2b. Standalone apps: the read-only `.m360` embedded as `<App>.app/GameData/<TITLE_ID>.m360`
        //     (an import into Documents above wins, so the player can swap in a newer archive).
        if let gameDataDirectory {
            for stem in preferredM360Stems(for: gameID, titleID: titleID) {
                let embedded = gameDataDirectory.appendingPathComponent("\(stem).m360", isDirectory: false)
                checkedCandidates.append("gamedata:\(embedded.path)")
                if let existing = existingRegularFile(at: embedded, fileManager: fm),
                   isUsableM360(existing, gameID: gameID, titleID: titleID, fileManager: fm) {
                    return (existing, .bundled, nil)
                }
            }
            if let matched = findMatchingM360File(in: gameDataDirectory, gameID: gameID, titleID: titleID, fileManager: fm) {
                return (matched, .bundled, nil)
            }
        }

        // 3. Read-only bundled `<App>.app/Data/<stem>.m360` (or pre-packed personal sideload `Data/<id>/`).
        if let bundledAssetsURL {
            let bundledRoot = bundledAssetsURL.deletingLastPathComponent()
            for stem in preferredM360Stems(for: gameID, titleID: titleID) {
                let bundledM360 = bundledRoot.appendingPathComponent("\(stem).m360", isDirectory: false)
                checkedCandidates.append("bundled:\(bundledM360.path)")
                if let existing = existingRegularFile(at: bundledM360, fileManager: fm),
                   isUsableM360(existing, gameID: gameID, titleID: titleID, fileManager: fm) {
                    return (existing, .bundled, nil)
                }
            }
            if let matchedBundled = findMatchingM360File(in: bundledRoot, gameID: gameID, titleID: titleID, fileManager: fm) {
                return (matchedBundled, .bundled, nil)
            }
            checkedCandidates.append("bundled:\(bundledAssetsURL.path)")
            if isUsableBundledDirectory(bundledAssetsURL, marker: requiredMarker, fileManager: fm) {
                return (bundledAssetsURL, .bundled, nil)
            }
        }

        diagnostics?.log(
            "resolve \(gameID) (titleId=\(titleID ?? "none")): source=missing checked=[\(checkedCandidates.joined(separator: ", "))]",
            category: "assets"
        )
        return (nil, .missing, nil)
    }

    /// Returns `true` when `url` is a downloaded, valid `.m360` archive matching `(gameID, titleID)`.
    public static func isUsableM360(
        _ url: URL,
        gameID: String,
        titleID: String? = nil,
        fileManager fm: FileManager = .default
    ) -> Bool {
        var isDir: ObjCBool = false
        guard isM360File(url),
              fm.fileExists(atPath: url.path, isDirectory: &isDir),
              !isDir.boolValue,
              !isUbiquitousItemNotDownloaded(url),
              let meta = try? M360HeaderReader.readMetadata(at: url)
        else {
            return false
        }
        return meta.matches(gameID: gameID, titleID: titleID)
    }

    /// Checks for `marker` directly or via case-insensitive directory scan (handles APFS case sensitivity).
    private static func containsMarker(_ marker: String, in dir: URL, fileManager fm: FileManager) -> Bool {
        if fm.fileExists(atPath: dir.appendingPathComponent(marker).path) {
            return true
        }
        guard !marker.contains("/"),
              let items = try? fm.contentsOfDirectory(atPath: dir.path)
        else { return false }
        let lowered = marker.lowercased()
        return items.contains { $0.lowercased() == lowered }
    }

    private static func isUsableBundledDirectory(_ url: URL, marker: String?, fileManager fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        if let marker, !marker.isEmpty {
            return containsMarker(marker, in: url, fileManager: fm)
        }
        return directoryHasVisibleContent(url, fileManager: fm)
    }

    public static func directoryHasVisibleContent(_ dir: URL, fileManager fm: FileManager = .default) -> Bool {
        guard let items = try? fm.contentsOfDirectory(atPath: dir.path) else { return false }
        return items.contains { !$0.hasPrefix(".") }
    }
}

/// The engine path a launch plan runs on.
public enum IOSExecutionKind: String, Equatable, Codable, Sendable {
    case nativeAOT
    case universalVM
}

/// Everything needed to start an embedded title inside the iOS host.
public struct IOSGameLaunchPlan: Equatable, Sendable {
    public let gameID: String
    public let displayName: String
    public let titleKey: String
    public let dylibURL: URL
    public let entrySymbol: String
    public let assetsURL: URL?
    public let assetSource: IOSAssetSource
    /// Security-scoped root URL resolved from a bookmark; `IOSGameSessionController` holds access for the title's lifetime.
    public let securityScopedRootURL: URL?
    public let supportURL: URL
    public let savepointsURL: URL
    public let shaderPrebuildURL: URL?
    public let saveState: SaveStateEntry?
    public let runOnMainThread: Bool
    /// `argv` for `rex_ios_run_title` (argv[0] is the module name).
    public let arguments: [String]
    public let environment: [String: String]
    /// Lowercased XEX basename (e.g. `"default_mp.xex"`) -> companion dylib URL in `Frameworks/`.
    public let launchModules: [String: URL]
    /// Which engine path runs this plan: the per-game AOT dylib or the universal zero-JIT VM.
    public let executionKind: IOSExecutionKind
    /// Set when the global "Force Zero-JIT VM" choice could not be honored and the plan fell back to AOT.
    public let executionNote: String?

    public init(
        gameID: String,
        displayName: String,
        titleKey: String,
        dylibURL: URL,
        entrySymbol: String,
        assetsURL: URL?,
        assetSource: IOSAssetSource,
        securityScopedRootURL: URL?,
        supportURL: URL,
        savepointsURL: URL,
        shaderPrebuildURL: URL?,
        saveState: SaveStateEntry?,
        runOnMainThread: Bool,
        arguments: [String],
        environment: [String: String],
        launchModules: [String: URL] = [:],
        executionKind: IOSExecutionKind = .nativeAOT,
        executionNote: String? = nil
    ) {
        self.executionKind = executionKind
        self.executionNote = executionNote
        self.gameID = gameID
        self.displayName = displayName
        self.titleKey = titleKey
        self.dylibURL = dylibURL
        self.entrySymbol = entrySymbol
        self.assetsURL = assetsURL
        self.assetSource = assetSource
        self.securityScopedRootURL = securityScopedRootURL
        self.supportURL = supportURL
        self.savepointsURL = savepointsURL
        self.shaderPrebuildURL = shaderPrebuildURL
        self.saveState = saveState
        self.runOnMainThread = runOnMainThread
        self.arguments = arguments
        self.environment = environment
        self.launchModules = launchModules
    }

    /// Resolves a companion dylib URL for an `XamLoaderLaunchTitle` target path (e.g. `"game:\\default_mp.xex"` -> `libgame_bo2mp.dylib`).
    public func relaunchDylibURL(for requestedPath: String) -> URL? {
        let normalized = requestedPath
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .last
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } ?? ""
        guard !normalized.isEmpty else { return nil }
        return launchModules[normalized]
    }

    /// `true` when retail assets are available and the title can start.
    public var isReady: Bool { assetsURL != nil }

    /// Status banner text for the host when assets still need to be imported.
    public var missingAssetsMessage: String? {
        guard !isReady else { return nil }
        return "Import a \(displayName) .m360 archive (or place \(gameID).m360 in Files › On My iPhone › Metal360 › Assets)."
    }
}

/// Errors raised while planning or starting an embedded iOS title.
public enum IOSGameSessionError: Error, Equatable, LocalizedError, Sendable {
    case notAnIOSModule(gameID: String)
    case manifestUnreadable(URL)
    case missingDylib(URL)
    case missingAssets(gameID: String)
    case dylibLoadFailed(path: String, reason: String)
    case entrySymbolMissing(symbol: String, path: String)
    case sessionAlreadyActive
    case titleAlreadyRanThisProcess
    case universalVMUnavailable

    public var errorDescription: String? {
        switch self {
        case .notAnIOSModule(let id):
            return "'\(id)' is not an embedded iOS game module."
        case .manifestUnreadable(let url):
            return "GameModule.json is unreadable: \(url.lastPathComponent)"
        case .missingDylib(let url):
            return "Embedded game module is missing: Frameworks/\(url.lastPathComponent)"
        case .missingAssets(let id):
            return "Import a .m360 game archive for '\(id)' (or place \(id).m360 in Files › Metal360/Assets/) before playing."
        case .dylibLoadFailed(let path, let reason):
            return "Could not load \((path as NSString).lastPathComponent): \(reason)"
        case .entrySymbolMissing(let symbol, let path):
            return "\((path as NSString).lastPathComponent) does not export \(symbol)."
        case .sessionAlreadyActive:
            return "A game session is already running."
        case .titleAlreadyRanThisProcess:
            return "A title already ran in this session. Relaunch Metal360 to start another game."
        case .universalVMUnavailable:
            return "The Universal Zero-JIT VM engine (librexppc-vm) is not bundled in this build."
        }
    }
}

/// Builds `IOSGameLaunchPlan`s from scanned `GameEntry` values.
public struct IOSGameLaunchPlanner: Sendable {
    public let layout: Metal360IOSLayout
    private let specBuilder: LaunchSpecBuilder

    public init(layout: Metal360IOSLayout, specBuilder: LaunchSpecBuilder = LaunchSpecBuilder()) {
        self.layout = layout
        self.specBuilder = specBuilder
    }

    /// Picks the engine path. `.auto` prefers the bundled AOT dylib and falls back to the Universal VM;
    /// returns `nil` when the requested path is not available.
    public static func resolveExecution(
        mode: ExecutionMode, aotBundled: Bool, universalVMAvailable: Bool
    ) -> IOSExecutionKind? {
        switch mode {
        case .nativeAOT: return aotBundled ? .nativeAOT : nil
        case .universalVM: return universalVMAvailable ? .universalVM : nil
        case .auto:
            if aotBundled { return .nativeAOT }
            return universalVMAvailable ? .universalVM : nil
        }
    }

    public func plan(
        for game: GameEntry,
        saveState: SaveStateEntry? = nil,
        settings: LauncherSettings = LauncherSettings(),
        forcePrecompileShaders: Bool = false,
        universalVMAvailable: Bool = false,
        loadSavepointURL: URL? = nil,
        fileManager fm: FileManager = .default
    ) throws -> IOSGameLaunchPlan {
        guard case .iOSModule(let manifestURL, let aotDylibURL, let scannedAssetsURL, _) = game.source else {
            throw IOSGameSessionError.notAnIOSModule(gameID: game.gameID)
        }
        // A VM-only game has no GameModule.json or game dylib; synthesize the manifest from the archive's identity.
        let manifest: IOSGameModuleManifest
        let aotBundled: Bool
        if game.isUniversalVMOnly {
            manifest = IOSGameModuleManifest(
                id: game.gameID, titleId: game.titleKey, displayName: game.displayName,
                dylibName: Metal360RuntimeBridge.enginePpcVmLibraryName, version: game.version)
            aotBundled = false
        } else {
            guard let data = try? Data(contentsOf: manifestURL),
                  let decoded = try? JSONDecoder().decode(IOSGameModuleManifest.self, from: data)
            else {
                throw IOSGameSessionError.manifestUnreadable(manifestURL)
            }
            manifest = decoded
            aotBundled = fm.fileExists(atPath: aotDylibURL.path)
        }
        var executionNote: String?
        var requestedMode = settings.override(for: game).executionMode
        if !AppStoreCompliance.allowsExternalGameModules {
            // App Store build: never dlopen a game dylib; every title runs on the bundled Zero-JIT VM.
            requestedMode = .universalVM
        } else if requestedMode == nil, settings.executionEngine == .forceUniversalVM {
            if universalVMAvailable {
                requestedMode = .universalVM
            } else if !game.isUniversalVMOnly {
                executionNote = "Force Zero-JIT VM is on but librexppc-vm is not bundled; running the native AOT build instead."
            }
        }
        let mode = requestedMode ?? .auto
        guard let kind = Self.resolveExecution(mode: mode, aotBundled: aotBundled, universalVMAvailable: universalVMAvailable) else {
            let wantedAOT = mode == .nativeAOT || (mode == .auto && !game.isUniversalVMOnly)
            throw wantedAOT ? IOSGameSessionError.missingDylib(aotDylibURL) : .universalVMUnavailable
        }
        let dylibURL = kind == .universalVM
            ? Metal360RuntimeBridge.resolveLibrary(named: Metal360RuntimeBridge.enginePpcVmLibraryName, in: layout.frameworksURL, fileManager: fm)
            : aotDylibURL

        let resolved: (url: URL?, source: IOSAssetSource, securityScopedRootURL: URL?)
        let detailed = IOSAssetResolver.resolveDetailed(
            gameID: manifest.id,
            titleID: manifest.titleId,
            requiredMarker: manifest.requiredAssetMarker,
            documentsAssetsURL: layout.assetsURL(for: manifest.id),
            documentsDirectory: layout.documentsURL,
            bundledAssetsURL: layout.bundledDataURL(for: manifest.id),
            bookmarksDirectory: layout.bookmarksRootURL,
            useUserDefaultsBookmarkFallback: true,
            fileManager: fm
        )
        if detailed.url != nil {
            resolved = detailed
        } else if let scannedAssetsURL {
            let source: IOSAssetSource =
                scannedAssetsURL.standardizedFileURL.path.hasPrefix(layout.appBundleURL.standardizedFileURL.path)
                ? .bundled : .documents
            resolved = (scannedAssetsURL, source, nil)
        } else {
            resolved = (nil, .missing, nil)
        }

        let supportURL = layout.supportURL(for: manifest.titleId)
        let savepointsURL = layout.savepointsURL(for: manifest.id)
        let shaderURL = layout.shaderPrebuildURL(for: manifest.id)
        let shaderPrebuildURL = fm.fileExists(atPath: shaderURL.path) ? shaderURL : nil
        let effectiveVideo = settings.effectiveVideo(for: game, forcePrecompileShaders: forcePrecompileShaders)

        var env: [String: String]
        if resolved.url != nil {
            let readyGame = GameEntry(
                id: game.id,
                gameID: game.gameID,
                titleId: game.titleId ?? manifest.titleId,
                displayName: game.displayName,
                bundleIdentifier: game.bundleIdentifier,
                version: game.version,
                buildStamp: game.buildStamp,
                source: .iOSModule(manifestURL: manifestURL, dylibURL: dylibURL, assetsURL: resolved.url, assetsImported: true),
                saveStates: game.saveStates,
                m360Metadata: game.m360Metadata,
                artworkURL: game.artworkURL
            )
            env = try specBuilder.build(
                game: readyGame,
                mode: .solo(saveState: saveState),
                settings: settings,
                forcePrecompileShaders: forcePrecompileShaders
            ).environment
        } else {
            env = ["METAL360_NO_DIALOG": "1", "METAL360_IOS_MODULE_DYLIB": dylibURL.path]
            if AppStoreCompliance.isAppStoreBuild {
                env.merge(AppStoreCompliance.engineEnvironment) { _, new in new }
            }
        }
        // Always set so switching games with different overrides updates the engine on every launch.
        env["REX_METAL_FRAME_GEN"] = settings.effectiveFrameGeneration(for: game.titleKey) ? "true" : "false"
        env.merge(settings.upscaleEnvironment(for: game.titleKey)) { _, new in new }
        env[LauncherSettings.refreshRateEnvKey] = String(settings.effectiveGuestRefreshRate(for: game.titleKey).rawValue)
        env.merge(MultiplayerSessionState.shared.launchEnvironmentOverrides()) { _, new in new }
        env["METAL360_IOS_SUPPORT_DIR"] = supportURL.path
        env["METAL360_IOS_SAVEPOINTS_DIR"] = savepointsURL.path
        env["METAL360_IOS_ASSET_SOURCE"] = resolved.source.rawValue
        env["METAL360_GAME_ID"] = manifest.id
        if kind == .universalVM { env["METAL360_IOS_MODULE_DYLIB"] = dylibURL.path }
        if let shaderPrebuildURL {
            env["METAL360_IOS_SHADER_PREBUILD_DIR"] = shaderPrebuildURL.path
        }

        // argv[0] is skipped by rex::CLIArgList::Parse; flags match rex/app/command_line.cpp.
        let extra = manifest.extraArguments ?? []
        var args = [manifest.id]
        if let assets = resolved.url {
            args.append("--game_data_root=\(assets.path)")
        }
        args.append("--user_data_root=\(supportURL.path)")
        if let loadSavepointURL {
            args.append(LaunchSpecBuilder.loadSavepointArgument(loadSavepointURL))
        }
        if !extra.contains(where: { $0.hasPrefix("--cache_root") || $0.hasPrefix("--app.cache_root") }) {
            let cacheURL = supportURL.appendingPathComponent("cache", isDirectory: true)
            args.append("--cache_root=\(cacheURL.path)")
        }
        if !extra.contains(where: { $0.hasPrefix("--gpu.driver") }) {
            args.append("--gpu.driver=\(manifest.gpuDriver ?? "metal")")
        }
        if effectiveVideo.showFPS && !extra.contains(where: { $0.hasPrefix("--ui.show_fps") }) {
            args.append("--ui.show_fps=true")
        }
        if effectiveVideo.precompileShadersBeforePlay
            && !extra.contains(where: { $0.hasPrefix("--gpu.metal.shader_seed_precompile_blocking") }) {
            args.append("--gpu.metal.shader_seed_precompile_blocking=true")
        }
        args.append(contentsOf: extra)

        var launchModuleURLs: [String: URL] = [:]
        if let rawModules = manifest.launchModules {
            for (xexKey, dylibName) in rawModules {
                let normalizedKey = xexKey
                    .replacingOccurrences(of: "\\", with: "/")
                    .split(separator: "/")
                    .last
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } ?? ""
                let trimmedDylib = dylibName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !normalizedKey.isEmpty, !trimmedDylib.isEmpty {
                    launchModuleURLs[normalizedKey] = layout.frameworksURL.appendingPathComponent(trimmedDylib, isDirectory: false)
                }
            }
        }

        return IOSGameLaunchPlan(
            gameID: manifest.id,
            displayName: manifest.displayName,
            titleKey: manifest.titleId,
            dylibURL: dylibURL,
            entrySymbol: kind == .universalVM
                ? Metal360RuntimeSymbol.iosRunTitleVM
                : (manifest.entrySymbol ?? Metal360RuntimeSymbol.iosRunTitle),
            assetsURL: resolved.url,
            assetSource: resolved.source,
            securityScopedRootURL: resolved.securityScopedRootURL,
            supportURL: supportURL,
            savepointsURL: savepointsURL,
            shaderPrebuildURL: shaderPrebuildURL,
            saveState: saveState,
            runOnMainThread: manifest.runOnMainThread ?? false,
            arguments: args,
            environment: env,
            launchModules: kind == .universalVM ? [:] : launchModuleURLs,
            executionKind: kind,
            executionNote: executionNote
        )
    }
}

/// Inspects and safely clears a title's compiled Metal shader cache (`<support>/cache`) without touching saves.
public enum ShaderCacheManager {
    public enum CacheError: Error, Equatable, LocalizedError, Sendable {
        case invalidCacheDirectory(URL)

        public var errorDescription: String? {
            switch self {
            case .invalidCacheDirectory(let url):
                return "Refusing to clear non-cache directory: \(url.lastPathComponent)"
            }
        }
    }

    public static func cacheDirectoryURL(supportURL: URL) -> URL {
        supportURL.appendingPathComponent("cache", isDirectory: true)
    }

    /// Recursively computes the total regular-file byte size of `cacheURL` (returns `0` when absent or empty).
    public static func cacheSizeBytes(at cacheURL: URL, fileManager fm: FileManager = .default) -> UInt64 {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: cacheURL.path, isDirectory: &isDir), isDir.boolValue else {
            return 0
        }
        guard let enumerator = fm.enumerator(
            at: cacheURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize,
                  size > 0
            else {
                continue
            }
            total &+= UInt64(size)
        }
        return total
    }

    /// Human-readable status string for the Game Settings page (e.g. `"Compiled cache: 42.3 MB"` or `"Not yet compiled"`).
    public static func formattedCacheStatus(at cacheURL: URL, fileManager fm: FileManager = .default) -> String {
        let bytes = cacheSizeBytes(at: cacheURL, fileManager: fm)
        guard bytes > 0 else {
            return "Not yet compiled"
        }
        return "Compiled cache: \(M360ArchiveMetadata.formatByteCount(bytes))"
    }

    /// Deletes only the contents inside `<support>/cache`, never touching sibling save data or support files.
    /// Returns the approximate number of bytes removed.
    @discardableResult
    public static func clearCache(at cacheURL: URL, fileManager fm: FileManager = .default) throws -> UInt64 {
        guard cacheURL.lastPathComponent.lowercased() == "cache" else {
            throw CacheError.invalidCacheDirectory(cacheURL)
        }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: cacheURL.path, isDirectory: &isDir), isDir.boolValue else {
            return 0
        }
        let bytesBefore = cacheSizeBytes(at: cacheURL, fileManager: fm)
        let children = try fm.contentsOfDirectory(at: cacheURL, includingPropertiesForKeys: nil)
        for child in children {
            try fm.removeItem(at: child)
        }
        return bytesBefore
    }
}
