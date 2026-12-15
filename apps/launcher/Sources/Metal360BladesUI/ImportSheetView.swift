// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// The one place to add a game: Files (copy or link), a download link, or a push from a Mac over Wi-Fi.
/// `gameID` routes the archive to that game; `nil` lets Metal360 match it by title.
struct ImportSheetView: View {
    @ObservedObject var viewModel: BladesLauncherViewModel
    let gameID: String?
    @Environment(\.dismiss) private var dismiss
    private let accent = BladesTheme.accent(for: .games)

    private var context: Metal360ImportContext { .games(gameID: gameID) }

    private var targetName: String? {
        gameID.flatMap { id in viewModel.games.first { $0.gameID == id }?.displayName }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(targetName.map { "Choose how to add the game archive for \($0)." }
                         ?? "Add a .m360 game archive. Metal360 matches it to the right game automatically.")
                        .font(.system(size: 14))
                        .foregroundStyle(BladesTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    #if os(iOS)
                    BladeSectionHeader(title: "From Files")
                    BladeGroup {
                        BladeRow(icon: "doc.on.doc.fill", tint: accent, title: "Copy from Files",
                                 subtitle: "Recommended. Keeps a copy on this device.") {
                            viewModel.triggerM360Import(context: context)
                        }
                        BladeRow(icon: "link", tint: accent, title: "Link in place",
                                 subtitle: "Plays from iCloud Drive or another folder without copying.") {
                            viewModel.triggerM360LinkImport(context: context)
                        }
                    }

                    BladeSectionHeader(title: "From the network")
                    BladeGroup {
                        BladeRow(icon: "arrow.down.circle.fill", tint: BladesTheme.cobalt, title: "Download from a link",
                                 subtitle: "A direct .m360 link or a page that lists them.") {
                            viewModel.triggerURLDownload()
                        }
                    }
                    BladeSectionHeader(title: "From your Mac over Wi-Fi")
                    DiagnosticsServerSection(diagnostics: viewModel.diagnostics, onAssetReceived: { viewModel.refreshLibrary() })
                    #else
                    BladeSectionHeader(title: "Library folder")
                    BladeGroup {
                        BladeRow(icon: "arrow.clockwise", tint: accent, title: "Rescan library",
                                 subtitle: viewModel.settings.launchersDirectoryPath) {
                            viewModel.refreshLibrary()
                        }
                    }
                    #endif

                    status
                }
                .padding(18)
            }
            .background(BladesTheme.canvasBackground.ignoresSafeArea())
            .navigationTitle(targetName == nil ? "Import a Game" : "Add Game Archive")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .tint(accent)
    }

    /// The picker runs on top of this sheet, so its result is shown here as well.
    @ViewBuilder private var status: some View {
        if viewModel.isImporting {
            HStack(spacing: 8) {
                ProgressView()
                Text("Importing…")
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(BladesTheme.textSecondary)
        } else if let error = viewModel.errorMessage {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.orange)
        } else if let message = viewModel.statusMessage {
            Text(message)
                .font(.system(size: 13))
                .foregroundStyle(BladesTheme.textSecondary)
        }
    }
}
