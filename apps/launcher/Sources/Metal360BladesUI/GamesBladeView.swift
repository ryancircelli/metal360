// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

#if os(macOS)
import AppKit
#endif

/// Blade 1: Games Library carousel/grid, title metadata inspector, and Solo / Split Screen launch actions.
public struct GamesBladeView: View {
    @ObservedObject public var viewModel: BladesLauncherViewModel
    @ObservedObject private var library = LibraryMetadataStore.shared
    private let accent = BladesTheme.accent(for: .games)

    public init(viewModel: BladesLauncherViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            QuickResumeBannerView(viewModel: viewModel)
            if let report = viewModel.failureReport {
                DiagnosticFailureCard(viewModel: viewModel, report: report)
            }
            if viewModel.games.isEmpty {
                emptyLibraryCard
            } else {
                let shown = library.sortAndFilter(viewModel.games)
                LibraryFilterBarView(store: library, totalCount: viewModel.games.count, filteredCount: shown.count)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        // Selection stays an index into `viewModel.games`; only the display order changes.
                        ForEach(shown) { game in
                            gameTile(game, isSelected: game.id == viewModel.selectedGame?.id)
                                .onTapGesture {
                                    guard let index = viewModel.games.firstIndex(where: { $0.id == game.id }) else { return }
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        viewModel.selectedGameIndex = index
                                        viewModel.selectedSaveStateIndex = 0
                                    }
                                }
                        }
                    }
                    .padding(.vertical, 4)
                }
                if shown.isEmpty {
                    Text("No games match this filter.")
                        .font(.system(size: 13, design: .rounded))
                        .foregroundStyle(BladesTheme.textSecondary)
                }

                if let game = viewModel.selectedGame {
                    selectedGameInspector(game)
                }
            }
            Spacer(minLength: 0)
        }
    }

    #if os(iOS)
    private var importButton: some View {
        HStack(spacing: 8) {
            BladeActionButton(
                viewModel.isImporting ? "Importing…" : "Import Game (.m360)",
                systemImage: "opticaldisc.fill",
                accent: BladesTheme.accent(for: .saveStates),
                isPrimary: true,
                isDisabled: viewModel.isImporting
            ) {
                viewModel.triggerM360Import(context: .games(gameID: nil))
            }
            BladeActionButton(
                "Link In-Place (.m360)",
                systemImage: "link",
                accent: BladesTheme.accent(for: .saveStates),
                isPrimary: false,
                isDisabled: viewModel.isImporting
            ) {
                viewModel.triggerM360LinkImport(context: .games(gameID: nil))
            }
            BladeActionButton(
                "Download from URL…",
                systemImage: "network",
                accent: BladesTheme.accent(for: .saveStates),
                isPrimary: false,
                isDisabled: viewModel.isImporting
            ) {
                viewModel.triggerURLDownload()
            }
            BladeActionButton(
                "Import .rexsp",
                systemImage: "doc.badge.plus",
                accent: BladesTheme.accent(for: .saveStates),
                isPrimary: false,
                isDisabled: viewModel.isImporting
            ) {
                viewModel.triggerSaveImport(context: .games(gameID: viewModel.selectedGame?.gameID))
            }
        }
    }
    #endif

    private func gameTile(_ game: GameEntry, isSelected: Bool) -> some View {
        BladeCard(accent: accent, isHighlighted: isSelected) {
            VStack(alignment: .leading, spacing: 10) {
                ZStack(alignment: .bottomLeading) {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(BladesTheme.coverGradient(for: game.gameID))
                        .frame(width: 196, height: 112)
                        .overlay(coverArtwork(for: game))
                        .overlay(alignment: .topTrailing) {
                            Button {
                                viewModel.openGameSettings(for: game)
                            } label: {
                                Image(systemName: "gearshape.fill")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(Color.white)
                                    .frame(width: 30, height: 30)
                                    .background(Circle().fill(Color.black.opacity(0.55)))
                                    .overlay(Circle().strokeBorder(Color.white.opacity(0.24), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .padding(6)
                            .help("Game Settings for \(game.displayName)")
                            .accessibilityLabel("Game Settings for \(game.displayName)")
                        }

                    HStack(spacing: 6) {
                        Text(game.gameID.uppercased())
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.black.opacity(0.55)))
                        if game.isUniversalVMOnly {
                            Text("Zero-JIT VM")
                                .font(.system(size: 10, weight: .bold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(Color.purple.opacity(0.75)))
                        }
                        if !game.saveStates.isEmpty {
                            Label("\(game.saveStates.count)", systemImage: "tray.full.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(BladesTheme.accent(for: .saveStates).opacity(0.85)))
                        }
                    }
                    .foregroundStyle(Color.white)
                    .padding(8)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(game.displayName)
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(BladesTheme.textPrimary)
                        .lineLimit(1)
                    Text(game.m360Metadata?.badgeSummary ?? "v\(game.version) • \(game.titleKey)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(game.m360Metadata != nil ? accent : BladesTheme.textSecondary)
                        .lineLimit(1)
                    GameMetadataBadgeView(titleKey: game.titleKey, store: library, compact: true)
                }
            }
            .frame(width: 196)
        }
    }

    @ViewBuilder
    private func coverArtwork(for game: GameEntry) -> some View {
        if library.hasCustomCover(for: game.titleKey) {
            GameCoverImageView(titleKey: game.titleKey, store: library)
        } else {
            bundledArtwork(for: game)
        }
    }

    @ViewBuilder
    private func bundledArtwork(for game: GameEntry) -> some View {
        #if os(macOS)
        if case .macOSBundle(_, _, let iconURL) = game.source,
           let iconURL,
           let nsImage = NSImage(contentsOf: iconURL) {
            Image(nsImage: nsImage)
                .resizable()
                .scaledToFit()
                .frame(width: 64, height: 64)
                .shadow(color: .black.opacity(0.45), radius: 8, y: 4)
        } else {
            proceduralEmblem(for: game)
        }
        #else
        proceduralEmblem(for: game)
        #endif
    }

    private func proceduralEmblem(for game: GameEntry) -> some View {
        VStack(spacing: 4) {
            Image(systemName: "opticaldisc.fill")
                .font(.system(size: 32, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.85))
            Text("METAL360")
                .font(.system(size: 9, weight: .black, design: .rounded))
                .tracking(1.6)
                .foregroundStyle(Color.white.opacity(0.65))
        }
    }

    private func selectedGameInspector(_ game: GameEntry) -> some View {
        BladeCard(accent: accent, isHighlighted: false) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(game.displayName)
                            .font(.system(size: 22, weight: .bold, design: .rounded))
                            .foregroundStyle(BladesTheme.textPrimary)
                        Text("\(game.bundleIdentifier) • Support: \(game.titleKey)")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(BladesTheme.textSecondary)
                        if let m360 = game.m360Metadata {
                            Label(m360.badgeSummary, systemImage: "shippingbox.fill")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(accent)
                        }
                    }
                    Spacer()
                    statusChip(for: game)
                }

                if !game.buildStamp.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(game.buildStamp.keys.sorted().prefix(4), id: \.self) { key in
                                if let value = game.buildStamp[key] {
                                    Text("\(key): \(value)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(BladesTheme.textSecondary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.06)))
                                }
                            }
                        }
                    }
                }

                HStack(spacing: 12) {
                    #if os(iOS)
                    if !game.source.isReadyToLaunch {
                        BladeActionButton(
                            "Import Game (.m360)",
                            systemImage: "opticaldisc.fill",
                            accent: accent,
                            isPrimary: true,
                            isDisabled: viewModel.isImporting
                        ) {
                            viewModel.triggerM360Import(context: .games(gameID: game.gameID))
                        }
                    } else {
                        BladeActionButton(
                            "Play",
                            systemImage: "play.fill",
                            accent: accent,
                            isPrimary: true
                        ) {
                            viewModel.launchSelectedSolo(saveState: nil)
                        }
                    }
                    #else
                    BladeActionButton(
                        Self.isEmbeddedModule(game) ? "Play" : "Launch Solo",
                        systemImage: "play.fill",
                        accent: accent,
                        isPrimary: true,
                        isDisabled: !game.source.isReadyToLaunch && !Self.isEmbeddedModule(game)
                    ) {
                        viewModel.launchSelectedSolo(saveState: nil)
                    }
                    #endif

                    #if os(macOS)
                    BladeActionButton(
                        "Split Screen (\(viewModel.settings.splitScreen.copies)P)",
                        systemImage: "rectangle.split.2x2.fill",
                        accent: BladesTheme.accent(for: .splitScreen),
                        isPrimary: false
                    ) {
                        viewModel.selectBlade(.splitScreen)
                    }
                    #endif

                    if let latestSave = game.saveStates.first {
                        BladeActionButton(
                            "Resume '\(latestSave.name)'",
                            systemImage: "arrow.uturn.forward.circle.fill",
                            accent: BladesTheme.accent(for: .saveStates),
                            isPrimary: false
                        ) {
                            viewModel.launchSelectedSolo(saveState: latestSave)
                        }
                    }

                    BladeActionButton(
                        "Game Settings",
                        systemImage: "gearshape.fill",
                        accent: BladesTheme.accent(for: .settings),
                        isPrimary: false
                    ) {
                        viewModel.openGameSettings(for: game)
                    }
                }
            }
        }
    }

    /// Embedded iOS modules always open the host (which shows an assets banner when needed).
    static func isEmbeddedModule(_ game: GameEntry) -> Bool {
        if case .iOSModule = game.source { return true }
        return false
    }

    @ViewBuilder
    private func statusChip(for game: GameEntry) -> some View {
        switch game.source {
        case .macOSBundle:
            Label("macOS Bundle", systemImage: "macstudio.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(accent)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(accent.opacity(0.16)))
        case .iOSModule(_, _, _, let imported) where game.isUniversalVMOnly && imported:
            Label("Zero-JIT VM • Ready", systemImage: "cpu")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.purple)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.purple.opacity(0.16)))
        case .iOSModule(_, _, _, let imported):
            Label(imported ? "Assets Ready" : "Import Retail Assets", systemImage: imported ? "checkmark.circle.fill" : "folder.badge.plus")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(imported ? accent : Color.orange)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill((imported ? accent : Color.orange).opacity(0.16)))
        }
    }

    private var emptyLibraryCard: some View {
        BladeCard(accent: accent, isHighlighted: false) {
            VStack(alignment: .leading, spacing: 10) {
                Label("No Metal360 Titles Found", systemImage: "magnifyingglass.circle.fill")
                    .font(.system(size: 18, weight: .bold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)
                #if os(iOS)
                Text("Import a .m360 game archive (auto-routed by Title ID) or drop .m360 files into On My iPhone / Metal360/Assets/ via Files.")
                    .font(.system(size: 13))
                    .foregroundStyle(BladesTheme.textSecondary)
                #else
                Text("Scanning \(viewModel.settings.launchersDirectoryPath) for .app bundles containing Metal360Game metadata in Info.plist.")
                    .font(.system(size: 13))
                    .foregroundStyle(BladesTheme.textSecondary)
                #endif
                HStack(spacing: 12) {
                    BladeActionButton("Rescan Library", systemImage: "arrow.clockwise", accent: accent) {
                        viewModel.refreshLibrary()
                    }
                    BladeActionButton("Open Settings", systemImage: "slider.horizontal.3", accent: BladesTheme.accent(for: .settings), isPrimary: false) {
                        viewModel.selectBlade(.settings)
                    }
                    #if os(iOS)
                    importButton
                    #endif
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
