// SPDX-License-Identifier: 0BSD

import Foundation

/// Parsed header + TOC summary from an `.m360` single-file game container.
///
/// Read via positional `FileHandle` seek+read (64-byte header + JSON TOC only; <2 ms even on 15+ GB archives).
public struct M360ArchiveMetadata: Equatable, Hashable, Codable, Sendable {
    public struct CoverSlice: Equatable, Hashable, Codable, Sendable {
        public let path: String
        public let offset: UInt64
        public let size: UInt64

        public init(path: String, offset: UInt64, size: UInt64) {
            self.path = path
            self.offset = offset
            self.size = size
        }
    }

    public let version: Int
    public let gameID: String
    public let titleID: String
    public let displayName: String
    public let discCount: Int
    public let dlcCount: Int
    public let mounts: [String]
    public let updateLabel: String?
    public let totalSize: UInt64
    public let payloadAlign: UInt32
    public let entryCount: Int
    public let cover: CoverSlice?

    public init(
        version: Int = 1,
        gameID: String,
        titleID: String,
        displayName: String,
        discCount: Int = 1,
        dlcCount: Int = 0,
        mounts: [String] = ["game"],
        updateLabel: String? = nil,
        totalSize: UInt64,
        payloadAlign: UInt32 = 4096,
        entryCount: Int = 0,
        cover: CoverSlice? = nil
    ) {
        self.version = version
        self.gameID = gameID
        self.titleID = titleID
        self.displayName = displayName
        self.discCount = discCount
        self.dlcCount = dlcCount
        self.mounts = mounts
        self.updateLabel = updateLabel
        self.totalSize = totalSize
        self.payloadAlign = payloadAlign
        self.entryCount = entryCount
        self.cover = cover
    }

    public var hasUpdateMount: Bool {
        mounts.contains { $0.lowercased() == "update" }
    }

    public var hasContentMount: Bool {
        mounts.contains { $0.lowercased() == "content" }
    }

    /// Compact human-readable badge for game cards, e.g. `"M360 • TU2 + 8 DLCs • 15.4 GB"`.
    public var badgeSummary: String {
        var parts: [String] = ["M360"]
        var extras: [String] = []
        if let label = updateLabel, !label.isEmpty {
            extras.append(label)
        } else if hasUpdateMount {
            extras.append("TU")
        }
        if dlcCount > 0 {
            extras.append("\(dlcCount) DLC\(dlcCount == 1 ? "" : "s")")
        }
        if discCount > 1 {
            extras.append("\(discCount) Discs")
        }
        if !extras.isEmpty {
            parts.append(extras.joined(separator: " + "))
        }
        parts.append(Self.formatByteCount(totalSize))
        return parts.joined(separator: " • ")
    }

    /// Returns `true` when this archive matches `gameID` (or optional `titleID` / known aliases like `bo2` <-> `bo2mp`).
    ///
    /// When both `titleID` and `targetTitleID` are non-empty, comparison is strictly by case-insensitive hex `titleID`.
    public func matches(gameID targetGameID: String, titleID targetTitleID: String? = nil) -> Bool {
        let normSelfTitle = titleID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let normTargetTitle = targetTitleID?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""

        if !normSelfTitle.isEmpty && !normTargetTitle.isEmpty {
            return normSelfTitle == normTargetTitle
        }

        let normTarget = targetGameID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normSelf = gameID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !normSelf.isEmpty && normSelf == normTarget {
            return true
        }
        let bo2IDs: Set<String> = ["bo2", "bo2-zombies", "bo2mp", "bo2-plain", "bo2-sp"]
        if bo2IDs.contains(normTarget),
           (bo2IDs.contains(normSelf) || normSelfTitle == "415608C3") {
            return true
        }
        return false
    }

    public static func formatByteCount(_ bytes: UInt64) -> String {
        let gb = Double(bytes) / 1_000_000_000.0
        if gb >= 1.0 {
            return String(format: "%.1f GB", gb)
        }
        let mb = Double(bytes) / 1_000_000.0
        if mb >= 1.0 {
            return String(format: "%.1f MB", mb)
        }
        let kb = Double(bytes) / 1_000.0
        if kb >= 1.0 {
            return String(format: "%.0f KB", kb)
        }
        return "\(bytes) B"
    }
}

/// Storage-inspector view of an `.m360` TOC: per-DLC sizes, embedded shader seed / prebuild files and cover art.
public struct M360ArchiveSummary: Equatable, Sendable {
    public struct Package: Equatable, Sendable {
        public let name: String
        public let size: UInt64

        public init(name: String, size: UInt64) {
            self.name = name
            self.size = size
        }
    }

    public let totalSize: UInt64
    public let discCount: Int
    /// TOC `update_label` (e.g. `"TU2"`), `"TU"` when only an `update` mount exists, else `nil`.
    public let updateLabel: String?
    /// TOC `dlc_count` (authoritative), falling back to the number of `content` packages.
    public let dlcCount: Int
    /// `content` packages (Xbox 360 `<profile>/<TID>/<type>/<package>/…` folders), largest first.
    public let dlcs: [Package]
    public let shaderSeedFileCount: Int
    public let shaderSeedBytes: UInt64
    public let shaderPrebuildFileCount: Int
    public let shaderPrebuildBytes: UInt64
    public let hasCover: Bool

    public var hasShaderSeed: Bool { shaderSeedFileCount > 0 }
    public var hasShaderPrebuild: Bool { shaderPrebuildFileCount > 0 }

    /// e.g. `"16.4 GB • TU2 • 8 DLCs • Shader Seed Embedded"`.
    public var summaryLine: String {
        var parts = [M360ArchiveMetadata.formatByteCount(totalSize)]
        if let updateLabel { parts.append(updateLabel) }
        if dlcCount > 0 { parts.append("\(dlcCount) DLC\(dlcCount == 1 ? "" : "s")") }
        if discCount > 1 { parts.append("\(discCount) Discs") }
        if hasShaderSeed { parts.append("Shader Seed Embedded") }
        if hasShaderPrebuild { parts.append("Shader Prebuild Embedded") }
        return parts.joined(separator: " • ")
    }
}

/// Errors thrown while validating an `.m360` header and TOC.
public enum M360ReaderError: Error, Equatable, LocalizedError, Sendable {
    case unreadable(String)
    case tooSmall(UInt64)
    case invalidMagic
    case unsupportedVersion(UInt16)
    case unsupportedFlags(UInt16)
    case invalidAlignment(UInt32)
    case truncated(expected: UInt64, actual: UInt64)
    case invalidTocBounds
    case crcMismatch(expected: UInt32, actual: UInt32)
    case invalidTocJSON(String)
    /// The archive uses a format version or codec newer than this build understands.
    case requiresNewerVersion(version: Int, codec: String)

    public var errorDescription: String? {
        switch self {
        case .unreadable(let msg): return "Cannot read .m360 archive: \(msg)"
        case .tooSmall(let actual): return ".m360 archive is too small (\(actual) bytes)."
        case .invalidMagic: return "File does not start with M360 header magic."
        case .unsupportedVersion(let v): return "Unsupported .m360 format version \(v)."
        case .unsupportedFlags(let f): return "Unsupported .m360 header flags 0x\(String(f, radix: 16))."
        case .invalidAlignment(let a): return "Invalid .m360 payload alignment \(a)."
        case .truncated(let expected, let actual):
            return ".m360 archive is incomplete (\(M360ArchiveMetadata.formatByteCount(actual)) of \(M360ArchiveMetadata.formatByteCount(expected)) downloaded)."
        case .invalidTocBounds: return ".m360 TOC offset/size lies outside the archive."
        case .crcMismatch(let exp, let act):
            return ".m360 TOC CRC32 mismatch (expected 0x\(String(exp, radix: 16)), got 0x\(String(act, radix: 16)))."
        case .invalidTocJSON(let msg): return "Invalid .m360 TOC JSON: \(msg)"
        case .requiresNewerVersion(let version, let codec):
            return "This .m360 archive (version \(version) / codec '\(codec)') requires a newer version of Metal360"
        }
    }
}

/// Fast, zero-extraction `.m360` header + TOC reader using `FileHandle` seek+read.
public enum M360HeaderReader {
    public static let headerSize: UInt64 = 64
    public static let maxTocSize: UInt64 = 64 * 1024 * 1024
    /// Safety cap for reading embedded `meta/` artwork files (8 MiB).
    public static let maxMetaFileSize: UInt64 = 8 * 1024 * 1024
    /// Version every writer emits (even with no compressed entries); the reader still accepts legacy v1.
    public static let supportedVersion: UInt16 = 2
    public static let supportedVersions: Set<UInt16> = [1, 2]
    static let codecs: Set<String> = ["none", "lz4", "lzfse", "zlib"]

    private struct RawTOC: Decodable {
        struct RawEntry: Decodable {
            let mount: String
            let path: String
            let offset: UInt64
            let size: UInt64
            let compression: String?
            let stored_size: UInt64?
            /// Optional IEEE CRC32 of the logical (decoded) bytes; absent in older archives.
            let crc32: UInt32?

            var isCompressed: Bool { (compression ?? "none") != "none" }
            /// On-disk bytes at `offset` (v2 compressed entries store fewer bytes than `size`).
            var storedSize: UInt64 { isCompressed ? (stored_size ?? 0) : size }
        }

        let version: Int
        let game_id: String?
        let title_id: String?
        let display_name: String?
        let disc_count: Int?
        let mounts: [String]?
        let dlc_count: Int?
        let update_label: String?
        let entries: [RawEntry]
    }

    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    /// IEEE CRC32. Pass the previous result as `seed` to continue over the next chunk (`crc32(a + b) == crc32(b, seed: crc32(a))`).
    public static func crc32(_ data: Data, seed: UInt32 = 0) -> UInt32 {
        var crc = ~seed
        crc32Table.withUnsafeBufferPointer { table in
            data.withUnsafeBytes { bytes in
                for byte in bytes { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
            }
        }
        return ~crc
    }

    /// Reads and validates the 64-byte header + JSON TOC of `url` without scanning payload bytes.
    public static func readMetadata(at url: URL) throws -> M360ArchiveMetadata {
        let parsed = try readValidatedTOC(at: url)
        let rawTOC = parsed.toc

        var cover: M360ArchiveMetadata.CoverSlice?
        var iconFallback: M360ArchiveMetadata.CoverSlice?
        for entry in rawTOC.entries {
            if entry.mount.lowercased() == "meta", entry.size > 0, !entry.isCompressed {
                let lowerName = (entry.path as NSString).lastPathComponent.lowercased()
                if cover == nil, lowerName.hasPrefix("cover.") {
                    cover = M360ArchiveMetadata.CoverSlice(path: entry.path, offset: entry.offset, size: entry.size)
                } else if iconFallback == nil, lowerName.hasPrefix("icon.") {
                    iconFallback = M360ArchiveMetadata.CoverSlice(path: entry.path, offset: entry.offset, size: entry.size)
                }
            }
        }

        return M360ArchiveMetadata(
            version: rawTOC.version,
            gameID: rawTOC.game_id ?? "",
            titleID: (rawTOC.title_id ?? "").uppercased(),
            displayName: rawTOC.display_name ?? "",
            discCount: max(1, rawTOC.disc_count ?? 1),
            dlcCount: max(0, rawTOC.dlc_count ?? 0),
            mounts: rawTOC.mounts ?? [],
            updateLabel: rawTOC.update_label,
            totalSize: parsed.totalSize,
            payloadAlign: parsed.payloadAlign,
            entryCount: rawTOC.entries.count,
            cover: cover ?? iconFallback
        )
    }

    /// Reads the validated TOC (no payload bytes) and tallies DLC packages, shader seed / prebuild files and cover art.
    public static func readSummary(at url: URL) throws -> M360ArchiveSummary {
        let parsed = try readValidatedTOC(at: url)
        let toc = parsed.toc
        var packageSizes: [String: UInt64] = [:]
        var seedCount = 0, prebuildCount = 0
        var seedBytes: UInt64 = 0, prebuildBytes: UInt64 = 0
        var hasCover = false
        for entry in toc.entries {
            let mount = entry.mount.lowercased()
            let parts = entry.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            if mount == "content", parts.count > 1 {
                // Xbox 360 layout `<profile>/<TID>/<content type>/<package>/<file>`; flat packs use the top folder.
                let name = parts.count >= 5 ? parts[3] : parts[0]
                packageSizes[name, default: 0] &+= entry.size
            } else if mount == "meta" {
                let lower = parts.joined(separator: "/").lowercased()
                if lower.hasPrefix("shader_seed/") {
                    seedCount += 1
                    seedBytes &+= entry.size
                } else if lower.hasPrefix("shader_prebuild/") {
                    prebuildCount += 1
                    prebuildBytes &+= entry.size
                } else if parts.count == 1, entry.size > 0, !entry.isCompressed,
                          lower.hasPrefix("cover.") || lower.hasPrefix("icon.") {
                    hasCover = true
                }
            }
        }
        let packages = packageSizes
            .map { M360ArchiveSummary.Package(name: $0.key, size: $0.value) }
            .sorted { $0.size != $1.size ? $0.size > $1.size : $0.name < $1.name }
        let mounts = (toc.mounts ?? []).map { $0.lowercased() }
        let label = toc.update_label?.trimmingCharacters(in: .whitespacesAndNewlines)
        return M360ArchiveSummary(
            totalSize: parsed.totalSize,
            discCount: max(1, toc.disc_count ?? 1),
            updateLabel: (label?.isEmpty == false) ? label : (mounts.contains("update") ? "TU" : nil),
            dlcCount: toc.dlc_count ?? packages.count,
            dlcs: packages,
            shaderSeedFileCount: seedCount,
            shaderSeedBytes: seedBytes,
            shaderPrebuildFileCount: prebuildCount,
            shaderPrebuildBytes: prebuildBytes,
            hasCover: hasCover
        )
    }

    /// Reads an embedded file from the `"meta"` mount of an `.m360` archive (e.g. `"cover.png"` or `"icon.png"`).
    ///
    /// Performs only positional seek+read on the header, JSON TOC, and target slice (<2 ms even on 15+ GB archives),
    /// capped at `maxMetaFileSize` (8 MiB).
    public static func readMetaFile(named fileName: String, at url: URL) -> Data? {
        let trimmed = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let parsed = try? readValidatedTOC(at: url)
        else {
            return nil
        }
        let targetLower = trimmed.lowercased()
        guard let entry = parsed.toc.entries.first(where: { entry in
            guard entry.mount.lowercased() == "meta",
                  !entry.isCompressed,
                  entry.size > 0,
                  entry.size <= maxMetaFileSize
            else {
                return false
            }
            let entryPath = entry.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            let baseName = (entryPath as NSString).lastPathComponent
            return entryPath == targetLower || baseName == targetLower
        }) else {
            return nil
        }

        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: entry.offset)
            let data = try handle.read(upToCount: Int(entry.size))
            return data?.count == Int(entry.size) ? data : nil
        } catch {
            return nil
        }
    }

    /// File slice of an uncompressed entry (case-insensitive match), or `nil` if missing, compressed or unreadable.
    public static func uncompressedEntry(mount: String, path: String, at url: URL) -> (offset: UInt64, size: UInt64)? {
        guard let toc = try? readValidatedTOC(at: url).toc,
              let entry = toc.entries.first(where: {
                  $0.mount.lowercased() == mount.lowercased() && $0.path.lowercased() == path.lowercased()
              }),
              !entry.isCompressed
        else { return nil }
        return (entry.offset, entry.size)
    }

    /// Reads the embedded `meta/cover.*` (or `meta/icon.*`) image bytes if present in the `.m360` archive.
    public static func readCoverData(at url: URL, metadata: M360ArchiveMetadata? = nil) -> Data? {
        guard let meta = (try? metadata ?? readMetadata(at: url)),
              let cover = meta.cover,
              cover.size > 0,
              cover.size <= maxMetaFileSize,
              let handle = try? FileHandle(forReadingFrom: url)
        else {
            return nil
        }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: cover.offset)
            let data = try handle.read(upToCount: Int(cover.size))
            return data?.count == Int(cover.size) ? data : nil
        } catch {
            return nil
        }
    }

    private struct ValidatedTOC {
        let toc: RawTOC
        let totalSize: UInt64
        let payloadAlign: UInt32
    }

    private static func readValidatedTOC(at url: URL) throws -> ValidatedTOC {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw M360ReaderError.unreadable(error.localizedDescription)
        }
        defer { try? handle.close() }

        let actualSize: UInt64
        do {
            actualSize = try handle.seekToEnd()
        } catch {
            throw M360ReaderError.unreadable(error.localizedDescription)
        }
        guard actualSize >= headerSize else {
            throw M360ReaderError.tooSmall(actualSize)
        }

        do {
            try handle.seek(toOffset: 0)
        } catch {
            throw M360ReaderError.unreadable(error.localizedDescription)
        }
        guard let headerData = try? handle.read(upToCount: Int(headerSize)),
              headerData.count == Int(headerSize)
        else {
            throw M360ReaderError.unreadable("short read on 64-byte header")
        }

        guard headerData[0] == 0x4D, headerData[1] == 0x33, headerData[2] == 0x36, headerData[3] == 0x30 else {
            throw M360ReaderError.invalidMagic
        }
        let version = loadLE16(headerData, at: 4)
        let flags = loadLE16(headerData, at: 6)
        guard version <= supportedVersion else {
            throw M360ReaderError.requiresNewerVersion(version: Int(version), codec: "unknown")
        }
        guard supportedVersions.contains(version) else {
            throw M360ReaderError.unsupportedVersion(version)
        }
        guard flags == 0 else {
            throw M360ReaderError.unsupportedFlags(flags)
        }

        let tocOffset = loadLE64(headerData, at: 8)
        let tocSize = loadLE64(headerData, at: 16)
        let tocCRC32 = loadLE32(headerData, at: 24)
        let payloadAlign = loadLE32(headerData, at: 28)
        let totalSize = loadLE64(headerData, at: 32)

        guard payloadAlign > 0 && (payloadAlign & (payloadAlign - 1)) == 0 else {
            throw M360ReaderError.invalidAlignment(payloadAlign)
        }
        // Reject truncated downloads (actualSize < totalSize); tolerate trailing bytes left by an
        // interrupted crash-safe tail-append merge prior to header swap.
        guard actualSize >= totalSize else {
            throw M360ReaderError.truncated(expected: totalSize, actual: actualSize)
        }
        guard tocOffset >= headerSize,
              tocSize > 0,
              tocSize <= maxTocSize,
              tocOffset <= totalSize,
              tocSize <= totalSize - tocOffset,
              tocOffset + tocSize == totalSize
        else {
            throw M360ReaderError.invalidTocBounds
        }

        do {
            try handle.seek(toOffset: tocOffset)
        } catch {
            throw M360ReaderError.unreadable(error.localizedDescription)
        }
        guard let tocData = try? handle.read(upToCount: Int(tocSize)),
              UInt64(tocData.count) == tocSize
        else {
            throw M360ReaderError.unreadable("short read on TOC")
        }

        let actualCRC = crc32(tocData)
        guard actualCRC == tocCRC32 else {
            throw M360ReaderError.crcMismatch(expected: tocCRC32, actual: actualCRC)
        }

        let rawTOC: RawTOC
        do {
            rawTOC = try JSONDecoder().decode(RawTOC.self, from: tocData)
        } catch {
            throw M360ReaderError.invalidTocJSON(error.localizedDescription)
        }
        guard rawTOC.version == Int(version) else {
            throw M360ReaderError.unsupportedVersion(UInt16(clamping: rawTOC.version))
        }

        for entry in rawTOC.entries {
            let codec = entry.compression ?? "none"
            guard codecs.contains(codec) else {
                throw M360ReaderError.requiresNewerVersion(version: Int(version), codec: codec)
            }
            if entry.isCompressed {
                guard version >= 2, entry.stored_size != nil else {
                    throw M360ReaderError.invalidTocJSON("\(entry.mount)/\(entry.path): compressed entry needs v2 and stored_size")
                }
            } else if let stored = entry.stored_size, stored != entry.size {
                throw M360ReaderError.invalidTocJSON("\(entry.mount)/\(entry.path): stored_size differs from size")
            }
            guard entry.offset <= tocOffset, entry.storedSize <= tocOffset - entry.offset else {
                throw M360ReaderError.invalidTocBounds
            }
        }

        return ValidatedTOC(toc: rawTOC, totalSize: totalSize, payloadAlign: payloadAlign)
    }

    private static func loadLE16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func loadLE32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func loadLE64(_ data: Data, at offset: Int) -> UInt64 {
        UInt64(loadLE32(data, at: offset)) | (UInt64(loadLE32(data, at: offset + 4)) << 32)
    }
}

/// Errors thrown while performing an in-place tail-append `.m360` merge.
public enum M360MergeError: Error, Equatable, LocalizedError, Sendable {
    case sameFile
    case ioFailed(String)

    public var errorDescription: String? {
        switch self {
        case .sameFile:
            return "Cannot merge an .m360 archive into itself."
        case .ioFailed(let detail):
            return "Failed to merge .m360 archive: \(detail)"
        }
    }
}

/// Crash-safe tail-append in-place merger for `.m360` archives (zero recopy of base payload).
///
/// Protocol:
/// 1. Read and validate both base and add-on headers + TOCs.
/// 2. Seek past base's `total_size` (aligned to `payload_align`), leaving base payload + old TOC untouched.
/// 3. Stream-append only add-on payload slices (4 MiB chunks, 4096-byte aligned) and write merged JSON TOC.
/// 4. `synchronize()` (`fsync`), then atomically overwrite the 64-byte header at offset `0` and `synchronize()`.
public enum M360ArchiveMerger {
    private static let chunkSize = 4 * 1024 * 1024

    private struct FullEntry: Codable {
        var mount: String
        var path: String
        var offset: UInt64
        var size: UInt64
        var disc: Int?
        var compression: String?
        var stored_size: UInt64?
        var block_size: Int?
        var crc32: UInt32?

        /// Bytes occupied at `offset` (compressed entries store fewer than `size`).
        var storedBytes: UInt64 { (compression ?? "none") == "none" ? size : (stored_size ?? size) }
    }

    private struct FullTOC: Codable {
        var version: Int
        var game_id: String
        var title_id: String
        var display_name: String
        var disc_count: Int
        var mounts: [String]
        var dlc_count: Int
        var update_label: String?
        var entries: [FullEntry]
    }

    /// Merges `addonURL` (DLC / Title Update `.m360`) into `baseURL` in-place via crash-safe tail-append.
    @discardableResult
    public static func merge(addonURL: URL, into baseURL: URL) throws -> M360ArchiveMetadata {
        if baseURL.standardizedFileURL == addonURL.standardizedFileURL {
            throw M360MergeError.sameFile
        }

        // Validate both archives first (throws M360ReaderError if truncated/corrupt).
        let baseMeta = try M360HeaderReader.readMetadata(at: baseURL)
        _ = try M360HeaderReader.readMetadata(at: addonURL)

        let baseTOC = try readFullTOC(at: baseURL)
        let addonTOC = try readFullTOC(at: addonURL)
        let align = UInt64(max(baseMeta.payloadAlign, 4096))

        let outHandle: FileHandle
        let srcHandle: FileHandle
        do {
            outHandle = try FileHandle(forUpdating: baseURL)
            srcHandle = try FileHandle(forReadingFrom: addonURL)
        } catch {
            throw M360MergeError.ioFailed(error.localizedDescription)
        }
        defer {
            try? outHandle.close()
            try? srcHandle.close()
        }

        do {
            let eof = max(try outHandle.seekToEnd(), baseMeta.totalSize)
            var cursor = alignUp(eof, to: align)
            try pad(handle: outHandle, from: eof, to: cursor)

            var mergedEntries = baseTOC.entries
            var indexByKey: [String: Int] = [:]
            for (idx, entry) in mergedEntries.enumerated() {
                indexByKey["\(entry.mount.lowercased())::\(entry.path.lowercased())"] = idx
            }

            var mountsOrder = baseTOC.mounts
            for m in addonTOC.mounts where !mountsOrder.contains(where: { $0.lowercased() == m.lowercased() }) {
                mountsOrder.append(m)
            }

            for entry in addonTOC.entries {
                var newOffset: UInt64 = 0
                if entry.size > 0 {
                    let aligned = alignUp(cursor, to: align)
                    try pad(handle: outHandle, from: cursor, to: aligned)
                    cursor = aligned
                    newOffset = cursor

                    try srcHandle.seek(toOffset: entry.offset)
                    var remaining = entry.storedBytes // compressed entries are copied verbatim, block tables included
                    while remaining > 0 {
                        let toRead = Int(min(UInt64(chunkSize), remaining))
                        guard let chunk = try srcHandle.read(upToCount: toRead), !chunk.isEmpty else {
                            throw M360MergeError.ioFailed("unexpected EOF reading \(entry.mount):\(entry.path)")
                        }
                        try outHandle.write(contentsOf: chunk)
                        cursor += UInt64(chunk.count)
                        remaining -= UInt64(chunk.count)
                    }
                }

                let updated = FullEntry(
                    mount: entry.mount,
                    path: entry.path,
                    offset: newOffset,
                    size: entry.size,
                    disc: entry.disc,
                    compression: entry.compression,
                    stored_size: entry.stored_size,
                    block_size: entry.block_size,
                    crc32: entry.crc32
                )
                let key = "\(entry.mount.lowercased())::\(entry.path.lowercased())"
                if let existingIdx = indexByKey[key] {
                    mergedEntries[existingIdx] = updated
                } else {
                    indexByKey[key] = mergedEntries.count
                    mergedEntries.append(updated)
                }
                if !mountsOrder.contains(where: { $0.lowercased() == entry.mount.lowercased() }) {
                    mountsOrder.append(entry.mount)
                }
            }

            let newTocOffset = alignUp(cursor, to: align)
            try pad(handle: outHandle, from: cursor, to: newTocOffset)
            cursor = newTocOffset

            let dlcCount = countDLCPackages(entries: mergedEntries)
            var discCount = max(baseTOC.disc_count, addonTOC.disc_count)
            if mountsOrder.contains(where: { $0.lowercased() == "disc2" }) { discCount = max(discCount, 2) }
            if mountsOrder.contains(where: { $0.lowercased() == "disc3" }) { discCount = max(discCount, 3) }

            let mergedUpdateLabel: String? = {
                if let a = addonTOC.update_label, !a.isEmpty { return a }
                return baseTOC.update_label
            }()

            let mergedTOC = FullTOC(
                version: Int(M360HeaderReader.supportedVersion),
                game_id: baseTOC.game_id.isEmpty ? addonTOC.game_id : baseTOC.game_id,
                title_id: baseTOC.title_id.isEmpty ? addonTOC.title_id : baseTOC.title_id,
                display_name: baseTOC.display_name.isEmpty ? addonTOC.display_name : baseTOC.display_name,
                disc_count: discCount,
                mounts: mountsOrder,
                dlc_count: dlcCount,
                update_label: mergedUpdateLabel,
                entries: mergedEntries
            )

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            let tocBytes = try encoder.encode(mergedTOC)
            let newTocSize = UInt64(tocBytes.count)
            let newTocCRC = M360HeaderReader.crc32(tocBytes)

            try outHandle.write(contentsOf: tocBytes)
            let newTotalSize = newTocOffset + newTocSize
            try outHandle.synchronize()

            // Atomic commit point: overwrite the 64-byte header at offset 0.
            let headerBytes = buildHeader(
                tocOffset: newTocOffset,
                tocSize: newTocSize,
                tocCRC32: newTocCRC,
                payloadAlign: UInt32(align),
                totalSize: newTotalSize
            )
            try outHandle.seek(toOffset: 0)
            try outHandle.write(contentsOf: headerBytes)
            try outHandle.synchronize()
        } catch let error as M360MergeError {
            throw error
        } catch let error as M360ReaderError {
            throw error
        } catch {
            throw M360MergeError.ioFailed(error.localizedDescription)
        }

        return try M360HeaderReader.readMetadata(at: baseURL)
    }

    private static func readFullTOC(at url: URL) throws -> FullTOC {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: 0)
        guard let header = try handle.read(upToCount: Int(M360HeaderReader.headerSize)),
              header.count == Int(M360HeaderReader.headerSize)
        else {
            throw M360ReaderError.unreadable("short header read")
        }
        let tocOffset = loadLE64(header, at: 8)
        let tocSize = loadLE64(header, at: 16)
        try handle.seek(toOffset: tocOffset)
        guard let tocData = try handle.read(upToCount: Int(tocSize)),
              UInt64(tocData.count) == tocSize
        else {
            throw M360ReaderError.unreadable("short TOC read")
        }
        return try JSONDecoder().decode(FullTOC.self, from: tocData)
    }

    private static func alignUp(_ value: UInt64, to align: UInt64) -> UInt64 {
        ((value + align - 1) / align) * align
    }

    private static func pad(handle: FileHandle, from current: UInt64, to target: UInt64) throws {
        guard target > current else { return }
        var remaining = target - current
        let zeroBlock = Data(count: Int(min(remaining, 65536)))
        while remaining > 0 {
            let step = Int(min(remaining, UInt64(zeroBlock.count)))
            if step == zeroBlock.count {
                try handle.write(contentsOf: zeroBlock)
            } else {
                try handle.write(contentsOf: zeroBlock.prefix(step))
            }
            remaining -= UInt64(step)
        }
    }

    private static func countDLCPackages(entries: [FullEntry]) -> Int {
        var packages = Set<String>()
        for e in entries where e.mount.lowercased() == "content" {
            let parts = e.path.split(separator: "/")
            if parts.count >= 5 && parts[2].uppercased() == "00000002" {
                packages.insert("\(parts[0].uppercased())/\(parts[1].uppercased())/\(parts[3].uppercased())")
            }
        }
        return packages.count
    }

    private static func buildHeader(
        tocOffset: UInt64,
        tocSize: UInt64,
        tocCRC32: UInt32,
        payloadAlign: UInt32,
        totalSize: UInt64
    ) -> Data {
        var data = Data(count: Int(M360HeaderReader.headerSize))
        data[0] = 0x4D // 'M'
        data[1] = 0x33 // '3'
        data[2] = 0x36 // '6'
        data[3] = 0x30 // '0'
        storeLE16(&data, at: 4, value: M360HeaderReader.supportedVersion)
        storeLE16(&data, at: 6, value: 0)
        storeLE64(&data, at: 8, value: tocOffset)
        storeLE64(&data, at: 16, value: tocSize)
        storeLE32(&data, at: 24, value: tocCRC32)
        storeLE32(&data, at: 28, value: payloadAlign)
        storeLE64(&data, at: 32, value: totalSize)
        return data
    }

    private static func loadLE64(_ data: Data, at offset: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 {
            v |= UInt64(data[offset + i]) << UInt64(i * 8)
        }
        return v
    }

    private static func storeLE16(_ data: inout Data, at offset: Int, value: UInt16) {
        data[offset] = UInt8(value & 0xFF)
        data[offset + 1] = UInt8((value >> 8) & 0xFF)
    }

    private static func storeLE32(_ data: inout Data, at offset: Int, value: UInt32) {
        for i in 0..<4 {
            data[offset + i] = UInt8((value >> UInt32(i * 8)) & 0xFF)
        }
    }

    private static func storeLE64(_ data: inout Data, at offset: Int, value: UInt64) {
        for i in 0..<8 {
            data[offset + i] = UInt8((value >> UInt64(i * 8)) & 0xFF)
        }
    }
}
