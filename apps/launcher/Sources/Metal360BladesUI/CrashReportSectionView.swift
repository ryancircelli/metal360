// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Diagnostics card: last captured crash breadcrumb plus the memory-pressure counter.
/// Mount with `CrashReportSectionView(store: CrashBreadcrumbStore(logDirectory: logsDir), accent: accent)`.
public struct CrashReportSectionView: View {
    private let store: CrashBreadcrumbStore
    private let monitor: MemoryPressureMonitor
    private let accent: Color
    @State private var report: CrashBreadcrumbReport?
    @State private var pressureCount = 0

    public init(store: CrashBreadcrumbStore, monitor: MemoryPressureMonitor = .shared, accent: Color) {
        self.store = store
        self.monitor = monitor
        self.accent = accent
    }

    public var body: some View {
        BladeCard(accent: accent) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Crash & Memory")
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)
                if let report {
                    Text(report.formatted)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(BladesTheme.textSecondary)
                        .lineLimit(14)
                    HStack(spacing: 10) {
                        BladeActionButton("Copy Crash Log", systemImage: "doc.on.doc", accent: accent) {
                            copy(report.rawText)
                        }
                        BladeActionButton("Clear", systemImage: "trash", accent: accent, isPrimary: false) {
                            store.acknowledge()
                            refresh()
                        }
                    }
                } else {
                    Text("No crash recorded by the previous run.")
                        .font(.system(size: 13, design: .rounded))
                        .foregroundStyle(BladesTheme.textSecondary)
                }
                Text("Memory-pressure events this session: \(pressureCount)")
                    .font(.system(size: 13, design: .rounded))
                    .foregroundStyle(BladesTheme.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear(perform: refresh)
    }

    private func refresh() {
        report = store.pendingReport()
        pressureCount = monitor.warningCount
    }

    private func copy(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
