// SPDX-License-Identifier: 0BSD

import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Async-signal-safe state (raw C memory only; nothing in the handler allocates)

private let cbSlot = 128
private let cbScratchSize = 64
private let cbFrameCapacity: Int32 = 48
private let cbMaxSignal = 32

/// Fixed slots: 0 titleID, 1 titleName, 2 executionMode, 3 timestamp (decimal unix seconds).
nonisolated(unsafe) private var cbContext: UnsafeMutablePointer<CChar>?
nonisolated(unsafe) private var cbPath: UnsafeMutablePointer<CChar>?
nonisolated(unsafe) private var cbScratch: UnsafeMutablePointer<CChar>?
nonisolated(unsafe) private var cbFrames: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
nonisolated(unsafe) private var cbPrevious: UnsafeMutablePointer<sigaction>?
nonisolated(unsafe) private var cbInstalled = false

private func cbLiteral(_ fd: Int32, _ s: StaticString) {
    _ = write(fd, s.utf8Start, s.utf8CodeUnitCount)
}

private func cbCString(_ fd: Int32, _ p: UnsafePointer<CChar>) {
    _ = write(fd, p, strlen(p))
}

private func cbSlotString(_ fd: Int32, _ index: Int) {
    guard let ctx = cbContext else { return }
    cbCString(fd, UnsafePointer(ctx + index * cbSlot))
}

/// Formats `value` into the scratch buffer (base 10 or 16) and returns a pointer into it.
private func cbNumber(_ value: UInt, base: UInt) -> UnsafePointer<CChar>? {
    guard let buf = cbScratch else { return nil }
    var v = value
    var idx = cbScratchSize - 1
    buf[idx] = 0
    repeat {
        idx -= 1
        let d = Int(v % base)
        buf[idx] = CChar(d < 10 ? 48 + d : 87 + d)
        v /= base
    } while v > 0 && idx > 2
    return UnsafePointer(buf + idx)
}

private func cbSignalName(_ sig: Int32) -> StaticString {
    switch sig {
    case SIGSEGV: return "SIGSEGV"
    case SIGBUS: return "SIGBUS"
    case SIGABRT: return "SIGABRT"
    case SIGILL: return "SIGILL"
    case SIGTRAP: return "SIGTRAP"
    case SIGFPE: return "SIGFPE"
    default: return "SIG?"
    }
}

/// Writes the whole report. Shared by the real handler and the tests (which call it directly
/// instead of raising a fatal signal inside the test runner).
private func cbWriteReport(signal sig: Int32, code: Int32, address: UInt) {
    guard let path = cbPath else { return }
    let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    guard fd >= 0 else { return }
    cbLiteral(fd, "Metal360 crash breadcrumb\nsignal: ")
    cbLiteral(fd, cbSignalName(sig))
    cbLiteral(fd, " (")
    if let s = cbNumber(UInt(sig), base: 10) { cbCString(fd, s) }
    cbLiteral(fd, ")\ncode: ")
    if let s = cbNumber(UInt(bitPattern: Int(code)), base: 10) { cbCString(fd, s) }
    cbLiteral(fd, "\nfault_address: 0x")
    if let s = cbNumber(address, base: 16) { cbCString(fd, s) }
    cbLiteral(fd, "\ntitle_id: ")
    cbSlotString(fd, 0)
    cbLiteral(fd, "\ntitle_name: ")
    cbSlotString(fd, 1)
    cbLiteral(fd, "\nexecution_mode: ")
    cbSlotString(fd, 2)
    cbLiteral(fd, "\nlaunch_unix_time: ")
    cbSlotString(fd, 3)
    cbLiteral(fd, "\nunix_time: ")
    if let s = cbNumber(UInt(bitPattern: Int(time(nil))), base: 10) { cbCString(fd, s) }
    cbLiteral(fd, "\nbacktrace:\n")
    if let frames = cbFrames {
        let n = backtrace(frames, cbFrameCapacity)
        if n > 0 { backtrace_symbols_fd(frames, n, fd) }
    }
    close(fd)
}

private let cbHandler: @convention(c) (Int32, UnsafeMutablePointer<__siginfo>?, UnsafeMutableRawPointer?) -> Void = { sig, info, _ in
    cbWriteReport(
        signal: sig,
        code: info?.pointee.si_code ?? 0,
        address: UInt(bitPattern: info?.pointee.si_addr)
    )
    // Hand the signal back to whoever was installed before us (or the default action) and
    // re-raise: the pending signal is delivered as soon as this handler returns.
    if let prev = cbPrevious, sig > 0, sig < Int32(cbMaxSignal) {
        sigaction(sig, prev + Int(sig), nil)
    } else {
        signal(sig, SIG_DFL)
    }
    raise(sig)
}

/// One crash captured by a previous run.
public struct CrashBreadcrumbReport: Equatable, Sendable {
    public var signalName: String
    public var titleID: String
    public var titleName: String
    public var executionMode: String
    public var timestamp: Date?
    public var frames: [String]
    public var rawText: String

    /// Compact multi-line text for export bundles and the clipboard.
    public var formatted: String {
        var lines = ["Crash: \(signalName)"]
        if !titleID.isEmpty { lines.append("Title: \(titleName.isEmpty ? titleID : "\(titleName) (\(titleID))")") }
        if !executionMode.isEmpty { lines.append("Mode: \(executionMode)") }
        if let timestamp { lines.append("When: \(ISO8601DateFormatter().string(from: timestamp))") }
        if !frames.isEmpty { lines.append("Frames:"); lines.append(contentsOf: frames.map { "  " + $0 }) }
        return lines.joined(separator: "\n")
    }

    /// Parses both this store's format and the older `DiagnosticLogStore` marker (`signal: 11`).
    public static func parse(_ text: String) -> CrashBreadcrumbReport {
        var fields: [String: String] = [:]
        var frames: [String] = []
        var inFrames = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if inFrames { frames.append(line.trimmingCharacters(in: .whitespaces)); continue }
            if line == "backtrace:" { inFrames = true; continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            fields[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let rawSignal = fields["signal"] ?? fields["exception"] ?? "unknown"
        var name = rawSignal.split(separator: " ").first.map(String.init) ?? rawSignal
        if let number = Int32(name) { name = signalName(for: number) }
        let stamp = (fields["unix_time"] ?? fields["launch_unix_time"]).flatMap(TimeInterval.init)
        return CrashBreadcrumbReport(
            signalName: name,
            titleID: fields["title_id"] ?? "",
            titleName: fields["title_name"] ?? "",
            executionMode: fields["execution_mode"] ?? "",
            timestamp: stamp.map { Date(timeIntervalSince1970: $0) },
            frames: frames,
            rawText: text
        )
    }

    static func signalName(for number: Int32) -> String {
        switch number {
        case SIGSEGV: return "SIGSEGV"
        case SIGBUS: return "SIGBUS"
        case SIGABRT: return "SIGABRT"
        case SIGILL: return "SIGILL"
        case SIGTRAP: return "SIGTRAP"
        case SIGFPE: return "SIGFPE"
        default: return "signal \(number)"
        }
    }
}

/// On-device crash breadcrumb: fatal-signal handlers write `<logs>/last-crash.txt`, and the next
/// launch reads it back for Diagnostics. Coexists with `DiagnosticLogStore.installCrashHandlers()`
/// (same file names); if both are installed, install this one last so it runs first. The older
/// handler then rewrites the file in its shorter format, which `CrashBreadcrumbReport.parse` also reads.
public final class CrashBreadcrumbStore: @unchecked Sendable {
    public static let crashFileName = "last-crash.txt"
    public static let acknowledgedFileName = "previous-crash.txt"
    public static let handledSignals: [Int32] = [SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGTRAP, SIGFPE]

    public let logDirectory: URL

    public init(logDirectory: URL) {
        self.logDirectory = logDirectory
    }

    public var crashFileURL: URL { logDirectory.appendingPathComponent(Self.crashFileName) }
    public var acknowledgedFileURL: URL { logDirectory.appendingPathComponent(Self.acknowledgedFileName) }

    // MARK: Handlers

    /// Installs the handlers (idempotent). Pair with `uninstallHandlers()` in tests.
    public static func installHandlers(logDirectory: URL) {
        try? FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        allocateBuffers()
        replacePath(logDirectory.appendingPathComponent(crashFileName).path)
        guard !cbInstalled, let previous = cbPrevious else { return }
        _ = backtrace(cbFrames, 1) // prime unwinder outside signal context
        var action = sigaction()
        action.__sigaction_u.__sa_sigaction = cbHandler
        action.sa_flags = SA_SIGINFO
        sigemptyset(&action.sa_mask)
        for sig in handledSignals { sigaction(sig, &action, previous + Int(sig)) }
        cbInstalled = true
    }

    /// Restores whatever handlers were active before `installHandlers`.
    public static func uninstallHandlers() {
        guard cbInstalled, let previous = cbPrevious else { return }
        for sig in handledSignals { sigaction(sig, previous + Int(sig), nil) }
        cbInstalled = false
    }

    public static var handlersInstalled: Bool { cbInstalled }

    private static func allocateBuffers() {
        if cbContext == nil {
            cbContext = .allocate(capacity: cbSlot * 4)
            cbContext?.initialize(repeating: 0, count: cbSlot * 4)
        }
        if cbScratch == nil { cbScratch = .allocate(capacity: cbScratchSize) }
        if cbFrames == nil { cbFrames = .allocate(capacity: Int(cbFrameCapacity)) }
        if cbPrevious == nil {
            cbPrevious = .allocate(capacity: cbMaxSignal)
            cbPrevious?.initialize(repeating: sigaction(), count: cbMaxSignal)
        }
    }

    private static func replacePath(_ path: String) {
        let fresh = strdup(path)
        let old = cbPath
        cbPath = fresh
        free(old)
    }

    // MARK: Launch context

    /// Records what is about to run so a crash report can name it. Call right before launching a game.
    public static func recordLaunchContext(titleID: String, titleName: String, executionMode: String, at date: Date = Date()) {
        allocateBuffers()
        guard let ctx = cbContext else { return }
        func put(_ index: Int, _ value: String) {
            let slot = ctx + index * cbSlot
            // Newlines would break the line-based report format.
            let clean = value.replacingOccurrences(of: "\n", with: " ")
            _ = clean.withCString { strlcpy(slot, $0, cbSlot) }
        }
        put(0, titleID)
        put(1, titleName)
        put(2, executionMode)
        put(3, String(Int(date.timeIntervalSince1970)))
    }

    public static func clearLaunchContext() {
        guard let ctx = cbContext else { return }
        ctx.update(repeating: 0, count: cbSlot * 4)
    }

    /// Test seam: runs the exact report writer the signal handler uses, without raising a signal.
    static func writeReportForTesting(signal: Int32, code: Int32 = 0, address: UInt = 0) {
        allocateBuffers()
        cbWriteReport(signal: signal, code: code, address: address)
    }

    /// Test seam: points the writer at a file without touching signal handlers.
    static func setReportPathForTesting(_ url: URL) {
        allocateBuffers()
        replacePath(url.path)
    }

    // MARK: Next launch

    public func pendingReport() -> CrashBreadcrumbReport? {
        guard let data = try? Data(contentsOf: crashFileURL), !data.isEmpty else { return nil }
        return CrashBreadcrumbReport.parse(String(decoding: data, as: UTF8.self))
    }

    /// Rotates `last-crash.txt` to `previous-crash.txt` once the user has dismissed it.
    public func acknowledge() {
        let fm = FileManager.default
        try? fm.removeItem(at: acknowledgedFileURL)
        try? fm.moveItem(at: crashFileURL, to: acknowledgedFileURL)
    }

    /// Logs a pending crash into the current session log so exports carry it.
    public func logPendingReport(to log: DiagnosticLogStore) {
        guard let report = pendingReport() else { return }
        log.log("[crash] previous run:\n" + report.formatted, category: "crash")
    }
}
