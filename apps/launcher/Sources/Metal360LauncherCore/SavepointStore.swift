// SPDX-License-Identifier: 0BSD

import Foundation

/// Why a quick save or capture failed.
public enum SavepointError: Error, Equatable, LocalizedError, Sendable {
    /// The engine predates the savepoint ABI, or no title is running.
    case unavailable
    case io(String)
    case engine(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable: return "Save states are not available in this engine build."
        case .io(let message): return "Could not write save state: \(message)"
        case .engine(let message): return message
        }
    }
}

/// Per-title save states under `<supportRoot>/<titleKey>/SaveStates/<slot>.rexsp`.
public struct SavepointStore: Sendable {
    public static let folderName = "SaveStates"
    public static let quickSlot = "quick"
    public static let previousQuickSlot = "quick-prev"

    public let supportRoot: URL

    public init(supportRoot: URL) {
        self.supportRoot = supportRoot
    }

    public func directory(titleKey: String) -> URL {
        supportRoot.appendingPathComponent(titleKey, isDirectory: true)
            .appendingPathComponent(Self.folderName, isDirectory: true)
    }

    public func url(titleKey: String, slot: String) -> URL {
        directory(titleKey: titleKey).appendingPathComponent("\(slot).rexsp", isDirectory: false)
    }

    /// Rotates `quick.rexsp` to `quick-prev.rexsp`, runs `capture` into a fresh `quick.rexsp`, and restores the
    /// previous quick save if the capture fails, so a failed Quick Save never loses the old one.
    public func quickSave(
        titleKey: String,
        capture: (URL) -> Result<Void, SavepointError>
    ) -> Result<URL, SavepointError> {
        let fm = FileManager.default
        let quick = url(titleKey: titleKey, slot: Self.quickSlot)
        let previous = url(titleKey: titleKey, slot: Self.previousQuickSlot)
        let hadQuick = fm.fileExists(atPath: quick.path)
        do {
            try fm.createDirectory(at: directory(titleKey: titleKey), withIntermediateDirectories: true)
            if hadQuick {
                if fm.fileExists(atPath: previous.path) { try fm.removeItem(at: previous) }
                try fm.moveItem(at: quick, to: previous)
            }
        } catch {
            return .failure(.io(error.localizedDescription))
        }
        switch capture(quick) {
        case .success:
            return .success(quick)
        case .failure(let error):
            try? fm.removeItem(at: quick)
            if hadQuick { try? fm.moveItem(at: previous, to: quick) }
            return .failure(error)
        }
    }

    /// Every `.rexsp` for the title, newest first.
    public func list(gameID: String, titleKey: String) -> [SaveStateEntry] {
        LauncherLibraryScanner().scanSaveStates(
            gameID: gameID, titleKey: titleKey, savepointsDirectory: directory(titleKey: titleKey))
    }

    public func delete(_ entry: SaveStateEntry) throws {
        try FileManager.default.removeItem(at: entry.fileURL)
    }
}
