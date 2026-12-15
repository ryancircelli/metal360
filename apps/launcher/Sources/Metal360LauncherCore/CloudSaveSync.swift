// SPDX-License-Identifier: 0BSD

import CryptoKit
import Foundation

/// What one sync pass did. `error` is the first failure; other files still sync.
public struct CloudSaveSyncReport: Equatable, Sendable {
    public var uploaded = 0
    public var downloaded = 0
    public var conflictsBackedUp = 0
    public var skipped = 0
    public var timestamp = Date()
    public var error: String?
    public init() {}
}

/// Opt-in two-way save sync between a title's local support folder and iCloud Drive
/// (`<container>/Documents/Metal360/Saves/<TITLE_ID>/`). Never deletes a save: when both sides differ the newer
/// file wins and the overwritten copy is kept in `.sync-conflicts/` (last 5 per file) on the side it was lost from.
public struct CloudSaveSync: Sendable {
    public static let enabledKey = "cloudSaveSyncEnabled"
    public static let conflictsFolder = ".sync-conflicts"
    public static let keptBackups = 5
    /// Same mtime within this window with different bytes is left alone (clock skew between devices).
    public static let mtimeSkew: TimeInterval = 2

    /// Opt-in; off by default.
    public static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    public static let customSyncRootBookmarkKey = "cloudSaveSyncCustomRootBookmark"

    /// Bookmark of a folder the user picked to sync into instead of the app's iCloud container. Lets sideloaded
    /// builds without the iCloud entitlement sync through any Files location (an iCloud Drive folder included).
    public static var customSyncRootBookmark: Data? {
        get { UserDefaults.standard.data(forKey: customSyncRootBookmarkKey) }
        set { UserDefaults.standard.set(newValue, forKey: customSyncRootBookmarkKey) }
    }

    /// Remembers `url` (from a folder picker, while its security scope is open) as the sync folder; `nil` clears it.
    public static func setCustomSyncRoot(_ url: URL?) throws {
        customSyncRootBookmark = try url?.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// False in builds signed without the iCloud entitlement and when the user is signed out of iCloud. Cheap; safe on the main thread.
    public static var iCloudAvailable: Bool { FileManager.default.ubiquityIdentityToken != nil }

    /// `nil` when iCloud Drive is unavailable. Can block: call off the main thread.
    public static func iCloudSavesRoot() -> URL? {
        guard iCloudAvailable else { return nil }
        return FileManager.default.url(forUbiquityContainerIdentifier: nil)?
            .appendingPathComponent("Documents/Metal360/Saves", isDirectory: true)
    }

    /// Runs `body` with the saves root: the user-picked folder when set (its security scope held open for the call),
    /// else the iCloud container. `nil` when neither is available. Can block: call off the main thread.
    public static func withSavesRoot<T>(_ body: (URL) -> T) -> T? {
        if let data = customSyncRootBookmark {
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
            else { return nil }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if stale { try? setCustomSyncRoot(url) }
            return body(url)
        }
        return iCloudSavesRoot().map(body)
    }

    /// Syncs one title when the toggle is on and a saves root is reachable; otherwise returns `nil`. Blocks.
    @discardableResult
    public static func syncIfEnabled(titleKey: String, localDirectory: URL) -> CloudSaveSyncReport? {
        guard isEnabled else { return nil }
        return withSavesRoot { CloudSaveSync(savesRoot: $0).syncTitle(titleKey, localDirectory: localDirectory) }
    }

    /// Serial queue for launch/exit syncs, so a post-exit sync and the next pre-launch sync never overlap.
    public static let queue = DispatchQueue(label: "metal360.cloud-save-sync", qos: .utility)

    /// Runs `syncIfEnabled` on `queue` and never blocks the caller. `completion` runs on a background queue with the
    /// report (nil when sync is off or unavailable), or with `timedOut == true` after `timeout` while iCloud is
    /// still busy; the sync itself keeps going in that case.
    public static func syncInBackground(
        titleKey: String,
        localDirectory: URL,
        timeout: TimeInterval = .infinity,
        completion: (@Sendable (_ report: CloudSaveSyncReport?, _ timedOut: Bool) -> Void)? = nil
    ) {
        final class Box: @unchecked Sendable { var report: CloudSaveSyncReport? }
        let box = Box()
        let group = DispatchGroup()
        group.enter()
        queue.async {
            box.report = syncIfEnabled(titleKey: titleKey, localDirectory: localDirectory)
            group.leave()
        }
        guard let completion else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let finished = timeout.isFinite ? group.wait(timeout: .now() + timeout) == .success : { group.wait(); return true }()
            completion(finished ? box.report : nil, !finished)
        }
    }

    private let savesRoot: URL
    private let coordinated: Bool

    /// `coordinated` should be true for real ubiquity URLs; tests pass a temp folder and `false`.
    public init(savesRoot: URL, coordinated: Bool = true) {
        self.savesRoot = savesRoot
        self.coordinated = coordinated
    }

    public func syncAllTitles(_ titles: [(titleKey: String, localDirectory: URL)]) -> [String: CloudSaveSyncReport] {
        var reports: [String: CloudSaveSyncReport] = [:]
        for title in titles { reports[title.titleKey] = syncTitle(title.titleKey, localDirectory: title.localDirectory) }
        return reports
    }

    public func syncTitle(_ titleKey: String, localDirectory: URL) -> CloudSaveSyncReport {
        var report = CloudSaveSyncReport()
        let remoteDirectory = savesRoot.appendingPathComponent(titleKey, isDirectory: true)
        let fm = FileManager.default
        let (local, _) = list(localDirectory, skipTopLevel: ["cache"])
        let (remote, placeholders) = list(remoteDirectory, skipTopLevel: [])
        for path in placeholders {
            // Not downloaded yet: ask iCloud for it and pick it up next sync.
            try? fm.startDownloadingUbiquitousItem(at: remoteDirectory.appendingPathComponent(path))
            report.skipped += 1
        }
        for path in Set(local.keys).union(remote.keys).subtracting(placeholders).sorted() {
            let localURL = localDirectory.appendingPathComponent(path)
            let remoteURL = remoteDirectory.appendingPathComponent(path)
            do {
                switch (local[path], remote[path]) {
                case (let l?, nil):
                    try copyAtomically(from: localURL, to: remoteURL, mtime: l)
                    report.uploaded += 1
                case (nil, let r?):
                    try copyAtomically(from: remoteURL, to: localURL, mtime: r)
                    report.downloaded += 1
                case (let l?, let r?):
                    if try sha256(localURL) == sha256(remoteURL) { continue }
                    guard abs(l.timeIntervalSince(r)) > Self.mtimeSkew else { report.skipped += 1; continue }
                    let localWins = l > r
                    let (src, dst, srcTime) = localWins ? (localURL, remoteURL, l) : (remoteURL, localURL, r)
                    try backUp(dst, relativePath: path, conflictsDirectory: (localWins ? remoteDirectory : localDirectory))
                    try copyAtomically(from: src, to: dst, mtime: srcTime)
                    report.conflictsBackedUp += 1
                    if localWins { report.uploaded += 1 } else { report.downloaded += 1 }
                case (nil, nil): break
                }
            } catch {
                report.skipped += 1
                report.error = report.error ?? "\(path): \(error.localizedDescription)"
            }
        }
        report.timestamp = Date()
        return report
    }

    // MARK: - Helpers

    private func list(_ root: URL, skipTopLevel: Set<String>) -> (files: [String: Date], placeholders: Set<String>) {
        var found: [String: Date] = [:]
        var placeholders = Set<String>()
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isRegularFileKey, .contentModificationDateKey]
        // No .skipsHiddenFiles: iCloud placeholders are hidden `.name.icloud` files.
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { return (found, placeholders) }
        let rootPath = root.resolvingSymlinksInPath().path + "/"
        for case let url as URL in walker {
            let full = url.deletingLastPathComponent().resolvingSymlinksInPath().path + "/" + url.lastPathComponent // leaf stays unresolved so symlinks are detectable
            guard full.hasPrefix(rootPath) else { continue }
            var path = String(full.dropFirst(rootPath.count))
            let parts = path.split(separator: "/").map(String.init)
            let name = parts.last ?? ""
            let values = try? url.resourceValues(forKeys: Set(keys))
            if name == Self.conflictsFolder || skipTopLevel.contains(parts.first ?? "") {
                walker.skipDescendants(); continue
            }
            if values?.isSymbolicLink == true { continue }
            guard values?.isRegularFile == true else { continue }
            if name.hasPrefix("."), name.hasSuffix(".icloud"), name.count > 8 {
                path = (parts.dropLast() + [String(name.dropFirst().dropLast(7))]).joined(separator: "/")
                placeholders.insert(path)
            } else if parts.contains(where: { $0.hasPrefix(".") }) {
                continue // hidden temp files
            } else {
                found[path] = values?.contentModificationDate ?? .distantPast
            }
        }
        return (found, placeholders)
    }

    private func sha256(_ url: URL) throws -> SHA256.Digest {
        try coordinate(url, writing: false) { SHA256.hash(data: try Data(contentsOf: $0, options: .mappedIfSafe)) }
    }

    /// Writes `source` next to `destination` as a hidden temp file, then swaps it in; keeps the source mtime.
    private func copyAtomically(from source: URL, to destination: URL, mtime: Date) throws {
        let fm = FileManager.default
        let folder = destination.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let temp = folder.appendingPathComponent(".\(destination.lastPathComponent).sync-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: temp) }
        try coordinate(source, writing: false) { try fm.copyItem(at: $0, to: temp) }
        try fm.setAttributes([.modificationDate: mtime], ofItemAtPath: temp.path)
        try coordinate(destination, writing: true) { target in
            if fm.fileExists(atPath: target.path) {
                _ = try fm.replaceItemAt(target, withItemAt: temp)
            } else {
                try fm.moveItem(at: temp, to: target)
            }
        }
    }

    /// Keeps the copy about to be overwritten as `<path>.<timestamp>.bak`, newest `keptBackups` per file.
    private func backUp(_ file: URL, relativePath: String, conflictsDirectory directory: URL) throws {
        let fm = FileManager.default
        let folder = directory.appendingPathComponent(Self.conflictsFolder, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let prefix = relativePath.replacingOccurrences(of: "/", with: "_") + "."
        let stamp = formatter.string(from: Date())
        try coordinate(file, writing: false) { try fm.copyItem(at: $0, to: folder.appendingPathComponent("\(prefix)\(stamp).bak")) }
        let backups = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasPrefix(prefix) && $0.hasSuffix(".bak") && $0.count == prefix.count + stamp.count + 4 }
            .sorted()
        for old in backups.dropLast(Self.keptBackups) { try? fm.removeItem(at: folder.appendingPathComponent(old)) }
    }

    private func coordinate<T>(_ url: URL, writing: Bool, _ body: (URL) throws -> T) throws -> T {
        guard coordinated else { return try body(url) }
        var coordinationError: NSError?
        var result: Result<T, Error>?
        let handler: (URL) -> Void = { u in result = Result { try body(u) } }
        if writing {
            NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError, byAccessor: handler)
        } else {
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError, byAccessor: handler)
        }
        if let coordinationError { throw coordinationError }
        return try result!.get()
    }
}
