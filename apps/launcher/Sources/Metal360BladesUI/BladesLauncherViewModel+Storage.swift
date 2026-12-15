// SPDX-License-Identifier: 0BSD

import Foundation
import Metal360LauncherCore

/// Storage inspector, local `.m360` delete, save export/import and headless shader precompile wiring.
extension BladesLauncherViewModel {
    /// `<support>` for `game` (`Documents/Metal360/Support/<name>` on iOS, `<Application Support>/<name>` on macOS).
    public func supportURL(for game: GameEntry) -> URL? {
        #if os(iOS)
        return iosLayout?.supportURL(for: game.titleKey)
        #else
        return settings.applicationSupportDirectoryURL.appendingPathComponent(game.titleKey, isDirectory: true)
        #endif
    }

    /// Launcher-side savepoints folder. iOS keeps `Documents/Metal360/Savepoints/<id>`; macOS keeps them in `<support>/savepoints`.
    public func savepointsURL(for game: GameEntry) -> URL? {
        #if os(iOS)
        return iosLayout?.savepointsURL(for: game.gameID)
        #else
        return nil
        #endif
    }

    /// The game's `.m360` and the security-scoped root to hold open while reading it (iCloud links).
    public func archiveLocation(for game: GameEntry) -> (url: URL, scopedRoot: URL?)? {
        if let layout = iosLayout,
           let plan = try? IOSGameLaunchPlanner(layout: layout).plan(for: game, settings: settings, universalVMAvailable: true),
           let url = plan.assetsURL, IOSAssetResolver.isM360File(url) {
            return (url, plan.securityScopedRootURL)
        }
        if case .iOSModule(_, _, let url?, _) = game.source, IOSAssetResolver.isM360File(url) {
            return (url, nil)
        }
        return nil
    }

    /// The `.m360` when it is a local copy inside `Documents/Metal360/Assets` (never a bookmarked or bundled file).
    public func localArchiveURL(for game: GameEntry) -> URL? {
        guard let layout = iosLayout, let url = archiveLocation(for: game)?.url,
              GameStorageManager.isLocalArchiveCopy(url, assetsRoot: layout.assetsRootURL)
        else {
            return nil
        }
        return url
    }

    public func archiveSummary(for game: GameEntry) -> M360ArchiveSummary? {
        guard let location = archiveLocation(for: game) else { return nil }
        let scoped = location.scopedRoot?.startAccessingSecurityScopedResource() ?? false
        defer { if scoped { location.scopedRoot?.stopAccessingSecurityScopedResource() } }
        return try? M360HeaderReader.readSummary(at: location.url)
    }

    public func storageBreakdown(for game: GameEntry, archiveSize: UInt64?) -> GameStorageBreakdown {
        guard let supportURL = supportURL(for: game) else { return GameStorageBreakdown() }
        var breakdown = GameStorageManager.breakdown(archiveURL: nil, supportURL: supportURL, savepointsURL: savepointsURL(for: game))
        breakdown.archiveBytes = archiveSize ?? 0
        return breakdown
    }

    /// Totals across every installed title: local `.m360` copies, shader caches, saves; plus device free space.
    public func storageOverview() -> (usage: GameStorageBreakdown, freeBytes: UInt64?) {
        var seenSupport = Set<String>()
        var usage = GameStorageBreakdown()
        for game in games where seenSupport.insert(game.titleKey).inserted {
            usage = usage + storageBreakdown(for: game, archiveSize: nil)
        }
        #if os(iOS)
        if let layout = iosLayout {
            usage.archiveBytes = GameStorageManager.directorySize(at: layout.assetsRootURL)
            return (usage, GameStorageManager.availableCapacityBytes(at: layout.documentsURL))
        }
        #endif
        return (usage, GameStorageManager.availableCapacityBytes(at: settings.applicationSupportDirectoryURL))
    }

    /// Deletes the local `.m360` copy for `game`; saves, savepoints and shader caches stay.
    public func deleteLocalArchive(for game: GameEntry) {
        guard let layout = iosLayout, let url = localArchiveURL(for: game) else {
            errorMessage = "No local .m360 copy to delete for \(game.displayName)."
            return
        }
        do {
            let freed = try GameStorageManager.deleteLocalArchive(url, assetsRoot: layout.assetsRootURL)
            diagnostics?.log("deleted local archive \(url.lastPathComponent) for \(game.gameID) freed=\(freed)", category: "assets")
            refreshLibrary()
            errorMessage = nil
            statusMessage = "Deleted \(url.lastPathComponent) (\(M360ArchiveMetadata.formatByteCount(freed)) freed). Saves were kept."
        } catch {
            errorMessage = "Could not delete archive: \(error.localizedDescription)"
        }
    }

    /// Writes `<title_id>-saves-YYYYMMDD.zip` to a temporary folder for the share sheet / save panel.
    public func exportSaves(for game: GameEntry) -> URL? {
        guard let supportURL = supportURL(for: game) else { return nil }
        do {
            let url = try SaveArchiveManager.exportSaves(
                titleID: game.titleKey,
                supportURL: supportURL,
                savepointsURL: savepointsURL(for: game),
                to: FileManager.default.temporaryDirectory.appendingPathComponent("metal360-save-exports", isDirectory: true)
            )
            diagnostics?.log("exported saves for \(game.gameID) -> \(url.lastPathComponent)", category: "saves")
            errorMessage = nil
            return url
        } catch {
            errorMessage = "Save export failed: \(error.localizedDescription)"
            return nil
        }
    }

    /// Restores a saves zip picked from Files / Finder into this device's folders for `game`.
    public func importSaves(from zipURL: URL, for game: GameEntry) {
        guard let supportURL = supportURL(for: game) else { return }
        let scoped = zipURL.startAccessingSecurityScopedResource()
        defer { if scoped { zipURL.stopAccessingSecurityScopedResource() } }
        do {
            let count = try SaveArchiveManager.importSaves(
                from: zipURL,
                titleID: game.titleKey,
                supportURL: supportURL,
                // macOS keeps savepoints inside <support>, so iPhone exports land there too.
                savepointsURL: savepointsURL(for: game) ?? supportURL.appendingPathComponent("savepoints", isDirectory: true)
            )
            diagnostics?.log("imported \(count) save file(s) for \(game.gameID) from \(zipURL.lastPathComponent)", category: "saves")
            refreshLibrary()
            errorMessage = nil
            statusMessage = "Restored \(count) save file\(count == 1 ? "" : "s") for \(game.displayName)."
        } catch {
            errorMessage = "Save import failed: \(error.localizedDescription)"
        }
    }

    /// iOS: zips every game's saves (`Documents/Metal360/{Support,Savepoints}`, caches skipped) into a temporary
    /// `Metal360-Saves-<stamp>.zip` for the share sheet. `nil` on macOS, whose support root is shared with other apps.
    public func exportAllSavesBackup() -> URL? {
        guard let layout = iosLayout else { return nil }
        do {
            let url = try SaveArchiveManager.exportAllSaves(
                supportRoot: layout.supportRootURL,
                savepointsRoot: layout.savepointsRootURL,
                to: FileManager.default.temporaryDirectory.appendingPathComponent("metal360-save-exports", isDirectory: true)
            )
            diagnostics?.log("exported saves backup -> \(url.lastPathComponent)", category: "saves")
            errorMessage = nil
            return url
        } catch {
            errorMessage = "Saves backup failed: \(error.localizedDescription)"
            return nil
        }
    }

    /// Restores a `Metal360-Saves-*.zip` picked in Files; only files inside the backup are replaced.
    public func restoreAllSavesBackup(from zipURL: URL) {
        guard let layout = iosLayout else { return }
        let scoped = zipURL.startAccessingSecurityScopedResource()
        defer { if scoped { zipURL.stopAccessingSecurityScopedResource() } }
        do {
            let count = try SaveArchiveManager.restoreAllSaves(
                from: zipURL, supportRoot: layout.supportRootURL, savepointsRoot: layout.savepointsRootURL)
            diagnostics?.log("restored \(count) save file(s) from \(zipURL.lastPathComponent)", category: "saves")
            refreshLibrary()
            errorMessage = nil
            statusMessage = "Restored \(count) save file\(count == 1 ? "" : "s") from \(zipURL.lastPathComponent)."
        } catch {
            errorMessage = "Saves restore failed: \(error.localizedDescription)"
        }
    }

    /// Request for the no-boot precompile sheet, or `nil` when the engine lacks the headless export
    /// (callers then fall back to "Launch & Precompile Shaders").
    public func headlessShaderPrecompileRequest(for game: GameEntry) -> ShaderPrecompileRequest? {
        guard !isGameHostPresented,
              let layout = iosLayout,
              runtimeBridge.bindShaderPrecompile(),
              let plan = try? IOSGameLaunchPlanner(layout: layout).plan(for: game, settings: settings, universalVMAvailable: true)
        else {
            return nil
        }
        let seeds = layout.bundledShaderSeedURL
        return ShaderPrecompileRequest(
            plan: plan,
            titleID: game.titleId,
            bundledSeedDirectory: FileManager.default.fileExists(atPath: seeds.path) ? seeds : nil
        )
    }
}
