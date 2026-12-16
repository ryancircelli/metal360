// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI
import UniformTypeIdentifiers

/// Plain-text document handed to `.fileExporter` (Save to Files → iCloud Drive → Metal360 → Logs).
public struct DiagnosticTextDocument: FileDocument {
    public static let readableContentTypes: [UTType] = [.plainText]
    public var text: String

    public init(text: String) {
        self.text = text
    }

    public init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        text = String(decoding: data, as: UTF8.self)
    }

    public func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

/// One-tap "Save Log to iCloud / Files" button plus a ShareLink (AirDrop, Mail, ...).
/// Works with Feather/ad-hoc signing: the system document picker needs no iCloud entitlement.
public struct DiagnosticExportControls: View {
    @ObservedObject public var viewModel: BladesLauncherViewModel
    public var title: String
    @State private var document: DiagnosticTextDocument?
    @State private var filename = "metal360-diagnostics.txt"
    @State private var showExporter = false
    @State private var shareURL: URL?

    public init(viewModel: BladesLauncherViewModel, title: String = "Save Log to iCloud / Files") {
        self.viewModel = viewModel
        self.title = title
    }

    public var body: some View {
        HStack(spacing: 10) {
            BladeActionButton(
                title,
                systemImage: "icloud.and.arrow.up",
                accent: BladesTheme.accent(for: .settings),
                isDisabled: viewModel.diagnostics == nil
            ) {
                guard let url = viewModel.makeDiagnosticExport(),
                      let text = try? String(contentsOf: url, encoding: .utf8)
                else { return }
                shareURL = url
                filename = url.lastPathComponent
                document = DiagnosticTextDocument(text: text)
                showExporter = true
            }
            if let shareURL {
                ShareLink(item: shareURL) {
                    Label("Share", systemImage: "square.and.arrow.up")
                        .font(BladesTheme.font(13, .bold))
                        .foregroundStyle(Color.white)
                        .aeroText()
                }
            }
        }
        .fileExporter(
            isPresented: $showExporter,
            document: document,
            contentType: .plainText,
            defaultFilename: filename
        ) { result in
            switch result {
            case .success(let url):
                viewModel.statusMessage = "Saved \(url.lastPathComponent)"
                viewModel.diagnostics?.log("diagnostics exported to \(url.path)", category: "export")
            case .failure(let error):
                viewModel.errorMessage = "Log export failed: \(error.localizedDescription)"
            }
        }
        .onAppear {
            if shareURL == nil, viewModel.diagnostics != nil {
                shareURL = viewModel.makeDiagnosticExport()
            }
        }
    }
}

/// Monospaced tail of a log (last N lines).
struct DiagnosticTailView: View {
    let lines: [String]
    var maxHeight: CGFloat = 170

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(line.contains("FATAL") || line.contains("FAILED") || line.localizedCaseInsensitiveContains("error")
                                             ? Color.orange : BladesTheme.textSecondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(index)
                    }
                    if lines.isEmpty {
                        Text("(log is empty)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(BladesTheme.textSecondary)
                    }
                }
                .padding(8)
            }
            .frame(maxHeight: maxHeight)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.black.opacity(0.55)))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
            .onAppear { proxy.scrollTo(lines.count - 1, anchor: .bottom) }
        }
    }
}

/// Games-blade banner shown after a crash in the previous run or a failed launch.
public struct DiagnosticFailureCard: View {
    @ObservedObject public var viewModel: BladesLauncherViewModel
    public let report: DiagnosticFailureReport

    public init(viewModel: BladesLauncherViewModel, report: DiagnosticFailureReport) {
        self.viewModel = viewModel
        self.report = report
    }

    public var body: some View {
        BladeCard(accent: .orange, isHighlighted: true) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(report.title, systemImage: "exclamationmark.triangle.fill")
                        .font(BladesTheme.font(15, .bold))
                        .foregroundStyle(Color.orange)
                        .lineLimit(2)
                    Spacer()
                    Button {
                        viewModel.dismissFailureReport()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(BladesTheme.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss")
                }
                if let marker = report.crashMarker {
                    Text(marker.split(separator: "\n").prefix(3).joined(separator: " • "))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(BladesTheme.textSecondary)
                }
                Text("Last \(report.tailLines.count) log lines\(report.logURL.map { " — \($0.lastPathComponent)" } ?? ""):")
                    .font(BladesTheme.font(11, .semibold))
                    .foregroundStyle(BladesTheme.textSecondary)
                DiagnosticTailView(lines: report.tailLines, maxHeight: 150)
                DiagnosticExportControls(viewModel: viewModel, title: "Send / Save Log to iCloud")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Sheet opened from the header diagnostics button.
public struct DiagnosticsSheet: View {
    @ObservedObject public var viewModel: BladesLauncherViewModel

    public init(viewModel: BladesLauncherViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("Diagnostics", systemImage: "stethoscope")
                        .font(BladesTheme.font(18, .bold))
                        .foregroundStyle(BladesTheme.textPrimary)
                        .aeroText()
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    BladeActionButton("Done", systemImage: "checkmark", accent: BladesTheme.accent(for: .settings), isPrimary: false) {
                        viewModel.showDiagnosticsSheet = false
                    }
                }
                BladeCard(accent: BladesTheme.accent(for: .settings)) {
                    VStack(alignment: .leading, spacing: 10) {
                        if let store = viewModel.diagnostics {
                            Text("Current log: \(store.currentLogURL?.lastPathComponent ?? DiagnosticLogStore.latestLogName). Use Save or Share below to get a copy.")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(BladesTheme.textSecondary)
                        } else {
                            Text("Diagnostic logging is not active in this build.")
                                .font(BladesTheme.font(12))
                                .foregroundStyle(BladesTheme.textSecondary)
                        }
                        if let snapshot = viewModel.diagnosticsSnapshot {
                            Text(snapshot.title)
                                .font(BladesTheme.font(13, .semibold))
                                .foregroundStyle(snapshot.crashMarker != nil ? Color.orange : BladesTheme.textPrimary)
                            DiagnosticTailView(lines: snapshot.tailLines, maxHeight: 320)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                DiagnosticExportControls(viewModel: viewModel)
                if let store = viewModel.diagnostics {
                    CrashReportSectionView(
                        store: CrashBreadcrumbStore(logDirectory: store.logsDirectory),
                        accent: BladesTheme.accent(for: .settings)
                    )
                }
                DiagnosticsServerSection(diagnostics: viewModel.diagnostics, onAssetReceived: { viewModel.refreshLibrary() })
            }
            .padding(18)
        }
        .aeroBackdrop(.settings)
    }
}
