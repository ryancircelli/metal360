// SPDX-License-Identifier: 0BSD

import Foundation

/// The automatic save point a title left behind when the app went to the background mid-game.
public struct QuickResumeEntry: Codable, Equatable, Sendable {
    /// Canonical title id (the `Support/<titleKey>/` folder).
    public let titleId: String
    public let gameId: String
    public let displayName: String
    public let savedAt: Date
    /// Relative to the support root, so the entry survives the app container moving between installs.
    public let savepointPath: String

    public init(titleId: String, gameId: String, displayName: String, savedAt: Date, savepointPath: String) {
        self.titleId = titleId
        self.gameId = gameId
        self.displayName = displayName
        self.savedAt = savedAt
        self.savepointPath = savepointPath
    }
}

/// Xbox-style Quick Resume: one `quick-resume.rexsp` per title in the normal save-state folder
/// (`<supportRoot>/<titleKey>/SaveStates/`), plus a small index `<supportRoot>/QuickResume.json` keyed by game id.
public struct QuickResumeStore: Sendable {
    public static let slot = "quick-resume"
    public static let indexFileName = "QuickResume.json"

    public let supportRoot: URL
    private var savepoints: SavepointStore { SavepointStore(supportRoot: supportRoot) }
    public var indexURL: URL { supportRoot.appendingPathComponent(Self.indexFileName, isDirectory: false) }

    public init(supportRoot: URL) {
        self.supportRoot = supportRoot
    }

    public func savepointURL(for entry: QuickResumeEntry) -> URL {
        supportRoot.appendingPathComponent(entry.savepointPath, isDirectory: false)
    }

    /// Entries whose save point is still on disk, newest first. Entries with a missing or empty file are pruned.
    public func entries() -> [QuickResumeEntry] {
        let index = loadIndex()
        let valid = index.filter { isValid($0.value) }
        if valid.count != index.count { saveIndex(valid) }
        return valid.values.sorted { $0.savedAt > $1.savedAt }
    }

    public func entry(gameID: String) -> QuickResumeEntry? {
        entries().first { $0.gameId == gameID }
    }

    /// The entry as a save state the normal launch path restores (`REX_KERNEL_LOAD_SAVEPOINT` / `--kernel.load_savepoint`).
    public func saveState(for entry: QuickResumeEntry) -> SaveStateEntry {
        let url = savepointURL(for: entry)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        return SaveStateEntry(
            gameID: entry.gameId, titleKey: entry.titleId, name: "Quick Resume",
            fileURL: url, sizeBytes: size, modifiedAt: entry.savedAt)
    }

    /// Runs `capture` into a hidden pending file and only then replaces the title's quick-resume save point and index
    /// entry, so a failed or interrupted capture never leaves a broken Quick Resume behind.
    public func capture(
        titleKey: String,
        gameID: String,
        displayName: String,
        now: Date = Date(),
        capture: (URL) -> Result<Void, SavepointError>
    ) -> Result<QuickResumeEntry, SavepointError> {
        let fm = FileManager.default
        let final = savepoints.url(titleKey: titleKey, slot: Self.slot)
        let pendingDir = savepoints.directory(titleKey: titleKey).appendingPathComponent(".pending", isDirectory: true)
        let pending = pendingDir.appendingPathComponent(final.lastPathComponent, isDirectory: false)
        do {
            try fm.createDirectory(at: pendingDir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: pending.path) { try fm.removeItem(at: pending) }
        } catch {
            return .failure(.io(error.localizedDescription))
        }
        if case .failure(let error) = capture(pending) {
            try? fm.removeItem(at: pending)
            return .failure(error)
        }
        do {
            if fm.fileExists(atPath: final.path) {
                _ = try fm.replaceItemAt(final, withItemAt: pending)
            } else {
                try fm.moveItem(at: pending, to: final)
            }
        } catch {
            try? fm.removeItem(at: pending)
            return .failure(.io(error.localizedDescription))
        }
        let entry = QuickResumeEntry(
            titleId: titleKey, gameId: gameID, displayName: displayName, savedAt: now,
            savepointPath: "\(titleKey)/\(SavepointStore.folderName)/\(final.lastPathComponent)")
        var index = loadIndex()
        index[gameID] = entry
        saveIndex(index)
        return .success(entry)
    }

    /// Forgets the game's Quick Resume and deletes its save point.
    public func remove(gameID: String) {
        var index = loadIndex()
        guard let entry = index.removeValue(forKey: gameID) else { return }
        if !entry.savepointPath.contains("..") { try? FileManager.default.removeItem(at: savepointURL(for: entry)) }
        saveIndex(index)
    }

    private func isValid(_ entry: QuickResumeEntry) -> Bool {
        let path = savepointURL(for: entry).path
        guard !entry.savepointPath.isEmpty, !entry.savepointPath.contains(".."),
              let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value
        else { return false }
        return size > 0
    }

    private func loadIndex() -> [String: QuickResumeEntry] {
        guard let data = try? Data(contentsOf: indexURL) else { return [:] }
        return (try? Self.decoder.decode([String: QuickResumeEntry].self, from: data)) ?? [:]
    }

    private func saveIndex(_ index: [String: QuickResumeEntry]) {
        if index.isEmpty {
            try? FileManager.default.removeItem(at: indexURL)
            return
        }
        try? FileManager.default.createDirectory(at: supportRoot, withIntermediateDirectories: true)
        try? Self.encoder.encode(index).write(to: indexURL, options: .atomic)
    }

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .prettyPrinted]
        return e
    }

    private static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
