// SPDX-License-Identifier: 0BSD

import CryptoKit
import Foundation
@testable import Metal360LauncherCore
import XCTest

final class M360NativeCompressorTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("m360-compress-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - Synthetic archive

    private struct Item {
        let mount: String, path: String, data: Data
    }

    private static func lcg(_ n: Int, seed: UInt64) -> Data {
        var x = seed
        return Data((0..<n).map { _ in
            x = x &* 6364136223846793005 &+ 1442695040888963407
            return UInt8(truncatingIfNeeded: x >> 33)
        })
    }

    private static func text(_ n: Int) -> Data {
        Data((0..<n).map { UInt8(truncatingIfNeeded: ($0 / 7) % 13 + 65) })
    }

    private static let items: [Item] = [
        Item(mount: "game", path: "default.xex", data: text(300_000)),
        Item(mount: "game", path: "big.txt", data: text(300_000)),
        Item(mount: "game", path: "random.bin", data: lcg(200_000, seed: 1)),
        Item(mount: "game", path: "tiny.txt", data: text(100)),
        Item(mount: "game", path: "empty.bin", data: Data()),
        // Half compressible, half random: one entry that mixes packed and raw blocks.
        Item(mount: "content", path: "dlc/mixed.ff", data: text(131_072) + lcg(131_072, seed: 2) + text(777)),
        Item(mount: "meta", path: "cover.png", data: text(20_000)),
        Item(mount: "meta", path: "shader_prebuild/test.bin", data: text(10_000)),
    ]

    private func le(_ v: UInt64, _ n: Int) -> Data { Data((0..<n).map { UInt8(truncatingIfNeeded: v >> (8 * UInt64($0))) }) }

    /// Independent v1 writer (does not use the compressor) with the same TOC encoding the compressor emits.
    private func makeV1(_ name: String = "game.m360") throws -> URL {
        var body = Data(count: 64)
        var entries: [[String: Any]] = []
        for item in Self.items {
            var e: [String: Any] = ["mount": item.mount, "path": item.path, "size": item.data.count]
            if item.data.isEmpty {
                e["offset"] = 0
            } else {
                body.append(Data(count: (4096 - body.count % 4096) % 4096))
                e["offset"] = body.count
                body.append(item.data)
            }
            entries.append(e)
        }
        body.append(Data(count: (4096 - body.count % 4096) % 4096))
        let toc: [String: Any] = [
            "version": 1, "game_id": "bo2", "title_id": "415608C3", "display_name": "Test Game",
            "disc_count": 1, "mounts": ["game", "content", "meta"], "dlc_count": 1, "update_label": "TU2",
            "has_shader_prebuild": true, "shader_prebuild_files": ["shader_prebuild/test.bin"],
            "entries": entries,
        ]
        let tocData = try JSONSerialization.data(withJSONObject: toc, options: [.withoutEscapingSlashes, .sortedKeys])
        let tocOffset = UInt64(body.count)
        var header = Data("M360".utf8) + le(1, 2) + le(0, 2) + le(tocOffset, 8) + le(UInt64(tocData.count), 8)
        header += le(UInt64(M360HeaderReader.crc32(tocData)), 4) + le(4096, 4) + le(tocOffset + UInt64(tocData.count), 8)
        header += Data(count: 64 - header.count)
        body.replaceSubrange(0..<64, with: header)
        let url = dir.appendingPathComponent(name)
        try (body + tocData).write(to: url)
        return url
    }

    private func readTOC(_ url: URL) throws -> (version: Int, entries: [[String: Any]], bytes: Data) {
        let bytes = try Data(contentsOf: url)
        let tocOffset = Int(bytes.subdata(in: 8..<16).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) })
        let obj = try JSONSerialization.jsonObject(with: bytes.suffix(from: tocOffset)) as! [String: Any]
        let headerVersion = Int(bytes[4]) | Int(bytes[5]) << 8
        XCTAssertEqual(obj["version"] as? Int, headerVersion)
        return (headerVersion, obj["entries"] as! [[String: Any]], bytes)
    }

    private func blockWords(_ e: [String: Any], in bytes: Data) -> [UInt32] {
        let off = e["offset"] as! Int
        let n = bytes.subdata(in: off..<off + 4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        return (0..<Int(n)).map { i in
            bytes.subdata(in: off + 4 + 4 * i..<off + 8 + 4 * i).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        }
    }

    // MARK: - Tests

    func testCompressAndRoundTripBothCodecs() throws {
        for codec in [M360Codec.lz4, .zlib] {
            let url = try makeV1("\(codec.rawValue).m360")
            let original = try Data(contentsOf: url)
            let result = try M360NativeCompressor.run(url: url, codec: codec)
            XCTAssertEqual(result.codec, codec)
            XCTAssertLessThan(result.outputBytes, result.inputBytes)
            XCTAssertEqual(result.compressedEntryCount, 3)

            let (version, entries, bytes) = try readTOC(url)
            XCTAssertEqual(version, 2)
            XCTAssertEqual(UInt64(bytes.count), result.outputBytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + ".compressing.tmp"))
            for e in entries {
                let path = e["path"] as! String
                let mount = e["mount"] as! String
                let size = e["size"] as! Int
                let compression = e["compression"] as? String ?? "none"
                if mount == "meta" || size < 4096 || path.hasSuffix(".xex") {
                    XCTAssertEqual(compression, "none", path)
                    XCTAssertNil(e["stored_size"], path)
                    continue
                }
                XCTAssertEqual(compression, codec.rawValue, path)
                XCTAssertEqual(e["block_size"] as? Int, 65536)
                XCTAssertEqual((e["offset"] as! Int) % 4096, 0)
                let words = blockWords(e, in: bytes)
                XCTAssertEqual(words.count, (size + 65535) / 65536)
                let stored = 4 + 4 * words.count + words.reduce(0) { $0 + Int($1 & 0x7FFF_FFFF) }
                XCTAssertEqual(e["stored_size"] as? Int, stored, path)
                switch path {
                case "random.bin": // incompressible: every block raw
                    XCTAssertTrue(words.allSatisfy { $0 & 0x8000_0000 != 0 }, path)
                    XCTAssertEqual(stored, 4 + 4 * words.count + size)
                case "big.txt":
                    XCTAssertTrue(words.allSatisfy { $0 & 0x8000_0000 == 0 }, path)
                    XCTAssertLessThan(stored, size / 2)
                default: // mixed.ff has both packed and raw blocks
                    XCTAssertTrue(words.contains { $0 & 0x8000_0000 != 0 })
                    XCTAssertTrue(words.contains { $0 & 0x8000_0000 == 0 })
                }
            }

            // Re-encoding with the same codec copies verbatim and is idempotent.
            let once = try Data(contentsOf: url)
            try M360NativeCompressor.run(url: url, codec: codec)
            XCTAssertEqual(try Data(contentsOf: url), once)

            // Back to v1: bit-for-bit identical to the original archive.
            let back = try M360NativeCompressor.run(url: url, codec: .none)
            XCTAssertEqual(back.compressedEntryCount, 0)
            XCTAssertEqual(try Data(contentsOf: url), original, "\(codec) round trip must restore the exact v1 bytes")
            XCTAssertEqual(try readTOC(url).version, 1)
        }
    }

    func testHeaderReaderReadsV2Archive() throws {
        let url = try makeV1("v2.m360")
        let v1Meta = try M360HeaderReader.readMetadata(at: url)
        let v1Summary = try M360HeaderReader.readSummary(at: url)
        _ = try M360NativeCompressor.run(url: url, codec: .lz4)
        XCTAssertEqual(try readTOC(url).version, 2)

        let meta = try M360HeaderReader.readMetadata(at: url)
        XCTAssertEqual(meta.version, 2)
        XCTAssertEqual(meta.titleID, "415608C3")
        XCTAssertEqual(meta.displayName, "Test Game")
        XCTAssertEqual(meta.entryCount, v1Meta.entryCount)
        XCTAssertEqual(meta.cover?.path, "cover.png")
        XCTAssertEqual(M360HeaderReader.readCoverData(at: url), Self.items[6].data)
        XCTAssertEqual(M360HeaderReader.readMetaFile(named: "shader_prebuild/test.bin", at: url), Self.items[7].data)
        let summary = try M360HeaderReader.readSummary(at: url)
        XCTAssertEqual(summary.dlcs, v1Summary.dlcs)  // logical sizes, not stored sizes
        XCTAssertTrue(summary.hasCover)

        // The Swift merger copies `size` bytes per entry, so it must refuse compressed archives.
        let addon = try makeV1("addon.m360")
        XCTAssertThrowsError(try M360ArchiveMerger.merge(addonURL: addon, into: url)) {
            XCTAssertEqual($0 as? M360ReaderError, .unsupportedVersion(2))
        }
    }

    func testExecutableSha256FromFolderAndArchive() throws {
        let xex = Self.items[0].data
        let expected = SHA256.hash(data: xex).map { String(format: "%02x", $0) }.joined()
        let folder = dir.appendingPathComponent("game", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try xex.write(to: folder.appendingPathComponent("Default.XEX"))
        XCTAssertEqual(GamePatchStore.executableSha256(dataURL: folder), expected)

        let url = try makeV1("hash.m360")
        XCTAssertEqual(GamePatchStore.executableSha256(dataURL: url), expected)
        _ = try M360NativeCompressor.run(url: url, codec: .lz4)
        XCTAssertEqual(GamePatchStore.executableSha256(dataURL: url), expected)  // .xex stays uncompressed, so it still hashes
        XCTAssertNil(GamePatchStore.executableSha256(dataURL: dir.appendingPathComponent("missing")))
    }

    func testRecompressLz4ToZlibAndBack() throws {
        let url = try makeV1()
        let original = try Data(contentsOf: url)
        try M360NativeCompressor.run(url: url, codec: .lz4)
        try M360NativeCompressor.run(url: url, codec: .zlib)
        XCTAssertTrue(try readTOC(url).entries.contains { $0["compression"] as? String == "zlib" })
        XCTAssertFalse(try readTOC(url).entries.contains { $0["compression"] as? String == "lz4" })
        // Different block size forces a decode and re-encode too.
        try M360NativeCompressor.run(url: url, codec: .lz4, blockSize: 16384)
        XCTAssertTrue(try readTOC(url).entries.contains { $0["block_size"] as? Int == 16384 })
        try M360NativeCompressor.run(url: url, codec: .none)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testProgressReportsTotalsAndSavings() throws {
        let url = try makeV1()
        let box = Box<[M360CompressionProgress]>([])
        try M360NativeCompressor.run(url: url, codec: .lz4) { p in box.mutate { $0.append(p) } }
        let reports = box.value
        let total = Self.items.reduce(0) { $0 + $1.data.count }
        let last = try XCTUnwrap(reports.last)
        XCTAssertEqual(last.totalBytes, UInt64(total))
        XCTAssertEqual(last.bytesProcessed, UInt64(total))
        XCTAssertEqual(last.fraction, 1)
        XCTAssertGreaterThan(last.estimatedSavedBytes, 0)
        XCTAssertTrue(reports.contains { $0.currentEntry == "game:default.xex" })
        XCTAssertEqual(reports.map(\.bytesProcessed), reports.map(\.bytesProcessed).sorted())
    }

    func testCancellationRemovesTempAndKeepsOriginal() async throws {
        let url = try makeV1()
        let original = try Data(contentsOf: url)
        let holder = Box<Task<M360CompressionResult, Error>?>(nil)
        let task = Task { () throws -> M360CompressionResult in
            try M360NativeCompressor.run(url: url, codec: .zlib) { _ in holder.value?.cancel() }
        }
        holder.mutate { $0 = task }
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + ".compressing.tmp"))
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["game.m360"])
    }

    func testAsyncAPIAndErrors() async throws {
        let url = try makeV1()
        let result = try await M360NativeCompressor.compress(at: url, codec: .lz4)
        XCTAssertGreaterThan(result.savedBytes, 0)

        // Not an archive: clear error, nothing left behind.
        let junk = dir.appendingPathComponent("junk.m360")
        try Data(repeating: 7, count: 4096).write(to: junk)
        do {
            try M360NativeCompressor.run(url: junk, codec: .lz4)
            XCTFail("expected invalidArchive")
        } catch let e as M360CompressionError {
            guard case .invalidArchive = e else { return XCTFail("\(e)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: junk.path + ".compressing.tmp"))

        XCTAssertThrowsError(try M360NativeCompressor.run(url: url, codec: .lz4, blockSize: 1000)) {
            XCTAssertEqual($0 as? M360CompressionError, .invalidBlockSize(1000))
        }
    }

    func testLowDiskIsRefusedBeforeWriting() throws {
        XCTAssertThrowsError(try M360NativeCompressor.checkSpace(required: 100, available: 50)) {
            XCTAssertEqual($0 as? M360CompressionError, .lowDisk(required: 100, available: 50))
            XCTAssertNotNil($0.localizedDescription.range(of: "free space"))
        }
        XCTAssertNoThrow(try M360NativeCompressor.checkSpace(required: 100, available: 100))
        XCTAssertNoThrow(try M360NativeCompressor.checkSpace(required: 100, available: nil))

        // Decoding needs room for the logical size, which exceeds a compressed archive's file size.
        let url = try makeV1()
        try M360NativeCompressor.run(url: url, codec: .lz4)
        let archive = try M360NativeCompressor.Archive.open(url)
        defer { archive.close() }
        XCTAssertGreaterThan(M360NativeCompressor.requiredBytes(for: archive, codec: .none),
                             M360NativeCompressor.requiredBytes(for: archive, codec: .zlib))
    }

    #if os(macOS)
    /// Swift-written archives must pass the Python reference verifier (`verify-m360` decodes every block).
    func testPythonVerifyAcceptsSwiftOutput() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("src/metal360/m360.py").path) else {
            throw XCTSkip("repository sources not found")
        }
        for codec in [M360Codec.lz4, .zlib, .none] {
            let url = try makeV1("py-\(codec.rawValue).m360")
            try M360NativeCompressor.run(url: url, codec: codec == .none ? .lz4 : codec)
            if codec == .none { try M360NativeCompressor.run(url: url, codec: .none) }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["python3", "-m", "metal360", "verify-m360", url.path]
            p.currentDirectoryURL = root
            p.environment = ProcessInfo.processInfo.environment.merging(["PYTHONPATH": root.appendingPathComponent("src").path]) { $1 }
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            try p.run()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, "verify-m360 (\(codec)) failed:\n\(output)")
        }
    }
    #endif
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ v: T) { stored = v }
    var value: T { lock.lock(); defer { lock.unlock() }; return stored }
    func mutate(_ f: (inout T) -> Void) { lock.lock(); f(&stored); lock.unlock() }
}
