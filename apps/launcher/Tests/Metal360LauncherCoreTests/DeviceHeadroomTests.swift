// SPDX-License-Identifier: 0BSD

import XCTest
@testable import Metal360LauncherCore

final class DeviceHeadroomTests: XCTestCase {
    func testMultiplierMathAndClamp() {
        XCTAssertEqual(DeviceHeadroomMonitor.vmHeadroomMultiplier(hottestThreadCpuPct: 50), 2.0, accuracy: 1e-9)
        XCTAssertEqual(DeviceHeadroomMonitor.vmHeadroomMultiplier(hottestThreadCpuPct: 0), 25.0)
        XCTAssertEqual(DeviceHeadroomMonitor.vmHeadroomMultiplier(hottestThreadCpuPct: 400), 0.5)
    }

    func testVerdictThresholds() {
        XCTAssertEqual(HeadroomVerdict(multiplier: 3.5), .feasible)
        XCTAssertEqual(HeadroomVerdict(multiplier: 3.49), .borderline)
        XCTAssertEqual(HeadroomVerdict(multiplier: 2.0), .borderline)
        XCTAssertEqual(HeadroomVerdict(multiplier: 1.99), .needsAOT)
    }

    func testLiveSamplingNoLeaks() throws {
        for _ in 0..<20 {
            let s = try XCTUnwrap(DeviceHeadroomMonitor.sampleNow())
            XCTAssertGreaterThan(s.memoryFootprintMB, 0)
            XCTAssertTrue((0...3).contains(s.thermalState))
        }
    }

    func testSessionStats() {
        var st = HeadroomSessionStats()
        for p in [10.0, 20, 30, 40, 100] {
            st.add(HeadroomSample(totalCpuPct: p, hottestThreadCpuPct: p, memoryFootprintMB: p * 2, availableMemoryMB: 0, thermalState: p > 50 ? 2 : 0))
        }
        XCTAssertEqual(st.sampleCount, 5)
        XCTAssertEqual(st.meanHotThreadPct, 40, accuracy: 1e-9)
        XCTAssertEqual(st.p95HotThreadPct, 100)
        XCTAssertEqual(st.medianVmHeadroom, 100.0 / 30, accuracy: 1e-9)
        XCTAssertEqual(st.peakMemoryMB, 200)
        XCTAssertEqual(st.maxThermalState, 2)
    }

    func testReportParsesMultipleTitles() throws {
        let a = HeadroomSample(totalCpuPct: 30, hottestThreadCpuPct: 25, memoryFootprintMB: 800, availableMemoryMB: 0, thermalState: 1)
        let b = HeadroomSample(totalCpuPct: 90, hottestThreadCpuPct: 80, memoryFootprintMB: 1500, availableMemoryMB: 0, thermalState: 2)
        let log = [
            "[t] [headroom] " + DeviceHeadroomMonitor.sampleLine(titleID: "AAAA0001", sample: a),
            "[t] [headroom] " + DeviceHeadroomMonitor.sampleLine(titleID: "BBBB0002", sample: b),
            "[t] [headroom-summary] title=AAAA0001 samples=1",
            "[t] [host] noise",
        ].joined(separator: "\n")
        let table = try XCTUnwrap(HeadroomReport.summaryTable(logTexts: [log]))
        XCTAssertTrue(table.hasPrefix("===== Device Headroom & Universal-VM Feasibility ====="))
        let rows = table.split(separator: "\n")
        XCTAssertEqual(rows.count, 4)
        XCTAssertTrue(rows[2].hasPrefix("AAAA0001") && rows[2].contains("800") && rows[2].hasSuffix(HeadroomVerdict.feasible.rawValue))
        XCTAssertTrue(rows[3].hasPrefix("BBBB0002") && rows[3].contains("1500") && rows[3].hasSuffix(HeadroomVerdict.needsAOT.rawValue))
        XCTAssertNil(HeadroomReport.summaryTable(logTexts: ["nothing"]))
    }

    func testMachSamplingIsSlowAndLogsEverySample() {
        XCTAssertEqual(DeviceHeadroomMonitor.sampleInterval, 5.0)
        XCTAssertEqual(DeviceHeadroomMonitor.logEverySamples, 1)
    }

    func testMonitorSamplesOffTheMainThread() {
        let sampled = expectation(description: "sample")
        sampled.assertForOverFulfill = false
        let onMain = LockedFlag()
        let monitor = DeviceHeadroomMonitor(titleID: "T", diagnostics: nil, interval: 0.02) { _ in
            if Thread.isMainThread { onMain.set() }
            sampled.fulfill()
        }
        monitor.start()
        wait(for: [sampled], timeout: 5)
        monitor.stop()
        XCTAssertFalse(onMain.value)
    }

    func testQuickResumeBackoffDoublesAndResets() {
        var b = QuickResumeBackoff(baseCooldown: 120)
        XCTAssertTrue(b.allows(now: 0))
        b.recordFailure(now: 100)
        XCTAssertFalse(b.allows(now: 219))
        XCTAssertTrue(b.allows(now: 220))
        b.recordFailure(now: 220)
        XCTAssertFalse(b.allows(now: 459))
        XCTAssertTrue(b.allows(now: 460))
        for _ in 0..<10 { b.recordFailure(now: 1000) }
        XCTAssertFalse(b.allows(now: 1599))
        XCTAssertTrue(b.allows(now: 1600), "cooldown is capped at 10 minutes")
        b.recordSuccess()
        XCTAssertTrue(b.allows(now: 1000))
    }

    func testQuickResumeCaptureTimeoutLeavesBackgroundBudget() {
        XCTAssertLessThanOrEqual(IOSGameSessionController.quickResumeCaptureTimeout, 5)
        XCTAssertGreaterThan(IOSGameSessionController.quickResumeRetryCooldown, 60)
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func set() { lock.lock(); flag = true; lock.unlock() }
}
