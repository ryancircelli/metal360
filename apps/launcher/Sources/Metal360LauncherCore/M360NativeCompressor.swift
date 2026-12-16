// SPDX-License-Identifier: 0BSD

import Compression
import Foundation

/// Codec for `.m360` v2 entries. `.none` still writes a v2 archive, just with every entry stored plain.
///
/// `.lz4` is the default (fastest decode, so gameplay streaming costs almost no CPU), `.lzfse` is Apple's smaller
/// built-in codec, and `.zlib` stays readable and writable for archives packed with it.
public enum M360Codec: String, CaseIterable, Sendable, Equatable {
    case none
    case lz4
    case lzfse
    case zlib

    fileprivate var algorithm: compression_algorithm? {
        switch self {
        case .none: return nil
        case .lz4: return COMPRESSION_LZ4_RAW
        case .lzfse: return COMPRESSION_LZFSE
        case .zlib: return COMPRESSION_ZLIB
        }
    }
}

public struct M360CompressionProgress: Sendable, Equatable {
    /// Logical (decoded) bytes of source entries handled so far.
    public let bytesProcessed: UInt64
    /// Logical bytes of all source entries.
    public let totalBytes: UInt64
    /// `mount:path` of the entry being rewritten.
    public let currentEntry: String
    /// Source payload bytes consumed minus output bytes written so far (negative when expanding).
    public let estimatedSavedBytes: Int64

    public var fraction: Double {
        totalBytes == 0 ? 1 : min(1, Double(bytesProcessed) / Double(totalBytes))
    }
}

public struct M360CompressionResult: Sendable, Equatable {
    public let inputBytes: UInt64
    public let outputBytes: UInt64
    public let codec: M360Codec
    public let compressedEntryCount: Int
    public let entryCount: Int
    public var savedBytes: Int64 { Int64(inputBytes) - Int64(outputBytes) }
}

public enum M360CompressionError: LocalizedError, Equatable {
    case invalidArchive(String)
    case lowDisk(required: UInt64, available: UInt64)
    case invalidBlockSize(Int)
    case codecFailure(String)
    case verificationFailed(String)
    /// The archive uses a format version or codec newer than this build understands.
    case requiresNewerVersion(version: Int, codec: String)

    public var errorDescription: String? {
        let fmt = { (n: UInt64) in ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) }
        switch self {
        case .invalidArchive(let why): return "Not a valid .m360 archive: \(why)"
        case .lowDisk(let required, let available):
            return "Not enough free space: \(fmt(required)) needed, \(fmt(available)) available."
        case .invalidBlockSize(let n): return "Block size \(n) must be a power of two between 4 KiB and 16 MiB."
        case .codecFailure(let why): return "Compression failed: \(why)"
        case .verificationFailed(let why): return "The rewritten archive failed verification and was discarded: \(why)"
        case .requiresNewerVersion(let version, let codec):
            return "This .m360 archive (version \(version) / codec '\(codec)') requires a newer version of Metal360"
        }
    }
}

/// Streaming, cancel-safe rewriter for `.m360` archives (none / lz4 / lzfse / zlib, always written as v2) using Apple's `Compression`.
///
/// Wire-compatible with the Python `compress-m360`/`verify-m360` and the C++ reader (see `docs/M360-FORMAT.md`).
/// RAM stays flat: one block (default 64 KiB) at a time, however large the archive.
public enum M360NativeCompressor {
    public static let defaultBlockSize = 65536
    /// Entries below this size, every `meta` entry and every `.xex`/`.xexp` file stay uncompressed so they remain
    /// directly readable (the XEX hash that matches title-update patches is taken from the stored bytes).
    public static let minCompressSize: UInt64 = 4096

    private static let rawFlag: UInt32 = 0x8000_0000
    private static let headerSize = 64
    private static let maxTocSize: UInt64 = 64 << 20
    private static let ioChunk = 1 << 20

    /// Rewrites `url` in place with `codec`. On cancel or any error the `.compressing.tmp` file is removed and the
    /// original is left untouched.
    @discardableResult
    public static func compress(
        at url: URL,
        codec: M360Codec,
        blockSize: Int = defaultBlockSize,
        progress: (@Sendable (M360CompressionProgress) -> Void)? = nil
    ) async throws -> M360CompressionResult {
        let work = Task.detached(priority: .utility) {
            try run(url: url, codec: codec, blockSize: blockSize, progress: progress)
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    /// Synchronous core; call it from a `Task` so `Task.checkCancellation()` can observe cancellation.
    @discardableResult
    public static func run(
        url: URL,
        codec: M360Codec,
        blockSize: Int = defaultBlockSize,
        progress: (@Sendable (M360CompressionProgress) -> Void)? = nil
    ) throws -> M360CompressionResult {
        guard blockSize.nonzeroBitCount == 1, (4096...(16 << 20)).contains(blockSize) else {
            throw M360CompressionError.invalidBlockSize(blockSize)
        }
        let src = try Archive.open(url)
        let tmpURL = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".compressing.tmp")

        let required = requiredBytes(for: src, codec: codec)
        try checkSpace(required: required, available: availableBytes(near: url))

        let fm = FileManager.default
        try? fm.removeItem(at: tmpURL) // stale leftover from a crashed run
        guard fm.createFile(atPath: tmpURL.path, contents: nil) else {
            throw M360CompressionError.codecFailure("cannot create \(tmpURL.lastPathComponent)")
        }
        do {
            let result = try rewrite(src, to: tmpURL, codec: codec, blockSize: blockSize, progress: progress)
            try Task.checkCancellation()
            try verify(tmpURL)
            try Task.checkCancellation()
            src.close()
            _ = try fm.replaceItemAt(url, withItemAt: tmpURL)
            return result
        } catch {
            src.close()
            try? fm.removeItem(at: tmpURL)
            throw error
        }
    }

    /// Codec of the first compressed entry, or `.none` for a plain v1-style archive. Reads only header + TOC.
    public static func currentCodec(at url: URL) throws -> M360Codec {
        let a = try Archive.open(url)
        defer { a.close() }
        return a.entries.first { $0.codec != .none }?.codec ?? .none
    }

    // MARK: - Disk space

    /// Output upper bound: compressing never grows an archive by more than the tables, decoding grows to logical size.
    static func requiredBytes(for src: Archive, codec: M360Codec) -> UInt64 {
        let logical = src.entries.reduce(UInt64(0)) { $0 + $1.size }
        let slack = UInt64(src.entries.count) * UInt64(src.payloadAlign) + src.tocSize
        return codec == .none ? max(src.fileSize, logical + slack) : src.fileSize
    }

    static func checkSpace(required: UInt64, available: UInt64?) throws {
        if let available, available < required {
            throw M360CompressionError.lowDisk(required: required, available: available)
        }
    }

    private static func availableBytes(near url: URL) -> UInt64? {
        let dir = url.deletingLastPathComponent()
        let values = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let n = values?.volumeAvailableCapacityForImportantUsage, n > 0 { return UInt64(n) }
        return values?.volumeAvailableCapacity.map { UInt64(max(0, $0)) }
    }

    // MARK: - Rewrite

    private static func rewrite(
        _ src: Archive, to tmpURL: URL, codec: M360Codec, blockSize: Int,
        progress: (@Sendable (M360CompressionProgress) -> Void)?
    ) throws -> M360CompressionResult {
        let out = try FileHandle(forWritingTo: tmpURL)
        defer { try? out.close() }
        try out.write(contentsOf: Data(count: headerSize))

        let align = UInt64(src.payloadAlign)
        let total = src.entries.reduce(UInt64(0)) { $0 + $1.size }
        var processed: UInt64 = 0
        var consumed: UInt64 = 0 // source payload bytes read
        var lastReport = DispatchTime(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds - 1_000_000_000) // first report is immediate
        var newEntries: [[String: Any]] = []
        var compressedCount = 0
        var pos = UInt64(headerSize)
        var padding: UInt64 = 0 // alignment bytes written, excluded from the savings estimate

        func report(_ name: String, force: Bool = false) {
            guard let progress else { return }
            let now = DispatchTime.now()
            guard force || now.uptimeNanoseconds - lastReport.uptimeNanoseconds > 50_000_000 else { return }
            lastReport = now
            progress(M360CompressionProgress(
                bytesProcessed: processed, totalBytes: total, currentEntry: name,
                estimatedSavedBytes: Int64(consumed) - Int64(pos - UInt64(headerSize) - padding)))
        }

        for e in src.entries {
            try Task.checkCancellation()
            var dict = e.raw
            for k in ["compression", "stored_size", "block_size"] { dict.removeValue(forKey: k) }
            let name = "\(e.mount):\(e.path)"
            if e.size == 0 {
                dict["offset"] = 0
                dict["crc32"] = 0
                newEntries.append(dict)
                continue
            }
            var crc: UInt32 = 0 // IEEE CRC32 of the logical bytes, recorded in the TOC and checked against the source's
            func checked(_ chunk: Data) { crc = M360HeaderReader.crc32(chunk, seed: crc) }
            let start = (pos + align - 1) / align * align
            if start > pos { try out.write(contentsOf: Data(count: Int(start - pos))) }
            padding += start - pos
            pos = start
            dict["offset"] = start

            let lowerPath = e.path.lowercased()
            let keepPlain = e.mount.lowercased() == "meta" || lowerPath.hasSuffix(".xex") || lowerPath.hasSuffix(".xexp")
            let wantCompressed = codec != .none && !keepPlain && e.size >= minCompressSize
            if wantCompressed, e.codec == codec, e.blockSize == blockSize, let knownCRC = e.crc32 {
                // Same codec and block size (and a recorded checksum to carry over): copy stored bytes verbatim.
                try src.handle.seek(toOffset: e.offset)
                var left = e.stored
                while left > 0 {
                    try Task.checkCancellation()
                    let n = Int(min(UInt64(ioChunk), left))
                    try autoreleasepool { // FileHandle reads autorelease; without a pool RSS grows to the file size
                        try out.write(contentsOf: try readExactly(src.handle, n))
                    }
                    left -= UInt64(n)
                    pos += UInt64(n)
                    consumed += UInt64(n)
                    processed += e.size * UInt64(n) / e.stored
                    report(name)
                }
                dict["compression"] = codec.rawValue
                dict["stored_size"] = e.stored
                dict["block_size"] = blockSize
                dict["crc32"] = Int(knownCRC)
                compressedCount += 1
            } else if wantCompressed {
                let writer = BlockWriter(out: out, codec: codec, blockSize: blockSize, size: e.size)
                try writer.begin()
                try src.forEachChunk(of: e) { chunk, storedRead in
                    try Task.checkCancellation()
                    checked(chunk)
                    try writer.append(chunk)
                    processed += UInt64(chunk.count)
                    consumed += storedRead
                    pos = start + writer.storedSoFar
                    report(name)
                }
                let stored = try writer.finish()
                pos = start + stored
                dict["compression"] = codec.rawValue
                dict["stored_size"] = stored
                dict["block_size"] = blockSize
                try Self.requireMatching(crc, e)
                dict["crc32"] = Int(crc)
                compressedCount += 1
            } else {
                try src.forEachChunk(of: e) { chunk, storedRead in
                    try Task.checkCancellation()
                    checked(chunk)
                    try out.write(contentsOf: chunk)
                    pos += UInt64(chunk.count)
                    processed += UInt64(chunk.count)
                    consumed += storedRead
                    report(name)
                }
                try Self.requireMatching(crc, e)
                dict["crc32"] = Int(crc)
            }
            newEntries.append(dict)
        }

        // Table of contents + header (header last, like the Python writer).
        let tocOffset = (pos + align - 1) / align * align
        if tocOffset > pos { try out.write(contentsOf: Data(count: Int(tocOffset - pos))) }
        let version = M360HeaderReader.supportedVersion
        var toc = src.rawTOC
        toc["version"] = Int(version)
        toc["entries"] = newEntries
        let tocData = try JSONSerialization.data(withJSONObject: toc, options: [.withoutEscapingSlashes, .sortedKeys])
        try out.write(contentsOf: tocData)

        var header = Data()
        header.append(contentsOf: Array("M360".utf8))
        header.appendLE(version)
        header.appendLE(UInt16(0))
        header.appendLE(tocOffset)
        header.appendLE(UInt64(tocData.count))
        header.appendLE(M360HeaderReader.crc32(tocData))
        header.appendLE(src.payloadAlign)
        header.appendLE(tocOffset + UInt64(tocData.count))
        header.append(Data(count: headerSize - header.count))
        try out.seek(toOffset: 0)
        try out.write(contentsOf: header)
        try out.synchronize()

        report("", force: true)
        return M360CompressionResult(
            inputBytes: src.fileSize, outputBytes: tocOffset + UInt64(tocData.count), codec: codec,
            compressedEntryCount: compressedCount, entryCount: src.entries.count)
    }

    /// Fails when the source entry recorded a crc32 and the bytes just read do not match it (corrupt source).
    private static func requireMatching(_ computed: UInt32, _ e: Entry) throws {
        if let recorded = e.crc32, recorded != computed {
            throw M360CompressionError.invalidArchive("\(e.path): CRC32 mismatch (expected \(String(recorded, radix: 16)), got \(String(computed, radix: 16)))")
        }
    }

    // MARK: - Verification

    /// Decodes every entry of `url` and checks each recorded `crc32` against its logical bytes (entries without one are skipped).
    public static func verifyChecksums(at url: URL) throws {
        let a = try Archive.open(url)
        defer { a.close() }
        for e in a.entries {
            guard let recorded = e.crc32 else { continue }
            var crc: UInt32 = 0
            if e.size > 0 { try a.forEachChunk(of: e) { chunk, _ in crc = M360HeaderReader.crc32(chunk, seed: crc) } }
            guard crc == recorded else {
                throw M360CompressionError.verificationFailed("\(e.mount):\(e.path) CRC32 mismatch")
            }
        }
    }

    /// Checks header, CRC32, TOC bounds/overlaps, every block table, and decodes first/middle/last block of each
    /// compressed entry. (`metal360 verify-m360` does the exhaustive decode.)
    static func verify(_ url: URL) throws {
        func fail(_ s: String) -> M360CompressionError { .verificationFailed(s) }
        let a: Archive
        do { a = try Archive.open(url) } catch let e as M360CompressionError {
            if case .invalidArchive(let why) = e { throw fail(why) }
            throw e
        }
        defer { a.close() }
        if a.version != Int(M360HeaderReader.supportedVersion) { throw fail("version \(a.version) is not the current format version") }
        var ranges: [(UInt64, UInt64)] = []
        for e in a.entries where e.size > 0 {
            if e.offset % UInt64(a.payloadAlign) != 0 { throw fail("\(e.path) is not aligned") }
            ranges.append((e.offset, e.offset + e.stored))
            guard e.codec != .none else { continue }
            let table = try a.blockTable(for: e)
            let bs = UInt64(e.blockSize)
            guard !table.isEmpty else { throw fail("\(e.path) has no blocks") }
            for i in Set([0, table.count / 2, table.count - 1]) {
                _ = try a.decodeBlock(e, table: table, index: i, blockSize: bs)
            }
        }
        ranges.sort { $0.0 < $1.0 }
        for (prev, cur) in zip(ranges, ranges.dropFirst()) where cur.0 < prev.1 { throw fail("overlapping entries") }
    }

    // MARK: - Block encode / decode

    fileprivate static func encode(_ raw: UnsafeRawBufferPointer, codec: M360Codec, scratch: UnsafeMutablePointer<UInt8>) -> Int {
        guard let alg = codec.algorithm else { return 0 }
        // Capacity == input length: Apple returns 0 when the result would not fit, i.e. incompressible.
        return compression_encode_buffer(scratch, raw.count, raw.bindMemory(to: UInt8.self).baseAddress!, raw.count, nil, alg)
    }

    fileprivate static func decode(_ data: Data, codec: M360Codec, rawLen: Int) throws -> Data {
        guard let alg = codec.algorithm else { throw M360CompressionError.codecFailure("no codec") }
        var out = Data(count: rawLen)
        let n = out.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                compression_decode_buffer(
                    dst.bindMemory(to: UInt8.self).baseAddress!, rawLen,
                    src.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, alg)
            }
        }
        guard n == rawLen else { throw M360CompressionError.codecFailure("decoded \(n) bytes, expected \(rawLen)") }
        return out
    }

    fileprivate static func readExactly(_ h: FileHandle, _ n: Int) throws -> Data {
        let d = try h.read(upToCount: n) ?? Data()
        guard d.count == n else { throw M360CompressionError.invalidArchive("unexpected end of file") }
        return d
    }

    /// Accumulates logical bytes, cuts them into `blockSize` blocks, and writes `[count][words][blocks]` with the
    /// word table patched in at the end.
    fileprivate final class BlockWriter {
        let out: FileHandle, codec: M360Codec, blockSize: Int
        let blockCount: Int
        var buffer = Data()
        var words: [UInt32] = []
        var start: UInt64 = 0
        var written: UInt64 = 0
        var scratch: UnsafeMutablePointer<UInt8>
        var storedSoFar: UInt64 { written }

        init(out: FileHandle, codec: M360Codec, blockSize: Int, size: UInt64) {
            self.out = out
            self.codec = codec
            self.blockSize = blockSize
            blockCount = Int((size + UInt64(blockSize) - 1) / UInt64(blockSize))
            scratch = .allocate(capacity: blockSize)
            words.reserveCapacity(blockCount)
        }

        deinit { scratch.deallocate() }

        func begin() throws {
            start = try out.offset()
            let table = 4 + 4 * blockCount
            try out.write(contentsOf: Data(count: table))
            written = UInt64(table)
        }

        func append(_ chunk: Data) throws {
            buffer.append(chunk)
            var consumed = 0
            while buffer.count - consumed >= blockSize {
                try emit(buffer.subdata(in: (buffer.startIndex + consumed)..<(buffer.startIndex + consumed + blockSize)))
                consumed += blockSize
            }
            if consumed > 0 { buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + consumed)) }
        }

        private func emit(_ raw: Data) throws {
            let n = raw.withUnsafeBytes { M360NativeCompressor.encode($0, codec: codec, scratch: scratch) }
            if n > 0, n < raw.count {
                try out.write(contentsOf: Data(bytesNoCopy: scratch, count: n, deallocator: .none))
                words.append(UInt32(n))
                written += UInt64(n)
            } else {
                try out.write(contentsOf: raw)
                words.append(M360NativeCompressor.rawFlag | UInt32(raw.count))
                written += UInt64(raw.count)
            }
        }

        func finish() throws -> UInt64 {
            if !buffer.isEmpty { try emit(buffer); buffer.removeAll() }
            guard words.count == blockCount else {
                throw M360CompressionError.invalidArchive("entry length changed while packing")
            }
            var table = Data()
            table.appendLE(UInt32(blockCount))
            for w in words { table.appendLE(w) }
            let end = try out.offset()
            try out.seek(toOffset: start)
            try out.write(contentsOf: table)
            try out.seek(toOffset: end)
            return written
        }
    }

    // MARK: - Source archive

    struct Entry {
        var raw: [String: Any]
        var mount: String, path: String
        var offset: UInt64, size: UInt64
        var codec: M360Codec
        var stored: UInt64
        var blockSize: Int
        var crc32: UInt32?
    }

    final class Archive {
        let handle: FileHandle
        let fileSize: UInt64
        let version: Int
        let payloadAlign: UInt32
        let tocSize: UInt64
        let rawTOC: [String: Any]
        let entries: [Entry]

        func close() { try? handle.close() }

        init(handle: FileHandle, fileSize: UInt64, version: Int, payloadAlign: UInt32, tocSize: UInt64,
             rawTOC: [String: Any], entries: [Entry]) {
            self.handle = handle; self.fileSize = fileSize; self.version = version
            self.payloadAlign = payloadAlign; self.tocSize = tocSize; self.rawTOC = rawTOC; self.entries = entries
        }

        static func open(_ url: URL) throws -> Archive {
            func bad(_ s: String) -> M360CompressionError { .invalidArchive(s) }
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            let h = try FileHandle(forReadingFrom: url)
            do {
                guard fileSize >= UInt64(headerSize) else { throw bad("file too small") }
                let hd = try readExactly(h, headerSize)
                guard hd.prefix(4) == Data("M360".utf8) else { throw bad("bad magic") }
                let version = Int(hd.le16(4))
                guard version <= Int(M360HeaderReader.supportedVersion) else {
                    throw M360CompressionError.requiresNewerVersion(version: version, codec: "unknown")
                }
                guard version >= 1 else { throw bad("unsupported version \(version)") }
                guard hd.le16(6) == 0 else { throw bad("unsupported flags") }
                let tocOffset = hd.le64(8), tocSize = hd.le64(16)
                let crc = hd.le32(24), align = hd.le32(28), totalSize = hd.le64(32)
                guard align.nonzeroBitCount == 1 else { throw bad("invalid payload_align") }
                guard fileSize >= totalSize else { throw bad("truncated archive") }
                guard tocOffset >= UInt64(headerSize), tocSize > 0, tocSize <= maxTocSize,
                      tocOffset.addingReportingOverflow(tocSize) == (totalSize, false) else { throw bad("invalid TOC bounds") }
                try h.seek(toOffset: tocOffset)
                let tocData = try readExactly(h, Int(tocSize))
                guard M360HeaderReader.crc32(tocData) == crc else { throw bad("TOC CRC32 mismatch") }
                guard let toc = try JSONSerialization.jsonObject(with: tocData) as? [String: Any],
                      (toc["version"] as? Int) == version,
                      let rawEntries = toc["entries"] as? [[String: Any]] else { throw bad("invalid TOC") }
                var entries: [Entry] = []
                for r in rawEntries {
                    guard let mount = r["mount"] as? String, let path = r["path"] as? String,
                          let offset = (r["offset"] as? NSNumber)?.uint64Value,
                          let size = (r["size"] as? NSNumber)?.uint64Value else { throw bad("entry missing fields") }
                    let name = (r["compression"] as? String) ?? "none"
                    guard let codec = M360Codec(rawValue: name) else {
                        throw M360CompressionError.requiresNewerVersion(version: version, codec: name)
                    }
                    if codec != .none, version < 2 { throw bad("compressed entry in v1 archive") }
                    let bs = (r["block_size"] as? Int) ?? M360NativeCompressor.defaultBlockSize
                    var stored = size
                    if codec != .none {
                        guard let s = (r["stored_size"] as? NSNumber)?.uint64Value else { throw bad("missing stored_size") }
                        guard bs.nonzeroBitCount == 1, (4096...(16 << 20)).contains(bs) else { throw bad("invalid block_size") }
                        stored = s
                    }
                    guard offset <= tocOffset, stored <= tocOffset - offset else { throw bad("entry \(path) out of bounds") }
                    entries.append(Entry(raw: r, mount: mount, path: path, offset: offset, size: size,
                                         codec: codec, stored: stored, blockSize: bs,
                                         crc32: (r["crc32"] as? NSNumber)?.uint32Value))
                }
                return Archive(handle: h, fileSize: fileSize, version: version, payloadAlign: align,
                               tocSize: tocSize, rawTOC: toc, entries: entries)
            } catch {
                try? h.close()
                if error is M360CompressionError { throw error }
                throw bad(error.localizedDescription)
            }
        }

        func blockTable(for e: Entry) throws -> [UInt32] {
            let bs = UInt64(e.blockSize)
            let n = Int((e.size + bs - 1) / bs)
            try handle.seek(toOffset: e.offset)
            let head = try readExactly(handle, 4)
            guard Int(head.le32(0)) == n else { throw M360CompressionError.invalidArchive("\(e.path): block_count mismatch") }
            let raw = try readExactly(handle, 4 * n)
            var words: [UInt32] = []
            words.reserveCapacity(n)
            var total = UInt64(4 + 4 * n)
            for i in 0..<n {
                let w = raw.le32(i * 4)
                let logical = min(bs, e.size - UInt64(i) * bs)
                if w & rawFlag != 0 {
                    guard UInt64(w & 0x7FFF_FFFF) == logical else { throw M360CompressionError.invalidArchive("\(e.path): raw block \(i) length") }
                    total += logical
                } else {
                    guard w > 0, UInt64(w) < logical else { throw M360CompressionError.invalidArchive("\(e.path): block \(i) length") }
                    total += UInt64(w)
                }
                words.append(w)
            }
            guard total == e.stored else { throw M360CompressionError.invalidArchive("\(e.path): stored_size mismatch") }
            return words
        }

        func decodeBlock(_ e: Entry, table: [UInt32], index: Int, blockSize bs: UInt64) throws -> Data {
            var off = e.offset + UInt64(4 + 4 * table.count)
            for w in table[..<index] { off += UInt64(w & 0x7FFF_FFFF) }
            try handle.seek(toOffset: off)
            let w = table[index]
            let data = try readExactly(handle, Int(w & 0x7FFF_FFFF))
            if w & rawFlag != 0 { return data }
            return try M360NativeCompressor.decode(data, codec: e.codec, rawLen: Int(min(bs, e.size - UInt64(index) * bs)))
        }

        /// Streams an entry's logical bytes; `storedRead` is the payload bytes consumed for each chunk.
        func forEachChunk(of e: Entry, _ body: (Data, UInt64) throws -> Void) throws {
            if e.codec == .none {
                try handle.seek(toOffset: e.offset)
                var left = e.size
                while left > 0 {
                    let n = Int(min(UInt64(ioChunk), left))
                    try autoreleasepool { try body(try readExactly(handle, n), UInt64(n)) }
                    left -= UInt64(n)
                }
                return
            }
            let table = try blockTable(for: e)
            var tableBytes = UInt64(4 + 4 * table.count) // charged to the first block
            for i in table.indices {
                try autoreleasepool {
                    let block = try decodeBlock(e, table: table, index: i, blockSize: UInt64(e.blockSize))
                    try body(block, tableBytes + UInt64(table[i] & 0x7FFF_FFFF))
                }
                tableBytes = 0
            }
        }
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ v: T) {
        Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) }
    }
    func le16(_ o: Int) -> UInt16 { UInt16(self[startIndex + o]) | UInt16(self[startIndex + o + 1]) << 8 }
    func le32(_ o: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(self[startIndex + o + $1]) << (8 * UInt32($1)) } }
    func le64(_ o: Int) -> UInt64 { (0..<8).reduce(0) { $0 | UInt64(self[startIndex + o + $1]) << (8 * UInt64($1)) } }
}
