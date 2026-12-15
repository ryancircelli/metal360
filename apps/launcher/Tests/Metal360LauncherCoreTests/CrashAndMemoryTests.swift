// SPDX-License-Identifier: 0BSD

import Foundation
import XCTest
@testable import Metal360LauncherCore

final class CrashAndMemoryTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("crash-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        CrashBreadcrumbStore.uninstallHandlers()
        CrashBreadcrumbStore.clearLaunchContext()
        try? FileManager.default.removeItem(at: dir)
    }

    func testWriteParseAndRotateReport() {
        let store = CrashBreadcrumbStore(logDirectory: dir)
        CrashBreadcrumbStore.setReportPathForTesting(store.crashFileURL)
        CrashBreadcrumbStore.recordLaunchContext(titleID: "4D5307E6", titleName: "Test\nGame", executionMode: "aot")
        CrashBreadcrumbStore.writeReportForTesting(signal: SIGSEGV, code: 2, address: 0xdead)
        let report = store.pendingReport()
        XCTAssertEqual(report?.signalName, "SIGSEGV")
        XCTAssertEqual(report?.titleID, "4D5307E6")
        XCTAssertEqual(report?.titleName, "Test Game")
        XCTAssertEqual(report?.executionMode, "aot")
        XCTAssertNotNil(report?.timestamp)
        XCTAssertFalse(report?.frames.isEmpty ?? true)
        XCTAssertTrue(report?.rawText.contains("fault_address: 0xdead") ?? false)
        XCTAssertTrue(report?.formatted.contains("Test Game (4D5307E6)") ?? false)

        store.acknowledge()
        XCTAssertNil(store.pendingReport())
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.acknowledgedFileURL.path))
    }

    func testContextUpdateReplacesAndClears() {
        let store = CrashBreadcrumbStore(logDirectory: dir)
        CrashBreadcrumbStore.setReportPathForTesting(store.crashFileURL)
        CrashBreadcrumbStore.recordLaunchContext(titleID: "AAA", titleName: "A", executionMode: "vm")
        CrashBreadcrumbStore.recordLaunchContext(titleID: "BBB", titleName: "B", executionMode: "aot")
        CrashBreadcrumbStore.writeReportForTesting(signal: SIGABRT)
        XCTAssertEqual(store.pendingReport()?.titleID, "BBB")
        CrashBreadcrumbStore.clearLaunchContext()
        CrashBreadcrumbStore.writeReportForTesting(signal: SIGABRT)
        XCTAssertEqual(store.pendingReport()?.titleID, "")
    }

    func testParsesLegacyMarker() {
        let r = CrashBreadcrumbReport.parse("Metal360 crash breadcrumb\nsignal: 11\nunix_time: 1700000000\nsession_log: x.log\nbacktrace:\n0 foo\n")
        XCTAssertEqual(r.signalName, "SIGSEGV")
        XCTAssertEqual(r.timestamp, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(r.frames, ["0 foo"])
    }

    func testNoReportWhenFileMissing() {
        XCTAssertNil(CrashBreadcrumbStore(logDirectory: dir).pendingReport())
    }

    func testInstallAndUninstallRestorePreviousHandlers() {
        func current(_ sig: Int32) -> UnsafeMutableRawPointer? {
            var a = sigaction()
            sigaction(sig, nil, &a)
            return unsafeBitCast(a.__sigaction_u.__sa_handler, to: UnsafeMutableRawPointer?.self)
        }
        let before = CrashBreadcrumbStore.handledSignals.map(current)
        CrashBreadcrumbStore.installHandlers(logDirectory: dir)
        XCTAssertTrue(CrashBreadcrumbStore.handlersInstalled)
        XCTAssertNotEqual(current(SIGSEGV), before[0])
        CrashBreadcrumbStore.uninstallHandlers()
        XCTAssertFalse(CrashBreadcrumbStore.handlersInstalled)
        XCTAssertEqual(CrashBreadcrumbStore.handledSignals.map(current), before)
    }

    func testPressureInvokesTrimAndCachesAndCounts() {
        let trims = Counter(), clears = Counter()
        let logs = Lines()
        let now = Date(timeIntervalSince1970: 1000)
        let monitor = MemoryPressureMonitor(
            trim: { _ in trims.bump(); return nil }, clearCaches: { clears.bump() },
            sample: { nil }, log: { logs.add($0) }, clock: { now }
        )
        XCTAssertNil(monitor.lastTrimTimestamp)
        monitor.handle(.warning)
        monitor.handle(.critical)
        XCTAssertEqual(trims.value, 2)
        XCTAssertEqual(clears.value, 2)
        XCTAssertEqual(monitor.warningCount, 2)
        XCTAssertEqual(monitor.criticalCount, 1)
        XCTAssertEqual(monitor.lastTrimTimestamp, now)
        XCTAssertEqual(logs.all, ["[memory] pressure=warning footprint=0MB avail=0MB", "[memory] pressure=critical footprint=0MB avail=0MB"])
    }

    func testPressureForwardsLevelAndLogsReclaimedBytes() {
        let levels = Lines(), logs = Lines()
        let monitor = MemoryPressureMonitor(
            trim: { levels.add("\($0.engineLevel)"); return 3 * 1_048_576 }, clearCaches: {},
            sample: { nil }, log: { logs.add($0) }, debounce: 0
        )
        monitor.handle(.warning)
        monitor.handle(.critical)
        XCTAssertEqual(levels.all, ["1", "2"])
        XCTAssertEqual(logs.all[1], "[memory] engine trim level=1 reclaimed=3145728 bytes (3MB)")
        XCTAssertEqual(logs.all[3], "[memory] engine trim level=2 reclaimed=3145728 bytes (3MB)")
    }

    func testBridgeTrimIsOptionalAndOnlyWhileTitleRuns() {
        let unbound = Metal360RuntimeBridge(resolver: TrimResolver(symbols: [:]))
        unbound.bindResolvedSymbols()
        unbound.isTitleRunning = true
        XCTAssertNil(unbound.trimMemory(level: 2), "engines without the hook are a no-op")

        let ptr = unsafeBitCast(fakeTrimMemory, to: UnsafeMutableRawPointer.self)
        let bridge = Metal360RuntimeBridge(resolver: TrimResolver(symbols: [Metal360RuntimeSymbol.iosTrimMemory: ptr]))
        bridge.bindResolvedSymbols()
        XCTAssertNil(bridge.trimMemory(level: 1), "no trim while no game is running")
        bridge.isTitleRunning = true
        XCTAssertEqual(bridge.trimMemory(level: 1), 1000)
        XCTAssertEqual(bridge.trimMemory(level: 2), 2000)
    }

    func testWarningsWithinDebounceCountOnce() {
        let trims = Counter()
        let clock = Lines()
        clock.add("0")
        let monitor = MemoryPressureMonitor(
            trim: { _ in trims.bump(); return nil }, clearCaches: {}, sample: { nil }, log: { _ in },
            clock: { Date(timeIntervalSince1970: Double(clock.all.last!)!) }
        )
        monitor.handle(.warning)
        monitor.handle(.warning)  // same event from the second source
        clock.add("1.9")
        monitor.handle(.warning)
        XCTAssertEqual(monitor.warningCount, 1)
        monitor.handle(.critical)  // escalation is never dropped
        clock.add("5")
        monitor.handle(.warning)
        XCTAssertEqual(monitor.warningCount, 3)
        XCTAssertEqual(monitor.criticalCount, 1)
        XCTAssertEqual(trims.value, 3)
    }

    func testStartStopIsRepeatable() {
        let monitor = MemoryPressureMonitor(trim: { _ in nil }, clearCaches: {}, sample: { nil }, log: { _ in })
        monitor.start(); monitor.start(); monitor.stop(); monitor.stop()
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ s: String) { lock.withLock { items.append(s) } }
    var all: [String] { lock.withLock { items } }
}

private let fakeTrimMemory: Metal360RuntimeBridge.IOSTrimMemoryFunction = { level in Int(level) * 1000 }

private struct TrimResolver: RuntimeSymbolResolving, @unchecked Sendable {
    let symbols: [String: UnsafeMutableRawPointer]
    func openLibrary(atPath path: String) -> Bool { true }
    func resolve(_ symbol: String) -> UnsafeMutableRawPointer? { symbols[symbol] }
}
