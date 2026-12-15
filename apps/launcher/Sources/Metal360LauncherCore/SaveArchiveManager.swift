// SPDX-License-Identifier: 0BSD

import Compression
import Foundation

/// Cross-device save backup: packs a title's saves into `<title_id>-saves-YYYYMMDD.zip` and restores them.
///
/// Zip layout (identical on macOS and iOS, so a Mac export restores on iPhone and back):
/// ```
/// <title_id>-saves/metal360-saves.json   {"titleID": …}
/// <title_id>-saves/support/…             everything under Support/<title_id> except cache/
/// <title_id>-saves/savepoints/…          Savepoints/<id> (iOS launcher folder)
/// ```
public enum SaveArchiveManager {
    public static let manifestName = "metal360-saves.json"
    /// shortcut: archives over this size or needing zip64 are refused; saves are KB–MB, raise if titles outgrow it.
    public static let maxArchiveBytes: UInt64 = 1 << 30

    public enum ArchiveError: Error, Equatable, LocalizedError, Sendable {
        case nothingToExport
        case invalidArchive(String)
        case unsafePath(String)
        case wrongGame(expected: String, found: String)

        public var errorDescription: String? {
            switch self {
            case .nothingToExport: return "There are no saves to export yet."
            case .invalidArchive(let why): return "Not a usable saves archive: \(why)"
            case .unsafePath(let path): return "Rejected unsafe path in archive: \(path)"
            case .wrongGame(let expected, let found): return "This archive holds saves for \(found), not \(expected)."
            }
        }
    }

    private struct Manifest: Codable {
        let titleID: String
    }

    public static func exportFileName(titleID: String, date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd"
        return "\(titleID)-saves-\(formatter.string(from: date)).zip"
    }

    /// Writes the saves zip into `directory` and returns its URL (replacing an older export of the same name).
    public static func exportSaves(
        titleID rawTitleID: String,
        supportURL: URL,
        savepointsURL: URL?,
        to directory: URL,
        date: Date = Date(),
        fileManager fm: FileManager = .default
    ) throws -> URL {
        let titleID = TitleID.parse(rawTitleID) ?? rawTitleID
        let scratch = fm.temporaryDirectory.appendingPathComponent("metal360-save-export-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: scratch) }
        let staging = scratch.appendingPathComponent("\(titleID)-saves", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        var copied = 0
        func copyChildren(of source: URL, into dest: URL, skippingCache: Bool) throws {
            guard let children = try? fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
                return
            }
            for child in children where !(skippingCache && child.lastPathComponent.lowercased() == "cache") {
                try fm.createDirectory(at: dest, withIntermediateDirectories: true)
                try fm.copyItem(at: child, to: dest.appendingPathComponent(child.lastPathComponent))
                copied += 1
            }
        }
        try copyChildren(of: supportURL, into: staging.appendingPathComponent("support", isDirectory: true), skippingCache: true)
        if let savepointsURL {
            try copyChildren(of: savepointsURL, into: staging.appendingPathComponent("savepoints", isDirectory: true), skippingCache: false)
        }
        guard copied > 0 else { throw ArchiveError.nothingToExport }
        try JSONEncoder().encode(Manifest(titleID: titleID))
            .write(to: staging.appendingPathComponent(manifestName))

        return try zipDirectory(staging, to: directory.appendingPathComponent(exportFileName(titleID: titleID, date: date)), fileManager: fm)
    }

    /// Zips `source` (the folder itself becomes the archive's top folder) to `destination`, replacing it.
    private static func zipDirectory(_ source: URL, to destination: URL, fileManager fm: FileManager) throws -> URL {
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        var coordinationError: NSError?
        var copyError: Error?
        // `.forUploading` on a directory makes the system write a zip of it (Foundation, no dependencies).
        NSFileCoordinator().coordinate(readingItemAt: source, options: .forUploading, error: &coordinationError) { zipURL in
            do {
                if fm.fileExists(atPath: destination.path) {
                    try fm.removeItem(at: destination)
                }
                try fm.copyItem(at: zipURL, to: destination)
            } catch {
                copyError = error
            }
        }
        if let error = coordinationError ?? copyError {
            throw error
        }
        return destination
    }

    /// Restores a saves zip into `supportURL` / `savepointsURL`, replacing files with the same name.
    /// Every entry is validated and extracted to scratch first, so a bad archive writes nothing.
    /// Returns the number of files restored.
    @discardableResult
    public static func importSaves(
        from zipURL: URL,
        titleID rawTitleID: String,
        supportURL: URL,
        savepointsURL: URL?,
        fileManager fm: FileManager = .default
    ) throws -> Int {
        let titleID = TitleID.parse(rawTitleID) ?? rawTitleID
        let entries = try ZipReader.readEntries(at: zipURL)
        var routed: [(root: URL, relative: [String], data: Data)] = []
        for entry in entries {
            guard let parts = safeRelativeComponents(entry.path) else {
                throw ArchiveError.unsafePath(entry.path)
            }
            var comps = parts
            if let first = comps.first?.lowercased(), !["support", "savepoints", manifestName].contains(first),
               comps.count > 1, ["support", "savepoints", manifestName].contains(comps[1].lowercased()) {
                comps.removeFirst()
            }
            guard let head = comps.first?.lowercased() else { continue }
            if head == manifestName, comps.count == 1, entry.isFile {
                if let manifest = try? JSONDecoder().decode(Manifest.self, from: entry.data),
                   (TitleID.parse(manifest.titleID) ?? manifest.titleID) != titleID {
                    throw ArchiveError.wrongGame(expected: titleID, found: manifest.titleID)
                }
                continue
            }
            guard entry.isFile, comps.count > 1 else { continue }
            let relative = Array(comps.dropFirst())
            if head == "support", relative.first?.lowercased() != "cache" {
                routed.append((supportURL, relative, entry.data))
            } else if head == "savepoints", let savepointsURL {
                routed.append((savepointsURL, relative, entry.data))
            }
        }
        guard !routed.isEmpty else { throw ArchiveError.invalidArchive("no support/ or savepoints/ files") }
        let count = try install(routed, fileManager: fm)
        CloudSaveSync.syncInBackground(titleKey: titleID, localDirectory: supportURL) // push restored saves to iCloud
        return count
    }

    /// Stages every file in scratch first (so a bad entry writes nothing), then moves each into place,
    /// replacing only files with the same path.
    private static func install(_ routed: [(root: URL, relative: [String], data: Data)], fileManager fm: FileManager) throws -> Int {
        let scratch = fm.temporaryDirectory.appendingPathComponent("metal360-save-import-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: scratch) }
        var staged: [(source: URL, destination: URL)] = []
        for (index, item) in routed.enumerated() {
            let source = scratch.appendingPathComponent("\(index)")
            try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
            try item.data.write(to: source)
            let destination = item.relative.reduce(item.root) { $0.appendingPathComponent($1) }
            let rootPath = item.root.standardizedFileURL.path
            guard destination.standardizedFileURL.path.hasPrefix(rootPath + "/") else {
                throw ArchiveError.unsafePath(item.relative.joined(separator: "/"))
            }
            staged.append((source, destination))
        }
        for item in staged {
            try fm.createDirectory(at: item.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: item.destination.path) {
                try fm.removeItem(at: item.destination)
            }
            try fm.moveItem(at: item.source, to: item.destination)
        }
        return staged.count
    }

    // MARK: All-games backup

    /// `Metal360-Saves-YYYYMMDD-HHMM.zip`.
    public static func backupFileName(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return "Metal360-Saves-\(formatter.string(from: date)).zip"
    }

    /// Backs up every game's saves: `Support/` (profiles, title saves, achievements; each `<title>/cache/` skipped)
    /// and `Savepoints/` into `Metal360-Saves-<stamp>/{Support,Savepoints}/…` inside a zip written to `directory`.
    public static func exportAllSaves(
        supportRoot: URL,
        savepointsRoot: URL,
        to directory: URL,
        date: Date = Date(),
        fileManager fm: FileManager = .default
    ) throws -> URL {
        let name = backupFileName(date: date)
        let scratch = fm.temporaryDirectory.appendingPathComponent("metal360-backup-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: scratch) }
        let staging = scratch.appendingPathComponent((name as NSString).deletingPathExtension, isDirectory: true)

        var copied = 0
        func children(_ url: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        }
        func copy(_ source: URL, to dest: URL) throws {
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: dest)
            copied += 1
        }
        let supportDest = staging.appendingPathComponent("Support", isDirectory: true)
        for title in children(supportRoot) {
            guard (try? title.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                try copy(title, to: supportDest.appendingPathComponent(title.lastPathComponent))
                continue
            }
            for child in children(title) where child.lastPathComponent.lowercased() != "cache" {
                try copy(child, to: supportDest.appendingPathComponent(title.lastPathComponent).appendingPathComponent(child.lastPathComponent))
            }
        }
        for child in children(savepointsRoot) {
            try copy(child, to: staging.appendingPathComponent("Savepoints", isDirectory: true).appendingPathComponent(child.lastPathComponent))
        }
        guard copied > 0 else { throw ArchiveError.nothingToExport }
        return try zipDirectory(staging, to: directory.appendingPathComponent(name), fileManager: fm)
    }

    /// Restores an `exportAllSaves` zip into `supportRoot` / `savepointsRoot`. Only files in the archive are written
    /// (same-path files replaced, everything else left alone); `cache/` entries are ignored and any unsafe path
    /// rejects the whole archive before anything is written. Returns the number of files restored.
    @discardableResult
    public static func restoreAllSaves(
        from zipURL: URL,
        supportRoot: URL,
        savepointsRoot: URL,
        fileManager fm: FileManager = .default
    ) throws -> Int {
        let roots = ["support": supportRoot, "savepoints": savepointsRoot]
        var routed: [(root: URL, relative: [String], data: Data)] = []
        for entry in try ZipReader.readEntries(at: zipURL) {
            guard var comps = safeRelativeComponents(entry.path) else { throw ArchiveError.unsafePath(entry.path) }
            guard entry.isFile, comps.first != "__MACOSX" else { continue }
            // Drop the `Metal360-Saves-<stamp>/` top folder (absent in hand-made archives).
            if comps.count > 2, roots[comps[0].lowercased()] == nil, roots[comps[1].lowercased()] != nil {
                comps.removeFirst()
            }
            let head = comps[0].lowercased()
            guard comps.count > 1, let root = roots[head] else { continue }
            let relative = Array(comps.dropFirst())
            if head == "support", relative.count > 2, relative[1].lowercased() == "cache" { continue }
            routed.append((root, relative, entry.data))
        }
        guard !routed.isEmpty else { throw ArchiveError.invalidArchive("no Support/ or Savepoints/ files") }
        return try install(routed, fileManager: fm)
    }

    /// Splits a zip entry name into safe components; `nil` for absolute paths, drive letters or any `..` (zip-slip).
    public static func safeRelativeComponents(_ rawPath: String) -> [String]? {
        let path = rawPath.replacingOccurrences(of: "\\", with: "/")
        guard !path.hasPrefix("/"), !path.contains(":"), !path.contains("\0") else { return nil }
        var comps: [String] = []
        for comp in path.split(separator: "/", omittingEmptySubsequences: true) {
            if comp == ".." { return nil }
            if comp != "." { comps.append(String(comp)) }
        }
        return comps
    }
}

/// Minimal read-only zip reader (stored + deflate, no zip64/encryption) for save archives.
enum ZipReader {
    struct Entry {
        let path: String
        let isFile: Bool
        let data: Data
    }

    static func readEntries(at url: URL) throws -> [Entry] {
        typealias Failure = SaveArchiveManager.ArchiveError
        let size = GameStorageManager.fileSize(at: url)
        guard size <= SaveArchiveManager.maxArchiveBytes else { throw Failure.invalidArchive("archive is too large") }
        let zip = try Data(contentsOf: url)
        let bytes = [UInt8](zip)
        func u16(_ o: Int) -> Int { Int(bytes[o]) | Int(bytes[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }

        guard bytes.count >= 22 else { throw Failure.invalidArchive("too small to be a zip") }
        var eocd = -1
        for o in stride(from: bytes.count - 22, through: max(0, bytes.count - 22 - 0xFFFF), by: -1) where u32(o) == 0x0605_4B50 {
            eocd = o
            break
        }
        guard eocd >= 0 else { throw Failure.invalidArchive("missing end of central directory") }
        let count = u16(eocd + 10)
        let cdSize = u32(eocd + 12)
        let cdOffset = u32(eocd + 16)
        guard count != 0xFFFF, cdOffset != 0xFFFF_FFFF, cdOffset + cdSize <= eocd else {
            throw Failure.invalidArchive("zip64 or corrupt central directory")
        }

        var entries: [Entry] = []
        var totalUncompressed: UInt64 = 0
        var p = cdOffset
        for _ in 0..<count {
            guard p + 46 <= eocd, u32(p) == 0x0201_4B50 else { throw Failure.invalidArchive("corrupt central directory") }
            let flags = u16(p + 8)
            let method = u16(p + 10)
            let crc = UInt32(u32(p + 16))
            let compSize = u32(p + 20)
            let rawSize = u32(p + 24)
            let nameLen = u16(p + 28)
            let extraLen = u16(p + 30)
            let commentLen = u16(p + 32)
            let localOffset = u32(p + 42)
            guard p + 46 + nameLen <= eocd else { throw Failure.invalidArchive("corrupt entry name") }
            let name = String(decoding: bytes[(p + 46)..<(p + 46 + nameLen)], as: UTF8.self)
            p += 46 + nameLen + extraLen + commentLen

            if name.hasSuffix("/") {
                entries.append(Entry(path: name, isFile: false, data: Data()))
                continue
            }
            guard flags & 1 == 0 else { throw Failure.invalidArchive("encrypted entry \(name)") }
            guard compSize != 0xFFFF_FFFF, rawSize != 0xFFFF_FFFF else { throw Failure.invalidArchive("zip64 entry \(name)") }
            totalUncompressed += UInt64(rawSize)
            guard totalUncompressed <= SaveArchiveManager.maxArchiveBytes else { throw Failure.invalidArchive("expands too large") }
            guard localOffset + 30 <= cdOffset, u32(localOffset) == 0x0403_4B50 else {
                throw Failure.invalidArchive("corrupt local header for \(name)")
            }
            let start = localOffset + 30 + u16(localOffset + 26) + u16(localOffset + 28)
            guard start + compSize <= cdOffset else { throw Failure.invalidArchive("truncated data for \(name)") }
            let compressed = zip.subdata(in: start..<(start + compSize))

            let data: Data
            switch method {
            case 0:
                data = compressed
            case 8:
                data = try inflate(compressed, rawSize: rawSize, name: name)
            default:
                throw Failure.invalidArchive("unsupported compression \(method) for \(name)")
            }
            guard data.count == rawSize, M360HeaderReader.crc32(data) == crc else {
                throw Failure.invalidArchive("CRC mismatch for \(name)")
            }
            entries.append(Entry(path: name, isFile: true, data: data))
        }
        return entries
    }

    /// Raw DEFLATE (RFC 1951) via the system Compression framework (`COMPRESSION_ZLIB` is headerless deflate).
    private static func inflate(_ compressed: Data, rawSize: Int, name: String) throws -> Data {
        guard rawSize > 0 else { return Data() }
        guard !compressed.isEmpty else { throw SaveArchiveManager.ArchiveError.invalidArchive("empty data for \(name)") }
        var output = Data(count: rawSize)
        let written = output.withUnsafeMutableBytes { dst in
            compressed.withUnsafeBytes { src in
                compression_decode_buffer(
                    dst.bindMemory(to: UInt8.self).baseAddress!, rawSize,
                    src.bindMemory(to: UInt8.self).baseAddress!, compressed.count,
                    nil, COMPRESSION_ZLIB
                )
            }
        }
        guard written == rawSize else {
            throw SaveArchiveManager.ArchiveError.invalidArchive("could not inflate \(name)")
        }
        return output
    }
}
