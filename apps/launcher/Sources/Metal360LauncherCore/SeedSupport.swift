// SPDX-License-Identifier: 0BSD

import Foundation

/// First-launch, non-destructive installer for `<App>.app/SeedSupport/<title_id>/`
/// (and `ShaderPrebuild/<id>/`) into `Documents/Metal360/Support/`.
///
/// A seed is copied only when the destination folder is absent or has no visible content,
/// so on-device progress made after the first boot is never overwritten or merged into.
public struct SeedSupportInstaller: Sendable {
    public struct Report: Equatable, Sendable {
        public var installed: [String] = []
        public var skipped: [String] = []
        public init(installed: [String] = [], skipped: [String] = []) {
            self.installed = installed
            self.skipped = skipped
        }
    }

    /// Hidden marker written into each freshly seeded folder (diagnostics only).
    public static let markerFileName = ".metal360-seeded.json"

    public init() {}

    /// Installs every `<seedRoot>/<name>/` directory into `<supportRoot>/<name>/` when missing.
    @discardableResult
    public func installMissingSupport(
        seedRoot: URL,
        supportRoot: URL,
        fileManager fm: FileManager = .default
    ) throws -> Report {
        var report = Report()
        guard let names = try? fm.contentsOfDirectory(atPath: seedRoot.path) else {
            return report
        }
        for name in names.sorted() where !name.hasPrefix(".") {
            let source = seedRoot.appendingPathComponent(name, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: source.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let destination = supportRoot.appendingPathComponent(name, isDirectory: true)
            if try installIfAbsent(source: source, destination: destination, fileManager: fm) {
                report.installed.append(name)
            } else {
                report.skipped.append(name)
            }
        }
        return report
    }

    /// Copies `source` to `destination` when the destination is absent or visibly empty.
    /// Returns `true` when a copy happened.
    @discardableResult
    public func installIfAbsent(source: URL, destination: URL, fileManager fm: FileManager = .default) throws -> Bool {
        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: destination.path, isDirectory: &isDir)
        if exists {
            guard isDir.boolValue, !IOSAssetResolver.directoryHasVisibleContent(destination, fileManager: fm) else {
                return false
            }
        }

        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        // Stage next to the destination, then swap in, so an interrupted copy never looks seeded.
        let staging = parent.appendingPathComponent(".\(destination.lastPathComponent).seeding-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.copyItem(at: source, to: staging)
            let marker: [String: String] = [
                "source": source.lastPathComponent,
                "seededAt": ISO8601DateFormatter().string(from: Date()),
            ]
            let data = try JSONSerialization.data(withJSONObject: marker, options: [.sortedKeys])
            try data.write(to: staging.appendingPathComponent(Self.markerFileName, isDirectory: false))
            if exists {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: staging, to: destination)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
        return true
    }
}

/// One-call bootstrap the iOS app runs on launch / foreground.
public enum Metal360IOSBootstrap {
    /// Starts the per-launch diagnostic log (`Documents/Metal360/Logs/`), records the device
    /// environment, installs crash breadcrumbs, mirrors to iCloud when entitled, and publishes
    /// the store as `DiagnosticLogStore.shared`.
    @discardableResult
    public static func startDiagnostics(layout: Metal360IOSLayout, installCrashHandlers: Bool = true) -> DiagnosticLogStore? {
        if let existing = DiagnosticLogStore.shared { return existing }
        let store = DiagnosticLogStore(logsDirectory: layout.logsRootURL)
        guard (try? store.startSession()) != nil else { return nil }
        store.logEnvironment(frameworksURL: layout.frameworksURL)
        if let crash = store.pendingCrashMarker() {
            store.log("previous run crashed:\n\(crash)", category: "crash")
        }
        if installCrashHandlers {
            // Breadcrumb handlers write the same last-crash.txt, plus the running title and mode.
            CrashBreadcrumbStore.installHandlers(logDirectory: store.logsDirectory)
            MemoryPressureMonitor.shared.start()
        }
        store.mirrorToUbiquityContainerIfAvailable()
        DiagnosticLogStore.shared = store
        return store
    }

    public struct Result: Equatable, Sendable {
        public var seededSupport: [String]
        public var seededShaderCaches: [String]
    }

    /// Creates the Documents tree, seeds support/save data and shader caches non-destructively,
    /// and creates per-title `Assets/<id>/` + `Savepoints/<id>/` folders so they show up in Files.
    @discardableResult
    public static func prepare(layout: Metal360IOSLayout, fileManager fm: FileManager = .default) -> Result {
        var result = Result(seededSupport: [], seededShaderCaches: [])
        try? layout.ensureDocumentDirectories(fileManager: fm)

        let installer = SeedSupportInstaller()
        if let report = try? installer.installMissingSupport(
            seedRoot: layout.seedSupportRootURL,
            supportRoot: layout.supportRootURL,
            fileManager: fm
        ) {
            result.seededSupport = report.installed
        }

        let decoder = JSONDecoder()
        let modules = (try? fm.contentsOfDirectory(atPath: layout.gameModulesURL.path)) ?? []
        for folder in modules.sorted() where !folder.hasPrefix(".") {
            let manifestURL = layout.gameModulesURL
                .appendingPathComponent(folder, isDirectory: true)
                .appendingPathComponent("GameModule.json", isDirectory: false)
            guard let data = try? Data(contentsOf: manifestURL),
                  let manifest = try? decoder.decode(IOSGameModuleManifest.self, from: data)
            else { continue }

            try? fm.createDirectory(at: layout.assetsURL(for: manifest.titleId), withIntermediateDirectories: true)
            try? fm.createDirectory(at: layout.savepointsURL(for: manifest.id), withIntermediateDirectories: true)

            // Prebuilt shader cache -> <support>/cache (the engine's default cache_root).
            let shaderSource = layout.shaderPrebuildURL(for: manifest.id)
            if fm.fileExists(atPath: shaderSource.path) {
                let cacheDest = layout.supportURL(for: manifest.titleId).appendingPathComponent("cache", isDirectory: true)
                if (try? installer.installIfAbsent(source: shaderSource, destination: cacheDest, fileManager: fm)) == true {
                    result.seededShaderCaches.append(manifest.id)
                }
            }
        }
        return result
    }
}

/// Where a picked Files item should land.
public enum Metal360ImportContext: Equatable, Sendable {
    /// Games blade: folders become retail assets, `.rexsp` files become savepoints.
    case games(gameID: String?)
    /// Save States blade: folders become support/profile data, `.rexsp` files become savepoints.
    case saveStates(gameID: String?, titleKey: String?)
}

/// How a picked game folder should be imported.
public enum Metal360FolderImportMode: Equatable, Sendable {
    /// Save a persistent iOS Security-Scoped Bookmark in-place (instant, zero duplication); falls back to copy if bookmarking fails.
    case linkInPlace
    /// Copy the folder into `Documents/Metal360/Assets/<gameID>/`.
    case copyToLocal
}

/// Result of importing a single picked item.
public struct Metal360ImportResult: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case assets, support, savepoint
    }
    public let kind: Kind
    public let destination: URL
    public let linkedInPlace: Bool
    public let iCloudDownloading: Bool
    public let statusMessage: String?
    /// Embedded game module IDs automatically matched & updated by this import (e.g. `["bo2", "bo2mp"]`).
    public let matchedGameIDs: [String]

    public init(
        kind: Kind,
        destination: URL,
        linkedInPlace: Bool = false,
        iCloudDownloading: Bool = false,
        statusMessage: String? = nil,
        matchedGameIDs: [String] = []
    ) {
        self.kind = kind
        self.destination = destination
        self.linkedInPlace = linkedInPlace
        self.iCloudDownloading = iCloudDownloading
        self.statusMessage = statusMessage
        self.matchedGameIDs = matchedGameIDs
    }
}

public enum Metal360ImportError: Error, Equatable, LocalizedError, Sendable {
    case unsupportedItem(String)
    case noTargetGame(String)
    case noInstalledModule(displayName: String, titleID: String)
    case invalidM360Archive(fileName: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedItem(let name):
            return "'\(name)' is not supported on iOS. Import a .m360 game archive (convert .iso/GOD/STFS on Mac via `metal360 pack-m360`) or a .rexsp save state."
        case .noTargetGame(let name):
            return "Select a game before importing '\(name)'."
        case .noInstalledModule(let displayName, let titleID):
            if titleID.isEmpty {
                return "No installed module for \(displayName)"
            }
            return "No installed module for \(displayName) (\(titleID))"
        case .invalidM360Archive(let fileName, let reason):
            return "Cannot import '\(fileName)': \(reason)"
        }
    }
}

/// Imports `.m360` game archives (routed automatically by `title_id`/`game_id`) and `.rexsp` save states into `Documents/Metal360/`.
public struct Metal360DocumentImporter: Sendable {
    public let layout: Metal360IOSLayout

    public init(layout: Metal360IOSLayout) {
        self.layout = layout
    }

    public func importItem(
        at source: URL,
        context: Metal360ImportContext,
        folderMode: Metal360FolderImportMode = .copyToLocal,
        requiredMarker: String? = "default.xex",
        useUserDefaultsBookmarkFallback: Bool = false,
        diagnostics: DiagnosticLogStore? = DiagnosticLogStore.shared,
        fileManager fm: FileManager = .default
    ) throws -> Metal360ImportResult {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        let name = source.lastPathComponent
        var isDir: ObjCBool = false
        let existsOnDisk = fm.fileExists(atPath: source.path, isDirectory: &isDir)

        // Direct `.m360` archive (or iCloud placeholder) -> automatic title_id / game_id module routing!
        let isM360Pick = IOSAssetResolver.isM360File(source) || IOSAssetResolver.isICloudM360Placeholder(source)
        if !isDir.boolValue, isM360Pick {
            guard case .games = context else {
                throw Metal360ImportError.unsupportedItem(name)
            }
            return try importM360Archive(
                at: source,
                existsOnDisk: existsOnDisk,
                folderMode: folderMode,
                preferMove: folderMode == .copyToLocal,
                useUserDefaultsBookmarkFallback: useUserDefaultsBookmarkFallback,
                diagnostics: diagnostics,
                fileManager: fm
            )
        }

        guard existsOnDisk else {
            diagnostics?.log("import rejected (missing on disk): \(source.path)", category: "import")
            throw Metal360ImportError.unsupportedItem(name)
        }

        // Loose folders and .iso files are intentionally NOT imported as games on iOS; only `.m360` and `.rexsp`.
        if isDir.boolValue {
            diagnostics?.log("import rejected (folder not supported on iOS): \(source.path)", category: "import")
            throw Metal360ImportError.unsupportedItem(name)
        }

        guard source.pathExtension.lowercased() == "rexsp" else {
            diagnostics?.log("import rejected (unsupported extension): \(source.path)", category: "import")
            throw Metal360ImportError.unsupportedItem(name)
        }
        let gameID: String?
        switch context {
        case .games(let id): gameID = id
        case .saveStates(let id, _): gameID = id
        }
        guard let gameID else { throw Metal360ImportError.noTargetGame(name) }
        let dir = layout.savepointsURL(for: gameID)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = uniqueDestination(for: name, in: dir, fileManager: fm)
        try fm.copyItem(at: source, to: dest)
        // Carry a `.json` scene sidecar along when it sits next to the save.
        let sidecar = source.deletingPathExtension().appendingPathExtension("json")
        let sidecarDest = dest.deletingPathExtension().appendingPathExtension("json")
        if fm.fileExists(atPath: sidecar.path), !fm.fileExists(atPath: sidecarDest.path) {
            try? fm.copyItem(at: sidecar, to: sidecarDest)
        }
        diagnostics?.log("imported savepoint \(source.lastPathComponent) -> \(dest.path)", category: "import")
        return Metal360ImportResult(kind: .savepoint, destination: dest, matchedGameIDs: [gameID])
    }

    /// Handles an incoming file URL from iOS "Share → Open in Metal360" / Files app (`.onOpenURL`).
    ///
    /// Strictly accepts `.m360` archives (routed automatically to all matching installed modules by `title_id` / `game_id`)
    /// or `.rexsp` save states. Never mis-links to whichever game card happens to be selected.
    public func importIncomingOpenURL(
        _ url: URL,
        fallbackGameID: String?,
        useUserDefaultsBookmarkFallback: Bool = false,
        diagnostics: DiagnosticLogStore? = DiagnosticLogStore.shared,
        fileManager fm: FileManager = .default
    ) throws -> (gameIDs: [String], result: Metal360ImportResult) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let name = url.lastPathComponent
        if url.pathExtension.lowercased() == "rexsp" {
            let result = try importItem(
                at: url,
                context: .saveStates(gameID: fallbackGameID, titleKey: nil),
                folderMode: .copyToLocal,
                useUserDefaultsBookmarkFallback: useUserDefaultsBookmarkFallback,
                diagnostics: diagnostics,
                fileManager: fm
            )
            return (result.matchedGameIDs, result)
        }

        guard IOSAssetResolver.isM360File(url) || IOSAssetResolver.isICloudM360Placeholder(url) else {
            diagnostics?.log("openURL rejected unsupported item: \(url.path)", category: "openURL")
            throw Metal360ImportError.unsupportedItem(name)
        }

        let standardizedSource = url.standardizedFileURL.path
        let inboxPrefix = layout.documentsURL.appendingPathComponent("Inbox", isDirectory: true).standardizedFileURL.path
        let isInInbox = standardizedSource.hasPrefix(inboxPrefix + "/") || standardizedSource.contains("/Documents/Inbox/")

        var isDir: ObjCBool = false
        let existsOnDisk = fm.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue

        let result = try importM360Archive(
            at: url,
            existsOnDisk: existsOnDisk,
            folderMode: isInInbox ? .copyToLocal : .linkInPlace,
            preferMove: isInInbox,
            useUserDefaultsBookmarkFallback: useUserDefaultsBookmarkFallback,
            diagnostics: diagnostics,
            fileManager: fm
        )
        return (result.matchedGameIDs, result)
    }

    /// Reads the `.m360` header, matches ALL installed modules by `title_id` (case-insensitive hex) or fallback `game_id`,
    /// and installs (copies or links in-place) cleanly without ever using the currently selected card.
    private func importM360Archive(
        at source: URL,
        existsOnDisk: Bool,
        folderMode: Metal360FolderImportMode,
        preferMove: Bool,
        useUserDefaultsBookmarkFallback: Bool,
        diagnostics: DiagnosticLogStore?,
        fileManager fm: FileManager
    ) throws -> Metal360ImportResult {
        let name = source.lastPathComponent
        let isPlaceholder = IOSAssetResolver.isICloudM360Placeholder(source)
        let placeholder = isPlaceholder
            ? source
            : IOSAssetResolver.siblingICloudPlaceholder(for: source, fileManager: fm)
        let notDownloaded = isPlaceholder || IOSAssetResolver.isUbiquitousItemNotDownloaded(source)

        // A picked file that isn't visible and isn't a pending iCloud download means iOS refused
        // security-scoped access (seen with in-place picks on re-signed installs); don't call it "downloading".
        if !existsOnDisk && !notDownloaded && placeholder == nil {
            diagnostics?.log("m360 access denied (not visible after security scope): \(source.path)", category: "import")
            throw Metal360ImportError.invalidM360Archive(
                fileName: name,
                reason: "iOS did not give Metal360 access to this file. Use Import Game (copy), move the file to Files › On My iPhone › Metal360, or use Download from URL."
            )
        }

        if notDownloaded || !existsOnDisk {
            try? fm.startDownloadingUbiquitousItem(at: source)
            if let placeholder, placeholder != source {
                try? fm.startDownloadingUbiquitousItem(at: placeholder)
            }
            diagnostics?.log("triggered iCloud download for m360 \(source.path)", category: "import")
            throw Metal360ImportError.invalidM360Archive(
                fileName: name,
                reason: "File is still downloading from iCloud Drive. Wait for download to finish, then import again."
            )
        }

        let meta: M360ArchiveMetadata
        do {
            meta = try M360HeaderReader.readMetadata(at: source)
        } catch {
            diagnostics?.log("m360 header read failed for \(name): \(error.localizedDescription)", category: "import")
            throw Metal360ImportError.invalidM360Archive(fileName: name, reason: error.localizedDescription)
        }

        let installedManifests = IOSAssetResolver.loadInstalledManifests(in: layout.gameModulesURL, fileManager: fm)
        let matchedModules = IOSAssetResolver.matchingModules(for: meta, in: installedManifests)
        guard !matchedModules.isEmpty else {
            let label = !meta.displayName.isEmpty
                ? meta.displayName
                : (!meta.gameID.isEmpty ? meta.gameID : source.deletingPathExtension().lastPathComponent)
            let tid = !meta.titleID.isEmpty ? meta.titleID : meta.gameID
            diagnostics?.log(
                "m360 rejected (no installed module): file=\(name) displayName='\(label)' title_id='\(meta.titleID)' game_id='\(meta.gameID)' installed=\(installedManifests.map { "\($0.id):\($0.titleId)" })",
                category: "import"
            )
            throw Metal360ImportError.noInstalledModule(displayName: label, titleID: tid)
        }

        let matchedIDs = matchedModules.map(\.id)
        let friendlyName: String = {
            if matchedModules.count == 1 {
                return matchedModules[0].displayName
            }
            if !meta.displayName.isEmpty {
                return meta.displayName
            }
            return matchedModules[0].displayName
        }()
        let canonicalStem: String = {
            let raw = !meta.gameID.isEmpty ? meta.gameID.lowercased() : matchedIDs[0].lowercased()
            let sanitized = raw.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." }
            return sanitized.isEmpty ? matchedIDs[0].lowercased() : sanitized
        }()

        diagnostics?.log(
            "import m360 mode=\(folderMode == .copyToLocal ? "copy" : "link") file=\(name) title_id=\(meta.titleID) game_id=\(meta.gameID) matched=\(matchedIDs) stem=\(canonicalStem) badge=\(meta.badgeSummary)",
            category: "import"
        )

        if folderMode == .copyToLocal {
            let dest = try installSingleFileArchive(
                from: source,
                gameIDs: matchedIDs,
                fileStemOverride: canonicalStem,
                extensionName: "m360",
                preferMove: preferMove,
                useUserDefaultsBookmarkFallback: useUserDefaultsBookmarkFallback,
                diagnostics: diagnostics,
                fileManager: fm
            )
            let msg = matchedModules.count > 1
                ? "Imported \(friendlyName) (.m360) — \(matchedModules.count) modules ready!"
                : "Imported \(friendlyName) (.m360)!"
            return Metal360ImportResult(
                kind: .assets,
                destination: dest,
                linkedInPlace: false,
                iCloudDownloading: false,
                statusMessage: msg,
                matchedGameIDs: matchedIDs
            )
        }

        // In-place link mode: save a persistent Security-Scoped Bookmark for every matched module.
        let store = IOSAssetBookmarkStore(
            bookmarksDirectory: layout.bookmarksRootURL,
            useUserDefaultsFallback: useUserDefaultsBookmarkFallback
        )
        var savedBookmarks = 0
        for id in matchedIDs {
            do {
                try store.saveBookmark(for: source, gameID: id, relativeSubpath: "", fileManager: fm)
                savedBookmarks += 1
            } catch {
                diagnostics?.log("m360 bookmark failed for \(id): \(error.localizedDescription)", category: "import")
            }
        }
        if savedBookmarks == matchedIDs.count {
            let msg = matchedModules.count > 1
                ? "Linked \(friendlyName) (.m360) — \(matchedModules.count) modules ready!"
                : "Linked \(friendlyName) (.m360)!"
            return Metal360ImportResult(
                kind: .assets,
                destination: source,
                linkedInPlace: true,
                iCloudDownloading: false,
                statusMessage: msg,
                matchedGameIDs: matchedIDs
            )
        }

        // Fallback if bookmark creation fails on a restricted provider: copy once into Documents/Metal360/Assets/.
        let dest = try installSingleFileArchive(
            from: source,
            gameIDs: matchedIDs,
            fileStemOverride: canonicalStem,
            extensionName: "m360",
            preferMove: false,
            useUserDefaultsBookmarkFallback: useUserDefaultsBookmarkFallback,
            diagnostics: diagnostics,
            fileManager: fm
        )
        let msg = matchedModules.count > 1
            ? "Imported \(friendlyName) (.m360) — \(matchedModules.count) modules ready!"
            : "Imported \(friendlyName) (.m360)!"
        return Metal360ImportResult(
            kind: .assets,
            destination: dest,
            linkedInPlace: false,
            iCloudDownloading: false,
            statusMessage: msg,
            matchedGameIDs: matchedIDs
        )
    }

    /// Moves (or copies) a single `.m360`/`.iso` file into `Documents/Metal360/Assets/<stem>.<ext>` and clears stale bookmarks.
    private func installSingleFileArchive(
        from source: URL,
        gameIDs: [String],
        fileStemOverride: String? = nil,
        extensionName: String,
        preferMove: Bool,
        useUserDefaultsBookmarkFallback: Bool,
        diagnostics: DiagnosticLogStore?,
        fileManager fm: FileManager
    ) throws -> URL {
        try fm.createDirectory(at: layout.assetsRootURL, withIntermediateDirectories: true)
        let stem = fileStemOverride ?? gameIDs.first ?? source.deletingPathExtension().lastPathComponent
        let dest = layout.assetsRootURL.appendingPathComponent("\(stem).\(extensionName)", isDirectory: false)
        if source.standardizedFileURL != dest.standardizedFileURL {
            if fm.fileExists(atPath: dest.path) {
                try fm.removeItem(at: dest)
            }
            if preferMove {
                do {
                    try fm.moveItem(at: source, to: dest)
                } catch {
                    try fm.copyItem(at: source, to: dest)
                }
            } else {
                try fm.copyItem(at: source, to: dest)
            }
        }
        let store = IOSAssetBookmarkStore(
            bookmarksDirectory: layout.bookmarksRootURL,
            useUserDefaultsFallback: useUserDefaultsBookmarkFallback
        )
        for id in gameIDs {
            store.removeBookmark(for: id, fileManager: fm)
        }
        diagnostics?.log("installed archive \(source.path) -> \(dest.path) for \(gameIDs)", category: "import")
        return dest
    }

    /// Coordinates reading `source` (safe for iCloud Drive folders) before recursively merging into `destination`.
    public func coordinatedMergeCopyDirectory(from source: URL, to destination: URL, fileManager fm: FileManager = .default) throws {
        var coordinatorError: NSError?
        var copyError: Error?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: source, options: [], error: &coordinatorError) { coordinatedURL in
            do {
                try mergeCopyDirectory(from: coordinatedURL, to: destination, fileManager: fm)
            } catch {
                copyError = error
            }
        }
        if let coordinatorError { throw coordinatorError }
        if let copyError { throw copyError }
    }

    /// Recursively copies `source` into `destination`, replacing same-named files and keeping extras.
    public func mergeCopyDirectory(from source: URL, to destination: URL, fileManager fm: FileManager = .default) throws {
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let entries = try fm.contentsOfDirectory(atPath: source.path)
        for entry in entries where entry != ".DS_Store" {
            let src = source.appendingPathComponent(entry)
            let dst = destination.appendingPathComponent(entry)
            var isDir: ObjCBool = false
            fm.fileExists(atPath: src.path, isDirectory: &isDir)
            if isDir.boolValue {
                try mergeCopyDirectory(from: src, to: dst, fileManager: fm)
            } else {
                if fm.fileExists(atPath: dst.path) {
                    try fm.removeItem(at: dst)
                }
                try fm.copyItem(at: src, to: dst)
            }
        }
    }

    private func uniqueDestination(for name: String, in dir: URL, fileManager fm: FileManager) -> URL {
        var candidate = dir.appendingPathComponent(name, isDirectory: false)
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var n = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(stem) (\(n)).\(ext)", isDirectory: false)
            n += 1
        }
        return candidate
    }
}
