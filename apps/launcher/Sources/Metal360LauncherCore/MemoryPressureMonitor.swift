// SPDX-License-Identifier: 0BSD

import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if os(iOS)
import UIKit
#endif

public enum MemoryPressureLevel: String, Sendable {
    case warning
    case critical
}

/// Reacts to iOS memory warnings: logs usage, asks the runtime to trim (when it exports
/// `rex_ios_trim_memory`), and drops launcher caches. Counters feed the Diagnostics card.
public final class MemoryPressureMonitor: @unchecked Sendable {
    public static let shared = MemoryPressureMonitor()

    private let trim: @Sendable () -> Void
    private let clearCaches: @Sendable () -> Void
    private let sample: @Sendable () -> HeadroomSample?
    private let log: @Sendable (String) -> Void
    private let clock: @Sendable () -> Date
    private let debounce: TimeInterval
    private let lock = NSLock()
    private var source: DispatchSourceMemoryPressure?
    private var observer: NSObjectProtocol?
    private var warnings = 0
    private var criticals = 0
    private var lastTrim: Date?

    public init(
        trim: @escaping @Sendable () -> Void = MemoryPressureMonitor.resolveRuntimeTrim,
        clearCaches: @escaping @Sendable () -> Void = { URLCache.shared.removeAllCachedResponses() },
        sample: @escaping @Sendable () -> HeadroomSample? = { DeviceHeadroomMonitor.sampleNow() },
        log: @escaping @Sendable (String) -> Void = { DiagnosticLogStore.shared?.log($0, category: "memory") },
        clock: @escaping @Sendable () -> Date = { Date() },
        debounce: TimeInterval = 2
    ) {
        self.debounce = debounce
        self.trim = trim
        self.clearCaches = clearCaches
        self.sample = sample
        self.log = log
        self.clock = clock
    }

    deinit { stop() }

    /// Every pressure event seen (warning and critical).
    public var warningCount: Int { lock.withLock { warnings + criticals } }
    public var criticalCount: Int { lock.withLock { criticals } }
    public var lastTrimTimestamp: Date? { lock.withLock { lastTrim } }

    /// Safe no-op when the runtime does not export `rex_ios_trim_memory`.
    @Sendable public static func resolveRuntimeTrim() {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "rex_ios_trim_memory") else { return }
        unsafeBitCast(sym, to: (@convention(c) () -> Void).self)()
    }

    public func start() {
        lock.lock(); defer { lock.unlock() }
        guard source == nil else { return }
        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        src.setEventHandler { [weak self, weak src] in
            guard let self, let data = src?.data else { return }
            self.handle(data.contains(.critical) ? .critical : .warning)
        }
        src.resume()
        source = src
        #if os(iOS)
        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.handle(.warning) }
        #endif
    }

    public func stop() {
        lock.lock(); defer { lock.unlock() }
        source?.cancel()
        source = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }

    /// Entry point for both pressure sources (and tests).
    public func handle(_ level: MemoryPressureLevel) {
        let now = clock()
        let duplicate = lock.withLock { () -> Bool in
            // The dispatch source and UIKit's memory warning report the same event; count and trim it once.
            if level == .warning, let lastTrim, now.timeIntervalSince(lastTrim) < debounce { return true }
            if level == .critical { criticals += 1 } else { warnings += 1 }
            lastTrim = now
            return false
        }
        guard !duplicate else { return }
        let s = sample()
        log("[memory] pressure=\(level.rawValue) footprint=\(Int(s?.memoryFootprintMB ?? 0))MB avail=\(Int(s?.availableMemoryMB ?? 0))MB")
        trim()
        clearCaches()
    }
}
