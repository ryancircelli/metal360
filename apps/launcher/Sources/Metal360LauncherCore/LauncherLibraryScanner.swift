// SPDX-License-Identifier: 0BSD

import Foundation

/// Scans macOS `.app` launcher folders, `.rexsp` savepoint directories, and iOS `GameModule.json` manifests.
public struct LauncherLibraryScanner: Sendable {
    public init() {}

    /// Scans a macOS launchers directory (default `~/Games/Launchers/`) for Metal360 `.app` bundles.
    public func scanMacOSLibrary(
        launchersDirectory: URL,
        applicationSupportDirectory: URL
    ) -> [GameEntry] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: launchersDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var entries: [GameEntry] = []
        for url in items where url.pathExtension.lowercased() == "app" {
            if let entry = parseMacOSAppBundle(
                at: url,
                applicationSupportDirectory: applicationSupportDirectory,
                fileManager: fm
            ) {
                entries.append(entry)
            }
        }

        return entries.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    /// Parses a single macOS `.app` bundle if it contains valid `Metal360Game` metadata.
    public func parseMacOSAppBundle(
        at bundleURL: URL,
        applicationSupportDirectory: URL,
        fileManager fm: FileManager = .default
    ) -> GameEntry? {
        let infoPlistURL = bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Info.plist", isDirectory: false)

        guard let plistData = try? Data(contentsOf: infoPlistURL),
              let rawPlist = try? PropertyListSerialization.propertyList(
                  from: plistData,
                  options: [],
                  format: nil
              ) as? [String: Any]
        else {
            return nil
        }

        guard let gameID = (rawPlist["Metal360Game"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !gameID.isEmpty,
              let executableName = (rawPlist["CFBundleExecutable"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !executableName.isEmpty
        else {
            return nil
        }

        let executableURL = bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("MacOS", isDirectory: true)
            .appendingPathComponent(executableName, isDirectory: false)

        guard fm.isExecutableFile(atPath: executableURL.path) else {
            return nil
        }

        // The support folder is the title id; `Metal360SupportName` is the same value, kept for the C launcher.
        let titleId = (rawPlist["Metal360TitleID"] as? String).flatMap { TitleID.parse($0) }
            ?? (rawPlist["Metal360SupportName"] as? String).flatMap { TitleID.parse($0) }
        let titleKey = titleId ?? gameID

        let displayName =
            (rawPlist["CFBundleDisplayName"] as? String)
            ?? (rawPlist["CFBundleName"] as? String)
            ?? bundleURL.deletingPathExtension().lastPathComponent

        let bundleIdentifier =
            (rawPlist["CFBundleIdentifier"] as? String)
            ?? "io.metal360.game.\(gameID)"

        let version =
            (rawPlist["CFBundleShortVersionString"] as? String)
            ?? (rawPlist["CFBundleVersion"] as? String)
            ?? "0.1.0"

        let buildStamp = parseBuildStamp(rawPlist["Metal360Build"])
        let iconURL = resolveBundleIcon(bundleURL: bundleURL, iconField: rawPlist["CFBundleIconFile"] as? String, fileManager: fm)
        let saveStates = (scanSaveStates(
            gameID: gameID,
            titleKey: titleKey,
            savepointsDirectory: applicationSupportDirectory
                .appendingPathComponent(titleKey, isDirectory: true)
                .appendingPathComponent("savepoints", isDirectory: true),
            fileManager: fm
        ) + SavepointStore(supportRoot: applicationSupportDirectory).list(gameID: gameID, titleKey: titleKey))
            .sorted { $0.modifiedAt > $1.modifiedAt }

        return GameEntry(
            gameID: gameID,
            titleId: titleId,
            displayName: displayName,
            bundleIdentifier: bundleIdentifier,
            version: version,
            buildStamp: buildStamp,
            source: .macOSBundle(bundleURL: bundleURL, executableURL: executableURL, iconURL: iconURL),
            saveStates: saveStates,
            artworkURL: iconURL
        )
    }

    /// Scans a `savepoints/` directory for `.rexsp` snapshots (with optional `.json` sidecar metadata).
    public func scanSaveStates(
        gameID: String,
        titleKey: String,
        savepointsDirectory: URL,
        fileManager fm: FileManager = .default
    ) -> [SaveStateEntry] {
        guard let files = try? fm.contentsOfDirectory(
            at: savepointsDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var results: [SaveStateEntry] = []
        for fileURL in files where fileURL.pathExtension.lowercased() == "rexsp" {
            let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
            guard values?.isRegularFile ?? true else { continue }
            let size = Int64(values?.fileSize ?? 0)
            let modifiedAt = values?.contentModificationDate ?? Date.distantPast
            let stem = fileURL.deletingPathExtension().lastPathComponent
            let sceneLabel = readSidecarSceneLabel(for: fileURL)

            results.append(SaveStateEntry(
                gameID: gameID,
                titleKey: titleKey,
                name: stem,
                fileURL: fileURL,
                sizeBytes: size,
                modifiedAt: modifiedAt,
                sceneLabel: sceneLabel
            ))
        }

        return results.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    /// Scans embedded iOS signed game module manifests (`GameModule.json`) and Documents asset folders.
    public func scanIOSModules(
        modulesDirectory: URL,
        frameworksDirectory: URL,
        documentsDirectory: URL,
        bundledDataDirectory: URL? = nil,
        gameDataDirectory: URL? = nil,
        includeUniversalVMArchives: Bool = false
    ) -> [GameEntry] {
        let fm = FileManager.default
        let docsSummary = IOSAssetResolver.summarizeDocumentsDirectory(documentsDirectory, fileManager: fm)
        DiagnosticLogStore.shared?.log(docsSummary, category: "docs")
        let folders = (try? fm.contentsOfDirectory(
            at: modulesDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        if folders.isEmpty && !includeUniversalVMArchives { return [] }

        let decoder = JSONDecoder()
        var entries: [GameEntry] = []

        for folder in folders {
            let manifestURL = folder.appendingPathComponent("GameModule.json", isDirectory: false)
            guard let data = try? Data(contentsOf: manifestURL) else {
                continue
            }
            let manifest: IOSGameModuleManifest
            do {
                manifest = try decoder.decode(IOSGameModuleManifest.self, from: data)
            } catch {
                DiagnosticLogStore.shared?.log(
                    "failed to decode \(folder.lastPathComponent)/GameModule.json: \(error)",
                    category: "assets"
                )
                continue
            }

            let dylibURL = frameworksDirectory.appendingPathComponent(manifest.dylibName, isDirectory: false)
            guard fm.fileExists(atPath: dylibURL.path) else {
                continue
            }

            let metal360Root = documentsDirectory.appendingPathComponent("Metal360", isDirectory: true)
            let assetsURL = metal360Root
                .appendingPathComponent("Assets", isDirectory: true)
                .appendingPathComponent(manifest.titleId, isDirectory: true)
            let bookmarksDir = metal360Root.appendingPathComponent("Bookmarks", isDirectory: true)

            // Saved Security-Scoped Bookmark first, then Documents `.m360` archives matched by title_id/game_id, then bundled Data/.
            let resolved = IOSAssetResolver.resolveDetailed(
                gameID: manifest.id,
                titleID: manifest.titleId,
                requiredMarker: manifest.requiredAssetMarker,
                documentsAssetsURL: assetsURL,
                documentsDirectory: documentsDirectory,
                bundledAssetsURL: bundledDataDirectory?.appendingPathComponent(manifest.id, isDirectory: true),
                gameDataDirectory: gameDataDirectory,
                bookmarksDirectory: bookmarksDir,
                useUserDefaultsBookmarkFallback: true,
                fileManager: fm
            )
            let assetsImported = resolved.url != nil
            var m360Meta: M360ArchiveMetadata?
            if let resolvedURL = resolved.url, IOSAssetResolver.isM360File(resolvedURL) {
                let scoped = resolved.securityScopedRootURL?.startAccessingSecurityScopedResource() ?? false
                defer { if scoped { resolved.securityScopedRootURL?.stopAccessingSecurityScopedResource() } }
                m360Meta = try? M360HeaderReader.readMetadata(at: resolvedURL)
            }
            let artworkURL = resolveModuleArtwork(in: folder, fileManager: fm)
            DiagnosticLogStore.shared?.log(
                "scan \(manifest.id) (titleId=\(manifest.titleId)): source=\(resolved.source.rawValue) path=\(resolved.url?.path ?? "none") m360=\(m360Meta?.badgeSummary ?? "none") artwork=\(artworkURL?.lastPathComponent ?? "none")",
                category: "assets"
            )
            let savepointsDir = metal360Root
                .appendingPathComponent("Savepoints", isDirectory: true)
                .appendingPathComponent(manifest.id, isDirectory: true)
            // The engine writes snapshots under <user_data_root>/savepoints.
            let engineSavepointsDir = metal360Root
                .appendingPathComponent("Support", isDirectory: true)
                .appendingPathComponent(manifest.titleId, isDirectory: true)
                .appendingPathComponent("savepoints", isDirectory: true)

            let saveStates = (
                scanSaveStates(
                    gameID: manifest.id,
                    titleKey: manifest.titleId,
                    savepointsDirectory: savepointsDir,
                    fileManager: fm
                ) + scanSaveStates(
                    gameID: manifest.id,
                    titleKey: manifest.titleId,
                    savepointsDirectory: engineSavepointsDir,
                    fileManager: fm
                ) + SavepointStore(supportRoot: metal360Root.appendingPathComponent("Support", isDirectory: true))
                    .list(gameID: manifest.id, titleKey: manifest.titleId)
            ).sorted { $0.modifiedAt > $1.modifiedAt }

            entries.append(GameEntry(
                gameID: manifest.id,
                titleId: manifest.titleId,
                displayName: manifest.displayName,
                bundleIdentifier: "io.metal360.ios.\(manifest.id)",
                version: manifest.version,
                source: .iOSModule(
                    manifestURL: manifestURL,
                    dylibURL: dylibURL,
                    assetsURL: resolved.url,
                    assetsImported: assetsImported
                ),
                saveStates: saveStates,
                m360Metadata: m360Meta,
                artworkURL: artworkURL
            ))
        }

        if includeUniversalVMArchives {
            entries += scanUniversalVMArchives(
                assetsDirectory: documentsDirectory
                    .appendingPathComponent("Metal360", isDirectory: true)
                    .appendingPathComponent("Assets", isDirectory: true),
                modulesDirectory: modulesDirectory,
                frameworksDirectory: frameworksDirectory,
                knownTitleIDs: Set(entries.compactMap { $0.titleId }),
                fileManager: fm
            )
        }

        return entries.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    /// `Assets/*.m360` archives whose title id has no bundled game module. They run on the Universal Zero-JIT VM.
    func scanUniversalVMArchives(
        assetsDirectory: URL,
        modulesDirectory: URL,
        frameworksDirectory: URL,
        knownTitleIDs: Set<String>,
        fileManager fm: FileManager
    ) -> [GameEntry] {
        guard let files = try? fm.contentsOfDirectory(
            at: assetsDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return [] }
        var seen = knownTitleIDs
        var out: [GameEntry] = []
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where file.pathExtension.lowercased() == "m360" {
            guard let meta = try? M360HeaderReader.readMetadata(at: file),
                  let titleID = TitleID.parse(meta.titleID),
                  seen.insert(titleID).inserted else { continue }
            let supportRoot = assetsDirectory.deletingLastPathComponent()
                .appendingPathComponent("Support", isDirectory: true)
            let saveStates = (scanSaveStates(
                gameID: titleID, titleKey: titleID,
                savepointsDirectory: supportRoot
                    .appendingPathComponent(titleID, isDirectory: true)
                    .appendingPathComponent("savepoints", isDirectory: true),
                fileManager: fm) + SavepointStore(supportRoot: supportRoot).list(gameID: titleID, titleKey: titleID))
                .sorted { $0.modifiedAt > $1.modifiedAt }
            let name = meta.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(GameEntry(
                gameID: titleID,
                titleId: titleID,
                displayName: name.isEmpty ? titleID : name,
                bundleIdentifier: "io.metal360.ios.vm.\(titleID)",
                version: "VM",
                source: .iOSModule(
                    manifestURL: modulesDirectory.appendingPathComponent(titleID, isDirectory: true)
                        .appendingPathComponent("GameModule.json", isDirectory: false),
                    dylibURL: frameworksDirectory.appendingPathComponent("libgame_\(titleID).dylib", isDirectory: false),
                    assetsURL: file,
                    assetsImported: true),
                saveStates: saveStates,
                m360Metadata: meta,
                universalVMOnly: true))
        }
        return out
    }

    private func parseBuildStamp(_ raw: Any?) -> [String: String] {
        guard let jsonString = raw as? String,
              let data = jsonString.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return [:]
        }
        var out: [String: String] = [:]
        for (key, value) in dict {
            out[key] = "\(value)"
        }
        return out
    }

    private func resolveBundleIcon(bundleURL: URL, iconField: String?, fileManager fm: FileManager) -> URL? {
        let resources = bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Resources", isDirectory: true)

        if let iconField, !iconField.isEmpty {
            let direct = resources.appendingPathComponent(iconField, isDirectory: false)
            if fm.fileExists(atPath: direct.path) {
                return direct
            }
            let withIcns = resources.appendingPathComponent("\(iconField).icns", isDirectory: false)
            if fm.fileExists(atPath: withIcns.path) {
                return withIcns
            }
        }
        let fallback = resources.appendingPathComponent("AppIcon.icns", isDirectory: false)
        if fm.fileExists(atPath: fallback.path) {
            return fallback
        }
        return nil
    }

    private func resolveModuleArtwork(in moduleFolder: URL, fileManager fm: FileManager) -> URL? {
        for candidateName in ["cover.png", "cover.jpg", "icon.png", "banner.png"] {
            let url = moduleFolder.appendingPathComponent(candidateName, isDirectory: false)
            if fm.fileExists(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    private func readSidecarSceneLabel(for savepointURL: URL) -> String? {
        let sidecarURL = savepointURL.deletingPathExtension().appendingPathExtension("json")
        guard let data = try? Data(contentsOf: sidecarURL),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return (dict["scene"] as? String) ?? (dict["label"] as? String)
    }
}

/// Resolves real game cover artwork bytes for a `GameEntry`:
/// 1. Embedded `.m360` `meta/cover.png` (or `meta/icon.png` / `meta/cover.*`),
/// 2. Bundled `GameModules/<id>/cover.png` (or `icon.png` / `banner.png`) on iOS,
/// 3. `.app/Contents/Resources/AppIcon.icns` on macOS.
public enum GameArtworkLoader {
    public static func loadArtworkData(
        for game: GameEntry,
        bookmarksDirectory: URL? = nil,
        useUserDefaultsBookmarkFallback: Bool = true
    ) -> Data? {
        if let custom = LibraryMetadataStore.shared.loadCustomCoverData(for: game.titleKey) {
            return custom
        }
        if case .iOSModule(_, _, let assetsURL, _) = game.source,
           let assetsURL,
           IOSAssetResolver.isM360File(assetsURL) {
            var scopedURL: URL?
            if let bookmarksDirectory {
                let store = IOSAssetBookmarkStore(
                    bookmarksDirectory: bookmarksDirectory,
                    useUserDefaultsFallback: useUserDefaultsBookmarkFallback
                )
                if let resolved = store.resolveBookmark(for: game.gameID) {
                    if resolved.securityScopedRootURL.startAccessingSecurityScopedResource() {
                        scopedURL = resolved.securityScopedRootURL
                    }
                }
            }
            defer { scopedURL?.stopAccessingSecurityScopedResource() }

            if let data = M360HeaderReader.readMetaFile(named: "cover.png", at: assetsURL)
                ?? M360HeaderReader.readMetaFile(named: "icon.png", at: assetsURL)
                ?? M360HeaderReader.readCoverData(at: assetsURL, metadata: game.m360Metadata) {
                return data
            }
        }

        if let artworkURL = game.artworkURL,
           let data = try? Data(contentsOf: artworkURL),
           !data.isEmpty {
            return data
        }

        if case .macOSBundle(_, _, let iconURL) = game.source,
           let iconURL,
           let data = try? Data(contentsOf: iconURL),
           !data.isEmpty {
            return data
        }

        return nil
    }
}
