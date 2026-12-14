// SPDX-License-Identifier: 0BSD

import Foundation

/// Bytes a title uses on this device, split the way the Storage card shows them.
public struct GameStorageBreakdown: Equatable, Sendable {
    public var archiveBytes: UInt64
    public var shaderCacheBytes: UInt64
    /// Everything under `<support>` except `cache/`, plus `Savepoints/<id>`.
    public var savesBytes: UInt64

    public init(archiveBytes: UInt64 = 0, shaderCacheBytes: UInt64 = 0, savesBytes: UInt64 = 0) {
        self.archiveBytes = archiveBytes
        self.shaderCacheBytes = shaderCacheBytes
        self.savesBytes = savesBytes
    }

    public var totalBytes: UInt64 { archiveBytes &+ shaderCacheBytes &+ savesBytes }

    public static func + (lhs: GameStorageBreakdown, rhs: GameStorageBreakdown) -> GameStorageBreakdown {
        GameStorageBreakdown(
            archiveBytes: lhs.archiveBytes &+ rhs.archiveBytes,
            shaderCacheBytes: lhs.shaderCacheBytes &+ rhs.shaderCacheBytes,
            savesBytes: lhs.savesBytes &+ rhs.savesBytes
        )
    }
}

/// Measures per-title storage and deletes local `.m360` copies without touching saves.
public enum GameStorageManager {
    public enum StorageError: Error, Equatable, LocalizedError, Sendable {
        case notALocalCopy(String)

        public var errorDescription: String? {
            switch self {
            case .notALocalCopy(let name):
                return "Refusing to delete \(name): only .m360 copies inside Metal360/Assets can be deleted here."
            }
        }
    }

    /// Recursive regular-file byte size of a directory (`0` when absent).
    public static func directorySize(at url: URL, fileManager fm: FileManager = .default) -> UInt64 {
        ShaderCacheManager.cacheSizeBytes(at: url, fileManager: fm)
    }

    public static func fileSize(at url: URL, fileManager fm: FileManager = .default) -> UInt64 {
        ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    public static func breakdown(
        archiveURL: URL?,
        supportURL: URL,
        savepointsURL: URL?,
        fileManager fm: FileManager = .default
    ) -> GameStorageBreakdown {
        let cacheBytes = directorySize(at: ShaderCacheManager.cacheDirectoryURL(supportURL: supportURL), fileManager: fm)
        let supportBytes = directorySize(at: supportURL, fileManager: fm)
        let savepointsBytes = savepointsURL.map { directorySize(at: $0, fileManager: fm) } ?? 0
        return GameStorageBreakdown(
            archiveBytes: archiveURL.map { fileSize(at: $0, fileManager: fm) } ?? 0,
            shaderCacheBytes: cacheBytes,
            savesBytes: (supportBytes > cacheBytes ? supportBytes - cacheBytes : 0) &+ savepointsBytes
        )
    }

    /// `true` when `url` is an `.m360` file inside `assetsRoot` (a local copy, never a bookmarked or bundled file).
    public static func isLocalArchiveCopy(_ url: URL, assetsRoot: URL, fileManager fm: FileManager = .default) -> Bool {
        let file = url.standardizedFileURL.resolvingSymlinksInPath()
        let root = assetsRoot.standardizedFileURL.resolvingSymlinksInPath().path
        var isDir: ObjCBool = false
        return IOSAssetResolver.isM360File(file)
            && file.path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
            && fm.fileExists(atPath: file.path, isDirectory: &isDir) && !isDir.boolValue
    }

    /// Deletes a local `.m360` copy and returns the bytes freed. Saves, savepoints and shader caches are untouched.
    @discardableResult
    public static func deleteLocalArchive(_ url: URL, assetsRoot: URL, fileManager fm: FileManager = .default) throws -> UInt64 {
        guard isLocalArchiveCopy(url, assetsRoot: assetsRoot, fileManager: fm) else {
            throw StorageError.notALocalCopy(url.lastPathComponent)
        }
        let file = url.standardizedFileURL.resolvingSymlinksInPath()
        let bytes = fileSize(at: file, fileManager: fm)
        try fm.removeItem(at: file)
        return bytes
    }

    /// Free space on the volume holding `url` (what iOS would allow for important user data).
    public static func availableCapacityBytes(at url: URL) -> UInt64? {
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let bytes = values.volumeAvailableCapacityForImportantUsage, bytes >= 0
        else {
            return nil
        }
        return UInt64(bytes)
    }
}
