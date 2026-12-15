// SPDX-License-Identifier: 0BSD

import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if os(iOS)
import os
#endif

/// Can a zero-JIT universal VM keep up with this title on this device?
public enum HeadroomVerdict: String, Sendable {
    case feasible = "VM-Feasible (lock 30/60 FPS)"
    case borderline = "Borderline (light VM / frame-gen)"
    case needsAOT = "Needs AOT (heavy guest CPU)"

    public init(multiplier: Double) {
        self = multiplier >= 3.5 ? .feasible : (multiplier >= 2.0 ? .borderline : .needsAOT)
    }
}

/// One point-in-time reading of CPU, memory and thermal headroom.
public struct HeadroomSample: Equatable, Sendable {
    public var totalCpuPct: Double
    public var hottestThreadCpuPct: Double
    public var memoryFootprintMB: Double
    public var availableMemoryMB: Double
    public var thermalState: Int
    public var vmHeadroomMultiplier: Double { DeviceHeadroomMonitor.vmHeadroomMultiplier(hottestThreadCpuPct: hottestThreadCpuPct) }
    public var verdict: HeadroomVerdict { HeadroomVerdict(multiplier: vmHeadroomMultiplier) }
}

/// Rolling stats for one play session.
public struct HeadroomSessionStats: Equatable, Sendable {
    public private(set) var hotPcts: [Double] = []
    public private(set) var headrooms: [Double] = []
    public private(set) var peakMemoryMB: Double = 0
    public private(set) var maxThermalState: Int = 0

    public var sampleCount: Int { hotPcts.count }
    public var meanHotThreadPct: Double { hotPcts.isEmpty ? 0 : hotPcts.reduce(0, +) / Double(hotPcts.count) }
    public var p95HotThreadPct: Double { Self.percentile(hotPcts, 0.95) }
    public var medianVmHeadroom: Double { Self.percentile(headrooms, 0.5) }

    public mutating func add(_ s: HeadroomSample) {
        hotPcts.append(s.hottestThreadCpuPct)
        headrooms.append(s.vmHeadroomMultiplier)
        peakMemoryMB = max(peakMemoryMB, s.memoryFootprintMB)
        maxThermalState = max(maxThermalState, s.thermalState)
    }

    /// Nearest-rank percentile; 0 for an empty list.
    static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, max(0, Int((p * Double(sorted.count)).rounded(.up)) - 1))]
    }
}

/// Samples device headroom every 5 s while a title runs (Mach + Foundation only, no private APIs).
///
/// Each sample walks every thread of the process with `task_threads` + `thread_info` (30+ Mach traps), so it runs on a
/// background-QoS queue at a slow cadence. The 1 Hz FPS pill does not depend on it (see `IOSGameSessionController`).
public final class DeviceHeadroomMonitor: @unchecked Sendable {
    public static let sampleInterval: TimeInterval = 5.0
    /// One `[headroom]` log line per sample, so the diagnostics log keeps its old ~5 s line cadence.
    public static let logEverySamples = 1

    private let titleID: String
    private let diagnostics: DiagnosticLogStore?
    private let onSample: (@Sendable (HeadroomSample) -> Void)?
    private let interval: TimeInterval
    private let queue = DispatchQueue(label: "metal360.headroom", qos: .background)
    private var timer: DispatchSourceTimer?
    private var stats = HeadroomSessionStats()

    public init(
        titleID: String,
        diagnostics: DiagnosticLogStore?,
        interval: TimeInterval = DeviceHeadroomMonitor.sampleInterval,
        onSample: (@Sendable (HeadroomSample) -> Void)? = nil
    ) {
        self.titleID = titleID
        self.interval = max(0.01, interval)
        self.diagnostics = diagnostics
        self.onSample = onSample
    }

    public static func vmHeadroomMultiplier(hottestThreadCpuPct: Double) -> Double {
        min(25.0, max(0.5, 100.0 / max(hottestThreadCpuPct, 1.0)))
    }

    public func start() {
        queue.sync {
            guard timer == nil else { return }
            stats = HeadroomSessionStats()
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(Int(min(500, interval * 100))))
            t.setEventHandler { [weak self] in self?.tick() }
            timer = t
            t.resume()
        }
    }

    /// Stops sampling and logs the `[headroom-summary]` line (once).
    public func stop() {
        queue.sync {
            guard let t = timer else { return }
            t.cancel()
            timer = nil
            if stats.sampleCount > 0 {
                diagnostics?.log(Self.summaryLine(titleID: titleID, stats: stats), category: "headroom-summary")
            }
        }
    }

    private func tick() {
        guard let s = Self.sampleNow() else { return }
        stats.add(s)
        onSample?(s)
        if stats.sampleCount % Self.logEverySamples == 0 {
            diagnostics?.log(Self.sampleLine(titleID: titleID, sample: s), category: "headroom")
        }
    }

    // MARK: Log formatting

    static func sampleLine(titleID: String, sample s: HeadroomSample) -> String {
        "title=\(titleID) total_cpu=\(f1(s.totalCpuPct))% hot_thread=\(f1(s.hottestThreadCpuPct))% "
            + "vm_headroom=\(f1(s.vmHeadroomMultiplier))x mem=\(Int(s.memoryFootprintMB))MB "
            + "avail=\(Int(s.availableMemoryMB))MB thermal=\(s.thermalState) verdict=\(s.verdict.rawValue)"
    }

    static func summaryLine(titleID: String, stats s: HeadroomSessionStats) -> String {
        "title=\(titleID) samples=\(s.sampleCount) mean_hot=\(f1(s.meanHotThreadPct))% p95_hot=\(f1(s.p95HotThreadPct))% "
            + "median_vm_headroom=\(f1(s.medianVmHeadroom))x peak_mem=\(Int(s.peakMemoryMB))MB "
            + "max_thermal=\(s.maxThermalState) verdict=\(HeadroomVerdict(multiplier: s.medianVmHeadroom).rawValue)"
    }

    private static func f1(_ v: Double) -> String { String(format: "%.1f", v) }

    // MARK: Mach sampling

    /// Reads all threads of this process. Returns nil only if the thread list is unavailable.
    public static func sampleNow() -> HeadroomSample? {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return nil }
        defer {
            for i in 0..<Int(count) { mach_port_deallocate(mach_task_self_, list[i]) }
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list),
                          vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride))
        }
        var total = 0.0, hottest = 0.0
        for i in 0..<Int(count) {
            var info = thread_basic_info()
            var n = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) {
                    thread_info(list[i], thread_flavor_t(THREAD_BASIC_INFO), $0, &n)
                }
            }
            guard kr == KERN_SUCCESS, info.flags & TH_FLAGS_IDLE == 0 else { continue }
            let pct = Double(info.cpu_usage) / Double(TH_USAGE_SCALE) * 100
            total += pct
            hottest = max(hottest, pct)
        }

        var vm = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let vmKr = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount)
            }
        }
        let footprint = vmKr == KERN_SUCCESS ? Double(vm.phys_footprint) / 1_048_576 : 0
        #if os(iOS)
        let avail = Double(os_proc_available_memory()) / 1_048_576
        #else
        let avail = 0.0
        #endif
        return HeadroomSample(
            totalCpuPct: total, hottestThreadCpuPct: hottest, memoryFootprintMB: footprint,
            availableMemoryMB: avail, thermalState: ProcessInfo.processInfo.thermalState.rawValue)
    }
}

// MARK: - Diagnostics report

/// Aggregates `[headroom]` log lines into the table prepended to exported diagnostics.
public enum HeadroomReport {
    static func value(_ key: String, in line: Substring) -> Double? {
        guard let r = line.range(of: " \(key)=") else { return nil }
        let tail = line[r.upperBound...]
        let num = tail.prefix { $0.isNumber || $0 == "." || $0 == "-" }
        return Double(num)
    }

    static func title(in line: Substring) -> String? {
        guard let r = line.range(of: " title=") else { return nil }
        let t = line[r.upperBound...].prefix { $0 != " " }
        return t.isEmpty ? nil : String(t)
    }

    /// Table text for all periodic `[headroom]` samples in `logTexts`; nil when there are none.
    public static func summaryTable(logTexts: [String]) -> String? {
        struct Acc { var hot: [Double] = []; var headroom: [Double] = []; var mem = 0.0; var thermal = 0 }
        var byTitle: [String: Acc] = [:]
        for text in logTexts {
            for line in text.split(separator: "\n") where line.contains("[headroom] ") {
                guard let t = title(in: line), let hot = value("hot_thread", in: line),
                      let vm = value("vm_headroom", in: line) else { continue }
                var a = byTitle[t, default: Acc()]
                a.hot.append(hot)
                a.headroom.append(vm)
                a.mem = max(a.mem, value("mem", in: line) ?? 0)
                a.thermal = max(a.thermal, Int(value("thermal", in: line) ?? 0))
                byTitle[t] = a
            }
        }
        guard !byTitle.isEmpty else { return nil }
        var out = "===== Device Headroom & Universal-VM Feasibility =====\n"
        out += "title     samples  avg_hot%  p95_hot%  median_vm_x  peak_mem_MB  max_thermal  verdict\n"
        for (t, a) in byTitle.sorted(by: { $0.key < $1.key }) {
            let med = HeadroomSessionStats.percentile(a.headroom, 0.5)
            let avg = a.hot.reduce(0, +) / Double(a.hot.count)
            let p95 = HeadroomSessionStats.percentile(a.hot, 0.95)
            out += t.padding(toLength: 10, withPad: " ", startingAt: 0)
                + String(format: "%-9d%-10.1f%-10.1f%-13.1f%-13d%-13d", a.hot.count, avg, p95, med, Int(a.mem), a.thermal)
                + HeadroomVerdict(multiplier: med).rawValue + "\n"
        }
        return out
    }
}
