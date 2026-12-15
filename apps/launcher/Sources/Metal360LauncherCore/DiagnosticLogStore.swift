// SPDX-License-Identifier: 0BSD

import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if os(iOS)
import os
#endif

// MARK: - Async-signal-safe crash breadcrumb state (raw C memory only; no Swift runtime in handler)

nonisolated(unsafe) private var crashMarkerPath: UnsafeMutablePointer<CChar>?
nonisolated(unsafe) private var crashSessionName: UnsafeMutablePointer<CChar>?
nonisolated(unsafe) private var crashLogFD: Int32 = -1
nonisolated(unsafe) private var crashScratch: UnsafeMutablePointer<CChar>?
private let crashScratchSize = 64
nonisolated(unsafe) private var crashBacktraceFrames: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
private let crashBacktraceCapacity: Int32 = 48

/// Literal writes: `StaticString` points at immortal UTF-8 storage, so nothing is allocated.
private func crashWrite(_ fd: Int32, _ literal: StaticString) {
    _ = write(fd, literal.utf8Start, literal.utf8CodeUnitCount)
}

private func crashWrite(_ fd: Int32, _ cstr: UnsafePointer<CChar>) {
    _ = write(fd, cstr, strlen(cstr))
}

/// Writes `value` in decimal into the preallocated scratch buffer and returns it.
private func crashDecimal(_ value: Int) -> UnsafePointer<CChar>? {
    guard let buf = crashScratch else { return nil }
    var v = value < 0 ? -value : value
    var idx = crashScratchSize - 1
    buf[idx] = 0
    repeat {
        idx -= 1
        buf[idx] = CChar(48 + v % 10)
        v /= 10
    } while v > 0 && idx > 1
    if value < 0 {
        idx -= 1
        buf[idx] = 45 // '-'
    }
    return UnsafePointer(buf + idx)
}

private let metal360CrashHandler: @convention(c) (Int32) -> Void = { sig in
    var frameCount: Int32 = 0
    if let frames = crashBacktraceFrames {
        frameCount = backtrace(frames, crashBacktraceCapacity)
    }
    if let path = crashMarkerPath {
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        if fd >= 0 {
            crashWrite(fd, "Metal360 crash breadcrumb\nsignal: ")
            if let s = crashDecimal(Int(sig)) { crashWrite(fd, s) }
            crashWrite(fd, "\nunix_time: ")
            if let t = crashDecimal(Int(time(nil))) { crashWrite(fd, t) }
            crashWrite(fd, "\nsession_log: ")
            if let name = crashSessionName { crashWrite(fd, UnsafePointer(name)) }
            crashWrite(fd, "\n")
            if let frames = crashBacktraceFrames, frameCount > 0 {
                crashWrite(fd, "backtrace:\n")
                backtrace_symbols_fd(frames, frameCount, fd)
            }
            close(fd)
        }
    }
    if crashLogFD >= 0 {
        crashWrite(crashLogFD, "\n*** METAL360 FATAL SIGNAL ")
        if let s = crashDecimal(Int(sig)) { crashWrite(crashLogFD, s) }
        crashWrite(crashLogFD, " ***\n")
        if let frames = crashBacktraceFrames, frameCount > 0 {
            crashWrite(crashLogFD, "backtrace:\n")
            backtrace_symbols_fd(frames, frameCount, crashLogFD)
        }
    }
    crashWrite(STDERR_FILENO, "\n*** METAL360 FATAL SIGNAL ")
    if let s = crashDecimal(Int(sig)) { crashWrite(STDERR_FILENO, s) }
    crashWrite(STDERR_FILENO, " ***\n")
    if let frames = crashBacktraceFrames, frameCount > 0 {
        crashWrite(STDERR_FILENO, "backtrace:\n")
        backtrace_symbols_fd(frames, frameCount, STDERR_FILENO)
    }
    // Restore the default action and re-raise so the OS still records a normal crash report.
    signal(sig, SIG_DFL)
    raise(sig)
}

private let metal360UncaughtExceptionHandler: @convention(c) (NSException) -> Void = { exception in
    let name = exception.name.rawValue
    let reason = exception.reason ?? "<no reason>"
    let stack = exception.callStackSymbols.joined(separator: "\n  ")
    let report = "\n*** METAL360 UNCAUGHT NSException ***\nname: \(name)\nreason: \(reason)\nstack:\n  \(stack)\n"
    report.withCString { cstr in
        let len = strlen(cstr)
        if crashLogFD >= 0 {
            _ = write(crashLogFD, cstr, len)
        }
        _ = write(STDERR_FILENO, cstr, len)
        if let path = crashMarkerPath {
            let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            if fd >= 0 {
                crashWrite(fd, "Metal360 crash breadcrumb\nexception: ")
                _ = write(fd, cstr, len)
                crashWrite(fd, "session_log: ")
                if let sname = crashSessionName { crashWrite(fd, UnsafePointer(sname)) }
                crashWrite(fd, "\n")
                close(fd)
            }
        }
    }
    fflush(stdout)
    fflush(stderr)
}

/// Report of a previous failed run, surfaced on the next launch.
public struct DiagnosticFailureReport: Equatable, Sendable {
    public let title: String
    public let crashMarker: String?
    public let tailLines: [String]
    public let logURL: URL?

    public init(title: String, crashMarker: String?, tailLines: [String], logURL: URL?) {
        self.title = title
        self.crashMarker = crashMarker
        self.tailLines = tailLines
        self.logURL = logURL
    }
}

/// Structured per-launch diagnostic logs in `Library/Application Support/Metal360/Logs/`.
///
/// - `metal360-<YYYYMMDD-HHMMSS>.log` per launch (rotated to `maxLogFiles`), `latest.log` symlink.
/// - Optional stdout/stderr capture (pipe + `dup2`) mirrored to the console and the log.
/// - Async-signal-safe crash breadcrumb in `last-crash.txt`, surfaced on the next launch.
/// - Best-effort mirror into the iCloud ubiquity container when the signing profile grants it
///   (never required; silently skipped on Feather/ad-hoc certificates).
public final class DiagnosticLogStore: @unchecked Sendable {
    public static let latestLogName = "latest.log"
    public static let crashMarkerName = "last-crash.txt"
    public static let acknowledgedCrashName = "previous-crash.txt"
    public static let crashSignals: [Int32] = [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP]

    /// Process-wide store configured by the app at launch.
    nonisolated(unsafe) public static var shared: DiagnosticLogStore?

    public let logsDirectory: URL
    public let maxLogFiles: Int
    private let clock: @Sendable () -> Date
    private let fm = FileManager.default
    private let lock = NSLock()

    public private(set) var currentLogURL: URL?
    /// The most recent log from the previous launch (where a crash's last lines live).
    public private(set) var previousLogURL: URL?
    private var logFD: Int32 = -1

    // stdout/stderr capture state
    private var savedStdout: Int32 = -1
    private var savedStderr: Int32 = -1
    private var captureReadFD: Int32 = -1
    private var captureDone: DispatchSemaphore?
    private var outputLineObserver: (@Sendable (String) -> Void)?

    /// Optional lightweight observer invoked for each newline-delimited engine stdout/stderr line during capture.
    public var onOutputLine: (@Sendable (String) -> Void)? {
        get {
            lock.lock(); defer { lock.unlock() }
            return outputLineObserver
        }
        set {
            lock.lock(); defer { lock.unlock() }
            outputLineObserver = newValue
        }
    }

    public init(logsDirectory: URL, maxLogFiles: Int = 20, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.logsDirectory = logsDirectory
        self.maxLogFiles = max(1, maxLogFiles)
        self.clock = clock
    }

    deinit {
        if logFD >= 0 { close(logFD) }
    }

    public var latestLogURL: URL { logsDirectory.appendingPathComponent(Self.latestLogName, isDirectory: false) }
    public var crashMarkerURL: URL { logsDirectory.appendingPathComponent(Self.crashMarkerName, isDirectory: false) }
    public var exportDirectory: URL { logsDirectory.appendingPathComponent("Export", isDirectory: true) }

    static func timestamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: date)
    }

    static func isoTimestamp(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    /// Per-launch log files, oldest first (ordered by timestamp, then same-second counter).
    public func sessionLogs() -> [URL] {
        let names = (try? fm.contentsOfDirectory(atPath: logsDirectory.path)) ?? []
        func key(_ name: String) -> (String, Int) {
            let core = name.dropFirst("metal360-".count).dropLast(".log".count)
            let stamp = String(core.prefix(15))
            let counter = core.count > 16 ? Int(core.dropFirst(16)) ?? 1 : 1
            return (stamp, counter)
        }
        return names
            .filter { $0.hasPrefix("metal360-") && $0.hasSuffix(".log") }
            .sorted { key($0) < key($1) }
            .map { logsDirectory.appendingPathComponent($0, isDirectory: false) }
    }

    // MARK: Session

    /// Opens a new `metal360-<stamp>.log`, repoints `latest.log`, and rotates old logs.
    @discardableResult
    public func startSession(header: String = "Metal360 Launcher") throws -> URL {
        lock.lock(); defer { lock.unlock() }
        try fm.createDirectory(at: logsDirectory, withIntermediateDirectories: true)
        previousLogURL = sessionLogs().last

        let stamp = Self.timestamp(clock())
        var url = logsDirectory.appendingPathComponent("metal360-\(stamp).log", isDirectory: false)
        var n = 2
        while fm.fileExists(atPath: url.path) {
            url = logsDirectory.appendingPathComponent("metal360-\(stamp)-\(n).log", isDirectory: false)
            n += 1
        }
        if logFD >= 0 { close(logFD) }
        logFD = open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard logFD >= 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        currentLogURL = url
        crashLogFD = logFD
        replaceCString(&crashSessionName, with: url.lastPathComponent)

        try? fm.removeItem(at: latestLogURL)
        try? fm.createSymbolicLink(atPath: latestLogURL.path, withDestinationPath: url.lastPathComponent)

        let logs = sessionLogs()
        if logs.count > maxLogFiles {
            for old in logs.prefix(logs.count - maxLogFiles) {
                try? fm.removeItem(at: old)
            }
        }
        writeLine("=== \(header) session \(url.lastPathComponent) ===", category: "session")
        return url
    }

    /// Appends a timestamped line (`[ISO8601] [category] message`).
    public func log(_ message: String, category: String = "host") {
        lock.lock(); defer { lock.unlock() }
        writeLine(message, category: category)
    }

    private func writeLine(_ message: String, category: String) {
        guard logFD >= 0 else { return }
        let lines = message.split(separator: "\n", omittingEmptySubsequences: false)
        var text = ""
        let ts = Self.isoTimestamp(clock())
        for line in lines {
            text += "[\(ts)] [\(category)] \(line)\n"
        }
        text.withCString { ptr in
            _ = write(logFD, ptr, strlen(ptr))
        }
    }

    /// Logs device model, OS, memory, and the embedded `Frameworks/` list.
    public func logEnvironment(frameworksURL: URL?) {
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        let pi = ProcessInfo.processInfo
        log("device_model: \(machine)", category: "env")
        log("os_version: \(pi.operatingSystemVersionString)", category: "env")
        log("physical_memory_bytes: \(pi.physicalMemory)", category: "env")
        log("active_processors: \(pi.activeProcessorCount)", category: "env")
        log("thermal_state: \(pi.thermalState.rawValue)", category: "env")
        #if os(iOS)
        log("os_proc_available_memory_bytes: \(os_proc_available_memory())", category: "env")
        #endif
        if let bundleVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
            log("app_version: \(bundleVersion)", category: "env")
        }
        if let frameworksURL {
            let libs = ((try? fm.contentsOfDirectory(atPath: frameworksURL.path)) ?? []).sorted()
            log("frameworks (\(libs.count)): \(libs.isEmpty ? "<none — UI-only build>" : libs.joined(separator: ", "))", category: "env")
        }
    }

    // MARK: stdout / stderr capture

    public var isCapturingOutput: Bool {
        lock.lock(); defer { lock.unlock() }
        return captureReadFD >= 0
    }

    /// Redirects fd 1/2 into a pipe whose reader tees every byte to the original console and the log.
    @discardableResult
    public func beginOutputCapture() -> Bool {
        lock.lock()
        guard captureReadFD < 0, logFD >= 0 else {
            lock.unlock()
            return false
        }
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else {
            lock.unlock()
            return false
        }
        fflush(stdout)
        fflush(stderr)
        savedStdout = dup(STDOUT_FILENO)
        savedStderr = dup(STDERR_FILENO)
        // Never let a vanished console reader kill the app with SIGPIPE.
        _ = fcntl(savedStdout, F_SETNOSIGPIPE, 1)
        _ = fcntl(savedStderr, F_SETNOSIGPIPE, 1)
        dup2(fds[1], STDOUT_FILENO)
        dup2(fds[1], STDERR_FILENO)
        close(fds[1])
        setvbuf(stdout, nil, _IOLBF, 0)
        captureReadFD = fds[0]
        let readFD = fds[0]
        let consoleFD = savedStderr
        let fileFD = logFD
        let done = DispatchSemaphore(value: 0)
        captureDone = done
        lock.unlock()

        let reader = Thread { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 4096)
            var pendingBytes: [UInt8] = []
            while true {
                let n = buffer.withUnsafeMutableBytes { read(readFD, $0.baseAddress, 4096) }
                if n <= 0 { break }
                buffer.withUnsafeBytes { raw in
                    _ = write(consoleFD, raw.baseAddress, n)
                    _ = write(fileFD, raw.baseAddress, n)
                }
                if let observer = self?.onOutputLine {
                    pendingBytes.append(contentsOf: buffer[0..<n])
                    while let nlIdx = pendingBytes.firstIndex(of: 0x0A) {
                        let lineSlice = pendingBytes[..<nlIdx]
                        let line = String(decoding: lineSlice, as: UTF8.self)
                            .trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
                        pendingBytes.removeSubrange(...nlIdx)
                        if !line.isEmpty {
                            observer(line)
                        }
                    }
                    if pendingBytes.count > 8192 {
                        let chunk = String(decoding: pendingBytes, as: UTF8.self)
                        pendingBytes.removeAll(keepingCapacity: true)
                        if !chunk.isEmpty {
                            observer(chunk)
                        }
                    }
                } else if !pendingBytes.isEmpty {
                    pendingBytes.removeAll(keepingCapacity: false)
                }
            }
            if !pendingBytes.isEmpty, let observer = self?.onOutputLine {
                let tail = String(decoding: pendingBytes, as: UTF8.self)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
                if !tail.isEmpty {
                    observer(tail)
                }
            }
            close(readFD)
            done.signal()
        }
        reader.name = "metal360.diagnostics.stdio"
        reader.start()
        writeLineLocked("stdout/stderr capture started", category: "stdio")
        return true
    }

    /// Restores fd 1/2 and waits for the reader to drain the pipe.
    public func endOutputCapture() {
        lock.lock()
        guard captureReadFD >= 0 else {
            lock.unlock()
            return
        }
        fflush(stdout)
        fflush(stderr)
        // Restoring fd 1/2 drops the last pipe write ends, so the reader sees EOF and drains.
        dup2(savedStdout, STDOUT_FILENO)
        dup2(savedStderr, STDERR_FILENO)
        let oldOut = savedStdout
        let oldErr = savedStderr
        savedStdout = -1
        savedStderr = -1
        captureReadFD = -1
        let done = captureDone
        captureDone = nil
        lock.unlock()
        // Close the saved console fds only after the reader stopped writing to them.
        _ = done?.wait(timeout: .now() + 2)
        close(oldOut)
        close(oldErr)
        log("stdout/stderr capture ended", category: "stdio")
    }

    private func writeLineLocked(_ message: String, category: String) {
        lock.lock(); defer { lock.unlock() }
        writeLine(message, category: category)
    }

    // MARK: Crash breadcrumbs

    /// Installs async-signal-safe handlers that write `last-crash.txt` and re-raise.
    /// Call once at launch, before any engine code installs its own handlers.
    public func installCrashHandlers() {
        lock.lock(); defer { lock.unlock() }
        replaceCString(&crashMarkerPath, with: crashMarkerURL.path)
        if crashScratch == nil {
            crashScratch = UnsafeMutablePointer<CChar>.allocate(capacity: crashScratchSize)
        }
        if crashBacktraceFrames == nil {
            crashBacktraceFrames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(
                capacity: Int(crashBacktraceCapacity)
            )
            // Prime libunwind/backtrace outside signal context.
            _ = backtrace(crashBacktraceFrames, 1)
        }
        NSSetUncaughtExceptionHandler(metal360UncaughtExceptionHandler)
        for sig in Self.crashSignals {
            signal(sig, metal360CrashHandler)
        }
    }

    /// Contents of `last-crash.txt` from a previous run, if any.
    public func pendingCrashMarker() -> String? {
        guard let data = try? Data(contentsOf: crashMarkerURL), !data.isEmpty else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Moves `last-crash.txt` aside once the user has seen it.
    public func acknowledgeCrash() {
        let dest = logsDirectory.appendingPathComponent(Self.acknowledgedCrashName, isDirectory: false)
        try? fm.removeItem(at: dest)
        try? fm.moveItem(at: crashMarkerURL, to: dest)
    }

    /// Builds the on-launch report for a crash in the previous run (nil when none).
    public func previousRunFailureReport(lineCount: Int = 25) -> DiagnosticFailureReport? {
        guard let marker = pendingCrashMarker() else { return nil }
        let markerLog = marker
            .split(separator: "\n")
            .first { $0.hasPrefix("session_log: ") }
            .map { String($0.dropFirst("session_log: ".count)) }
        let logURL = markerLog.map { logsDirectory.appendingPathComponent($0, isDirectory: false) }
            .flatMap { fm.fileExists(atPath: $0.path) ? $0 : nil } ?? previousLogURL
        return DiagnosticFailureReport(
            title: "Metal360 crashed during the previous run",
            crashMarker: marker,
            tailLines: logURL.map { tailLines(of: $0, count: lineCount) } ?? [],
            logURL: logURL
        )
    }

    /// Report for a failure in the current session (e.g. launch error / non-zero exit).
    public func currentFailureReport(title: String, lineCount: Int = 25) -> DiagnosticFailureReport {
        DiagnosticFailureReport(
            title: title,
            crashMarker: nil,
            tailLines: currentLogURL.map { tailLines(of: $0, count: lineCount) } ?? [],
            logURL: currentLogURL
        )
    }

    // MARK: Reading / export

    public func tailLines(of url: URL, count: Int = 25) -> [String] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let lines = String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
        return Array(lines.suffix(count))
    }

    /// Writes `Export/metal360-diagnostics-<stamp>.txt` combining the latest log, the previous
    /// run's log (when it crashed) and `last-crash.txt`. Returns the bundle URL.
    @discardableResult
    public func makeExportBundle() throws -> URL {
        try fm.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
        let stamp = Self.timestamp(clock())
        let url = exportDirectory.appendingPathComponent("metal360-diagnostics-\(stamp).txt", isDirectory: false)
        var text = "Metal360 Diagnostics Export \(stamp)\n"
        // Recent sessions only: headroom samples are small, but older logs are rotated anyway.
        let recent = sessionLogs().suffix(5).compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        if let table = HeadroomReport.summaryTable(logTexts: recent) {
            text += "\n\(table)"
        }
        let marker = pendingCrashMarker()
            ?? (try? String(contentsOf: logsDirectory.appendingPathComponent(Self.acknowledgedCrashName), encoding: .utf8))
        if let marker {
            text += "\n===== last-crash.txt =====\n\(marker)\n"
        }
        if marker != nil, let prev = previousLogURL, prev != currentLogURL,
           let prevText = try? String(contentsOf: prev, encoding: .utf8) {
            text += "\n===== previous run: \(prev.lastPathComponent) =====\n\(prevText)\n"
        }
        let latest = currentLogURL ?? latestLogURL.resolvingSymlinksInPath()
        if let latestText = try? String(contentsOf: latest, encoding: .utf8) {
            text += "\n===== latest.log (\(latest.lastPathComponent)) =====\n\(latestText)\n"
        }
        try text.write(to: url, atomically: true, encoding: .utf8)
        // Keep only the newest few exports.
        let exports = ((try? fm.contentsOfDirectory(atPath: exportDirectory.path)) ?? []).sorted()
        for old in exports.dropLast(5) {
            try? fm.removeItem(at: exportDirectory.appendingPathComponent(old))
        }
        return url
    }

    /// Best-effort copy of logs into the iCloud ubiquity container (`Documents/Metal360/Logs`).
    /// Runs off the main thread; silently does nothing without the iCloud entitlement.
    public func mirrorToUbiquityContainerIfAvailable(completion: (@Sendable (URL?) -> Void)? = nil) {
        let logs = sessionLogs() + [crashMarkerURL]
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager()
            guard let container = fm.url(forUbiquityContainerIdentifier: nil) else {
                completion?(nil)
                return
            }
            let dest = container
                .appendingPathComponent("Documents", isDirectory: true)
                .appendingPathComponent("Metal360", isDirectory: true)
                .appendingPathComponent("Logs", isDirectory: true)
            do {
                try fm.createDirectory(at: dest, withIntermediateDirectories: true)
                for src in logs where fm.fileExists(atPath: src.path) {
                    let target = dest.appendingPathComponent(src.lastPathComponent)
                    try? fm.removeItem(at: target)
                    try? fm.copyItem(at: src, to: target)
                }
                completion?(dest)
            } catch {
                completion?(nil)
            }
        }
        log("iCloud ubiquity mirror requested (skipped silently without entitlement)", category: "icloud")
    }

    private func replaceCString(_ slot: inout UnsafeMutablePointer<CChar>?, with value: String) {
        // Old buffers are intentionally leaked: a signal handler may be reading them.
        slot = strdup(value)
    }
}
