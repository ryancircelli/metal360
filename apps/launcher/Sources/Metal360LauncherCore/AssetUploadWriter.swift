// SPDX-License-Identifier: 0BSD

import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Streams one uploaded `.m360` to `<dir>/<name>.part` with constant memory, hashing as it goes, then
/// atomically renames it into place. Used by the Wi-Fi receiver (`PUT /assets/<name>`), so a
/// multi-GiB archive never sits in RAM.
public final class AssetUploadWriter {
    public enum UploadError: Error, Equatable, LocalizedError {
        case badMagic
        case tooShort
        case io(String)

        public var errorDescription: String? {
            switch self {
            case .badMagic: return "File does not start with M360 header magic."
            case .tooShort: return "Upload ended before the M360 header."
            case .io(let detail): return detail
            }
        }
    }

    public struct Result: Equatable, Sendable {
        public let filename: String
        public let bytes: UInt64
        public let sha256: String
    }

    public static let magic: [UInt8] = [0x4D, 0x33, 0x36, 0x30] // "M360"
    public static let notificationName = Notification.Name("metal360.assetReceived")

    /// Basename only, must end in `.m360`, no separators, `..`, NUL/control characters or hidden names.
    public static func isValidFilename(_ name: String) -> Bool {
        guard name.utf8.count <= 200, name.hasSuffix(".m360"), name.count > ".m360".count else { return false }
        guard !name.hasPrefix("."), !name.contains(".."), !name.contains("/"), !name.contains("\\") else { return false }
        return !name.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    public let filename: String
    private let finalURL: URL
    private let partURL: URL
    private var handle: FileHandle?
    private var hasher = SHA256()
    private var head: [UInt8] = []
    public private(set) var bytesWritten: UInt64 = 0

    public init(directory: URL, filename: String, fileManager fm: FileManager = .default) throws {
        guard Self.isValidFilename(filename) else { throw UploadError.io("invalid filename") }
        self.filename = filename
        finalURL = directory.appendingPathComponent(filename)
        partURL = directory.appendingPathComponent(filename + ".part")
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try? fm.removeItem(at: partURL)
            guard fm.createFile(atPath: partURL.path, contents: nil) else { throw UploadError.io("cannot create \(partURL.lastPathComponent)") }
            handle = try FileHandle(forWritingTo: partURL)
        } catch let e as UploadError {
            throw e
        } catch {
            throw UploadError.io(error.localizedDescription)
        }
    }

    deinit { abort() }

    /// Appends one chunk. Throws `.badMagic` as soon as the first four bytes are known to be wrong.
    public func append(_ chunk: Data) throws {
        guard let handle else { throw UploadError.io("upload already closed") }
        if head.count < 4 {
            head.append(contentsOf: chunk.prefix(4 - head.count))
            if head.count == 4, head != Self.magic { throw UploadError.badMagic }
        }
        do { try handle.write(contentsOf: chunk) } catch { throw UploadError.io(error.localizedDescription) }
        hasher.update(data: chunk)
        bytesWritten += UInt64(chunk.count)
    }

    /// Verifies the header, flushes, and atomically replaces `<name>`. Removes `.part` on failure.
    public func finish() throws -> Result {
        do {
            guard head.count == 4 else { throw UploadError.tooShort }
            guard head == Self.magic else { throw UploadError.badMagic }
            guard let handle else { throw UploadError.io("upload already closed") }
            try handle.synchronize()
            try handle.close()
            self.handle = nil
            guard rename(partURL.path, finalURL.path) == 0 else { throw UploadError.io(String(cString: strerror(errno))) }
        } catch let e as UploadError {
            abort()
            throw e
        } catch {
            abort()
            throw UploadError.io(error.localizedDescription)
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return Result(filename: filename, bytes: bytesWritten, sha256: hex)
    }

    /// Closes and deletes the `.part` (error, cancel, dropped connection). Safe to call twice.
    public func abort() {
        try? handle?.close()
        handle = nil
        try? FileManager.default.removeItem(at: partURL)
    }
}
