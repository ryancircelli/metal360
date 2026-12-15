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
            trim: { trims.bump() }, clearCaches: { clears.bump() },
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
        XCTAssertEqual(logs.all.first, "[memory] pressure=warning footprint=0MB avail=0MB")
    }

    func testWarningsWithinDebounceCountOnce() {
        let trims = Counter()
        let clock = Lines()
        clock.add("0")
        let monitor = MemoryPressureMonitor(
            trim: { trims.bump() }, clearCaches: {}, sample: { nil }, log: { _ in },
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

    func testUnboundRuntimeTrimIsNoOp() {
        MemoryPressureMonitor.resolveRuntimeTrim()
    }

    func testStartStopIsRepeatable() {
        let monitor = MemoryPressureMonitor(trim: {}, clearCaches: {}, sample: { nil }, log: { _ in })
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
