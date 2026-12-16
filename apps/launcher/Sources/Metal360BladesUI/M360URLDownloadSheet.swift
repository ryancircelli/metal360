// SPDX-License-Identifier: 0BSD

#if os(iOS)
import Metal360LauncherCore
import SwiftUI
import UIKit

/// "Download from URL": streams a `.m360` from any http(s) server straight into
/// `Documents/Metal360/Games/`, bypassing the Files picker. Routing happens in the normal importer by `title_id`.
@MainActor
final class M360URLDownloadModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case inspecting
        case choosing([URL])
        case downloading(String)
        case failed(String)
    }

    static let lastURLDefaultsKey = "io.metal360.download.lastURL"

    @Published var urlText: String
    @Published var phase: Phase = .idle
    @Published var progress: M360URLDownloader.Progress?

    private weak var viewModel: BladesLauncherViewModel?
    private let layout: Metal360IOSLayout
    private let diagnostics: DiagnosticLogStore?
    private var downloader: M360URLDownloader?
    private var inspectTask: Task<Void, Never>?
    var onClose: () -> Void = {}

    init(viewModel: BladesLauncherViewModel, layout: Metal360IOSLayout, diagnostics: DiagnosticLogStore?) {
        self.viewModel = viewModel
        self.layout = layout
        self.diagnostics = diagnostics
        urlText = UserDefaults.standard.string(forKey: Self.lastURLDefaultsKey) ?? ""
    }

    var isBusy: Bool {
        switch phase {
        case .inspecting, .downloading: return true
        default: return false
        }
    }

    func go() {
        guard let url = M360RemoteImport.normalizedURL(from: urlText) else {
            phase = .failed(M360RemoteImportError.invalidURL(urlText).localizedDescription)
            return
        }
        UserDefaults.standard.set(url.absoluteString, forKey: Self.lastURLDefaultsKey)
        urlText = url.absoluteString
        phase = .inspecting
        diagnostics?.log("url-import inspect \(url.absoluteString)", category: "download")
        inspectTask = Task { [weak self] in
            do {
                let result = try await M360RemoteImport.inspect(url)
                guard let self, !Task.isCancelled else { return }
                if result.kind == .archive, let archive = result.links.first {
                    self.download(archive)
                } else {
                    self.diagnostics?.log("url-import page lists \(result.links.count) .m360 link(s)", category: "download")
                    self.phase = .choosing(result.links)
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.diagnostics?.log("url-import inspect failed: \(error.localizedDescription)", category: "download")
                self.phase = .failed(error.localizedDescription)
            }
        }
    }

    func download(_ url: URL) {
        let name = M360RemoteImport.displayName(for: url)
        phase = .downloading(name)
        progress = nil
        diagnostics?.log("url-import download start \(url.absoluteString)", category: "download")
        UIApplication.shared.isIdleTimerDisabled = true
        let downloader = M360URLDownloader(
            stagingDirectory: layout.gamesRootURL,
            onProgress: { [weak self] progress in
                Task { @MainActor in self?.progress = progress }
            },
            onComplete: { [weak self] result in
                Task { @MainActor in self?.finish(result, name: name) }
            }
        )
        self.downloader = downloader
        downloader.start(url)
    }

    func cancel() {
        inspectTask?.cancel()
        inspectTask = nil
        if downloader != nil {
            diagnostics?.log("url-import cancelled by user", category: "download")
        }
        downloader?.cancel()
        downloader = nil
        UIApplication.shared.isIdleTimerDisabled = false
        phase = .idle
        progress = nil
    }

    private func finish(_ result: Result<URL, Error>, name: String) {
        guard downloader != nil else { return } // cancelled
        downloader = nil
        UIApplication.shared.isIdleTimerDisabled = false
        switch result {
        case .success(let staged):
            diagnostics?.log("url-import downloaded \(name) -> \(staged.lastPathComponent); importing", category: "download")
            viewModel?.importFromFiles(
                .success([staged]),
                context: .games(gameID: nil),
                folderMode: .copyToLocal,
                discardSourcesOnFailure: true
            )
            onClose()
        case .failure(let error):
            diagnostics?.log("url-import download failed \(name): \(error.localizedDescription)", category: "download")
            phase = .failed("Download of \(name) failed: \(error.localizedDescription)")
        }
    }
}

struct M360URLDownloadSheet: View {
    @ObservedObject var model: M360URLDownloadModel
    private let accent = BladesTheme.accent(for: .games)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    BladeCard(accent: accent) {
                        VStack(alignment: .leading, spacing: 12) {
                            TextField("http://192.168.1.10:8000/", text: $model.urlText)
                                .textFieldStyle(.roundedBorder)
                                .keyboardType(.URL)
                                .textContentType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .disabled(model.isBusy)
                                .onSubmit { model.go() }
                            BladeActionButton(
                                model.phase == .inspecting ? "Checking…" : "Continue",
                                systemImage: "arrow.right.circle.fill",
                                accent: accent,
                                isDisabled: model.isBusy || model.urlText.trimmingCharacters(in: .whitespaces).isEmpty,
                                fillsWidth: true
                            ) { model.go() }
                            Text("Paste a link to a .m360 file, or to a server page that lists .m360 files. The file streams straight to On My iPhone › Metal360 › Games and is matched to its game automatically.")
                                .font(BladesTheme.font(12))
                                .foregroundStyle(BladesTheme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    switch model.phase {
                    case .choosing(let links):
                        BladeSectionHeader(title: "Archives on this page")
                        BladeGroup {
                            ForEach(links, id: \.absoluteString) { link in
                                BladeRow(icon: "arrow.down.circle", tint: accent,
                                         title: M360RemoteImport.displayName(for: link)) {
                                    model.download(link)
                                }
                            }
                        }
                    case .downloading(let name):
                        BladeSectionHeader(title: "Downloading \(name)")
                        BladeCard(accent: accent, isHighlighted: true) {
                            VStack(alignment: .leading, spacing: 12) {
                                progressView
                                BladeActionButton("Cancel Download", systemImage: "xmark", accent: .red, isPrimary: false) { model.cancel() }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    case .failed(let message):
                        BladeCard(accent: .orange) {
                            Label(message, systemImage: "exclamationmark.triangle.fill")
                                .font(BladesTheme.font(14, .semibold))
                                .foregroundStyle(Color.orange)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    case .idle, .inspecting:
                        EmptyView()
                    }
                }
                .padding(16)
            }
            .aeroSheet(.games, title: "Download from URL") {
                AeroDoneButton(title: "Close") {
                    model.cancel()
                    model.onClose()
                }
            } trailing: {
            }
        }
    }

    @ViewBuilder
    private var progressView: some View {
        let progress = model.progress
        if let fraction = progress?.fraction {
            AeroProgressBar(value: fraction, accent: accent)
        } else {
            ProgressView().tint(accent)
        }
        Text(progressLabel(progress))
            .font(.system(size: 13, weight: .medium, design: .monospaced))
            .foregroundStyle(BladesTheme.textSecondary)
    }

    private func progressLabel(_ progress: M360URLDownloader.Progress?) -> String {
        guard let progress else { return "Connecting…" }
        let received = ByteCountFormatter.string(fromByteCount: progress.receivedBytes, countStyle: .file)
        let speed = String(format: "%.1f MB/s", progress.bytesPerSecond / 1_000_000)
        guard progress.expectedBytes > 0 else { return "\(received) • \(speed)" }
        let total = ByteCountFormatter.string(fromByteCount: progress.expectedBytes, countStyle: .file)
        return "\(received) of \(total) • \(speed)"
    }
}

/// Presents the download sheet through UIKit so it also works on top of the Game Settings sheet
/// (SwiftUI can't stack a second `.sheet` from the same root).
@MainActor
enum M360URLDownloadSheetPresenter {
    static func present(viewModel: BladesLauncherViewModel, layout: Metal360IOSLayout, diagnostics: DiagnosticLogStore?) {
        let model = M360URLDownloadModel(viewModel: viewModel, layout: layout, diagnostics: diagnostics)
        let host = UIHostingController(rootView: M360URLDownloadSheet(model: model))
        // Swipe-to-dismiss would orphan a running download, so the sheet closes only via Close/finish.
        host.isModalInPresentation = true
        model.onClose = { [weak host] in host?.dismiss(animated: true) }
        IOSDocumentPickerPresenter.presentWhenSettled(host, label: "url-download", diagnostics: diagnostics) { [weak viewModel] reason in
            viewModel?.errorMessage = "Couldn't open Download from URL (\(reason))."
        }
    }
}
#endif
