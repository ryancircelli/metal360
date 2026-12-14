// SPDX-License-Identifier: 0BSD

import Foundation
import UniformTypeIdentifiers

/// Content types handed to the iOS document picker.
public enum Metal360ImportTypes {
    /// `io.metal360.archive` when LaunchServices registered the Info.plist export; otherwise the
    /// extension's own (often dynamic `dyn.…`) type. Re-signed installs (Feather) can skip that registration.
    public static let m360: UTType =
        UTType("io.metal360.archive")
        ?? UTType(filenameExtension: "m360", conformingTo: .data)
        ?? .data
    public static let rexsp: UTType = UTType(filenameExtension: "rexsp", conformingTo: .data) ?? .data

    /// `.data` and `.content` keep every regular file tappable whatever type iOS assigned to it;
    /// the extension is checked after selection instead. `.item` is left out so folders still open on tap.
    public static let m360Archive: [UTType] = unique([m360, UTType(filenameExtension: "m360"), .data, .content])
    public static let saveFiles: [UTType] = unique([rexsp, UTType(filenameExtension: "rexsp"), .data, .content])

    /// Whether a file of `type` is selectable (not greyed out) in a picker opened with `types`.
    public static func isSelectable(_ type: UTType, in types: [UTType]) -> Bool {
        types.contains { type.conforms(to: $0) }
    }

    /// Post-selection check: the picker accepts any data file, so the extension decides.
    public static func isM360Pick(_ url: URL) -> Bool {
        IOSAssetResolver.isM360File(url) || IOSAssetResolver.isICloudM360Placeholder(url)
    }

    private static func unique(_ types: [UTType?]) -> [UTType] {
        var seen = Set<String>()
        return types.compactMap { $0 }.filter { seen.insert($0.identifier).inserted }
    }
}

/// Whether a remote URL points at an archive or at a page that lists archives.
public enum M360RemoteSourceKind: Equatable, Sendable {
    case archive
    case shelfPage
}

public enum M360RemoteImportError: Error, Equatable, LocalizedError, Sendable {
    case invalidURL(String)
    case httpStatus(Int)
    case noArchiveLinks
    case pageTooLarge

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let text):
            return "'\(text)' is not an http(s) URL."
        case .httpStatus(let code):
            return "The server answered HTTP \(code)."
        case .noArchiveLinks:
            return "That page has no links to .m360 files."
        case .pageTooLarge:
            return "That page is too large to be a file listing."
        }
    }
}

/// Helpers for "Download from URL": URL cleanup, routing, and `.m360` link discovery in directory pages.
public enum M360RemoteImport {
    /// Accepts `host:port/path` without a scheme (assumes `http://`); rejects anything that isn't http(s).
    public static func normalizedURL(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        guard let url = URL(string: withScheme)
            ?? withScheme.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false
        else {
            return nil
        }
        return url
    }

    /// A `.m360` path is always an archive; otherwise the server's MIME type decides.
    public static func classify(url: URL, mimeType: String?) -> M360RemoteSourceKind {
        if url.pathExtension.lowercased() == "m360" {
            return .archive
        }
        guard let mime = mimeType?.lowercased(), !mime.isEmpty else {
            return url.pathExtension.isEmpty ? .shelfPage : .archive
        }
        if mime.hasPrefix("text/html") || mime.hasPrefix("application/xhtml") || mime.hasPrefix("text/plain") {
            return .shelfPage
        }
        return .archive
    }

    /// Absolute http(s) URLs of every `.m360` link (`href="…"`) in `html`, in page order, without duplicates.
    public static func archiveLinks(inHTML html: String, baseURL: URL) -> [URL] {
        guard let regex = try? NSRegularExpression(pattern: #"href\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#, options: [.caseInsensitive]) else {
            return []
        }
        var seen = Set<String>()
        var links: [URL] = []
        let ns = html as NSString
        for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            guard let range = (1...3).map({ match.range(at: $0) }).first(where: { $0.location != NSNotFound }) else { continue }
            let raw = ns.substring(with: range)
                .replacingOccurrences(of: "&amp;", with: "&")
                .trimmingCharacters(in: .whitespaces)
            let candidate = URL(string: raw, relativeTo: baseURL)
                ?? raw.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed).flatMap { URL(string: $0, relativeTo: baseURL) }
            guard let url = candidate?.absoluteURL,
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  url.pathExtension.lowercased() == "m360",
                  seen.insert(url.absoluteString).inserted
            else {
                continue
            }
            links.append(url)
        }
        return links
    }

    /// Readable file name for a remote archive URL (`My%20Game.m360` → `My Game.m360`).
    public static func displayName(for url: URL) -> String {
        url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
    }

    /// Fetches `url` once: archives are reported without reading the body; pages (≤ 4 MB) are parsed for `.m360` links.
    public static func inspect(_ url: URL, session: URLSession = .shared) async throws -> (kind: M360RemoteSourceKind, links: [URL]) {
        if classify(url: url, mimeType: nil) == .archive, url.pathExtension.lowercased() == "m360" {
            return (.archive, [url])
        }
        let (bytes, response) = try await session.bytes(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            bytes.task.cancel()
            throw M360RemoteImportError.httpStatus(http.statusCode)
        }
        if classify(url: response.url ?? url, mimeType: response.mimeType) == .archive {
            bytes.task.cancel()
            return (.archive, [response.url ?? url])
        }
        let limit = 4 * 1024 * 1024
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > limit {
                bytes.task.cancel()
                throw M360RemoteImportError.pageTooLarge
            }
        }
        let html = String(decoding: data, as: UTF8.self)
        let links = archiveLinks(inHTML: html, baseURL: response.url ?? url)
        guard !links.isEmpty else { throw M360RemoteImportError.noArchiveLinks }
        return (.shelfPage, links)
    }
}

/// Streams one remote `.m360` to disk with `URLSessionDownloadTask` (constant memory at any size).
///
/// The finished file is moved to a hidden `.download-<uuid>.m360` in `stagingDirectory`
/// (skipped by library scans) so a failed or invalid download never replaces a working archive.
public final class M360URLDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    public struct Progress: Equatable, Sendable {
        public let receivedBytes: Int64
        /// `-1` when the server sent no `Content-Length`.
        public let expectedBytes: Int64
        public let bytesPerSecond: Double

        public var fraction: Double? {
            expectedBytes > 0 ? min(1, Double(receivedBytes) / Double(expectedBytes)) : nil
        }
    }

    public static let stagingPrefix = ".download-"

    private let stagingDirectory: URL
    private let onProgress: @Sendable (Progress) -> Void
    private let onComplete: @Sendable (Result<URL, Error>) -> Void
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var startDate = Date()
    private var lastProgressDate = Date.distantPast
    private var stagedURL: URL?
    private var finishError: Error?

    public init(
        stagingDirectory: URL,
        onProgress: @escaping @Sendable (Progress) -> Void,
        onComplete: @escaping @Sendable (Result<URL, Error>) -> Void
    ) {
        self.stagingDirectory = stagingDirectory
        self.onProgress = onProgress
        self.onComplete = onComplete
    }

    /// Removes staged files left behind by a crash or force-quit mid-import.
    public static func removeStaleStagedFiles(in directory: URL, fileManager fm: FileManager = .default) {
        guard let items = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        for item in items where item.hasPrefix(stagingPrefix) {
            try? fm.removeItem(at: directory.appendingPathComponent(item, isDirectory: false))
        }
    }

    public func start(_ url: URL) {
        Self.removeStaleStagedFiles(in: stagingDirectory)
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 24 * 60 * 60
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        let task = session.downloadTask(with: url)
        lock.lock()
        self.session = session
        self.task = task
        startDate = Date()
        lock.unlock()
        task.resume()
    }

    /// Cancels the transfer; URLSession deletes its partial temp file.
    public func cancel() {
        lock.lock()
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = Date()
        lock.lock()
        let due = now.timeIntervalSince(lastProgressDate) >= 0.25
        if due { lastProgressDate = now }
        let elapsed = now.timeIntervalSince(startDate)
        lock.unlock()
        guard due else { return }
        onProgress(Progress(
            receivedBytes: totalBytesWritten,
            expectedBytes: totalBytesExpectedToWrite,
            bytesPerSecond: elapsed > 0 ? Double(totalBytesWritten) / elapsed : 0
        ))
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // `location` is deleted when this method returns, so the move must happen here.
        var staged: URL?
        var failure: Error?
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            failure = M360RemoteImportError.httpStatus(http.statusCode)
        } else {
            do {
                try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
                let dest = stagingDirectory.appendingPathComponent("\(Self.stagingPrefix)\(UUID().uuidString).m360", isDirectory: false)
                try FileManager.default.moveItem(at: location, to: dest)
                staged = dest
            } catch {
                failure = error
            }
        }
        lock.lock()
        stagedURL = staged
        finishError = failure
        lock.unlock()
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let staged = stagedURL
        let finishError = self.finishError
        self.session = nil
        self.task = nil
        lock.unlock()
        session.finishTasksAndInvalidate()
        if let failure = error ?? finishError {
            if let staged { try? FileManager.default.removeItem(at: staged) }
            onComplete(.failure(failure))
        } else if let staged {
            onComplete(.success(staged))
        } else {
            onComplete(.failure(URLError(.cannotCreateFile)))
        }
    }
}
