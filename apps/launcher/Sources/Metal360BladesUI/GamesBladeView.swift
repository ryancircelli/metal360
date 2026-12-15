// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// Games blade: the selected game as a hero with one Play button, a cover-art shelf, and the single "+ Import" tile.
public struct GamesBladeView: View {
    @ObservedObject public var viewModel: BladesLauncherViewModel
    private let isWide: Bool
    private let isCompact: Bool
    @State private var importTarget: ImportTarget?
    private let accent = BladesTheme.accent(for: .games)

    private struct ImportTarget: Identifiable {
        let gameID: String?
        var id: String { gameID ?? "-" }
    }

    public init(viewModel: BladesLauncherViewModel, isWide: Bool = false, isCompact: Bool = true) {
        self.viewModel = viewModel
        self.isWide = isWide
        self.isCompact = isCompact
    }

    /// The game the hero shows: the focused shelf tile, or the last selected game when "+ Import" is focused.
    private var heroGame: GameEntry? {
        let games = viewModel.games
        if viewModel.gamesCardIndex < games.count { return games[viewModel.gamesCardIndex] }
        return viewModel.selectedGame
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            QuickResumeBannerView(viewModel: viewModel, style: .pill)
            if viewModel.games.isEmpty {
                emptyLibrary
            } else if isWide {
                HStack(alignment: .top, spacing: 20) {
                    if let game = heroGame { hero(game) }
                    shelf.frame(maxWidth: .infinity)
                }
            } else {
                if let game = heroGame { hero(game) }
                shelf
            }
        }
        .sheet(item: $importTarget) { target in
            ImportSheetView(viewModel: viewModel, gameID: target.gameID)
                .preferredColorScheme(.dark)
                #if os(macOS)
                .frame(minWidth: 520, minHeight: 520)
                #endif
        }
    }

    // MARK: Hero

    private func hero(_ game: GameEntry) -> some View {
        let ready = Self.canPlay(game)
        return VStack(alignment: .leading, spacing: 12) {
            // Mid-width layouts (iPad portrait) get a wider crop so the shelf stays on screen.
            Color.clear
                .aspectRatio(isWide || isCompact ? 16 / 9 : 2.4, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .overlay(GameCoverView(game: game, bookmarksDirectory: viewModel.iosLayout?.bookmarksRootURL))
                .overlay(alignment: .bottomLeading) {
                    LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .center, endPoint: .bottom)
                }
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(game.displayName)
                            .font(.system(size: 22, weight: .heavy, design: .rounded))
                            .foregroundStyle(Color.white)
                            .lineLimit(2)
                        Text(detailLine(for: game))
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.white.opacity(0.80))
                            .lineLimit(1)
                    }
                    .padding(14)
                }
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(LinearGradient(colors: [accent.opacity(0.9), Color.white.opacity(0.10)], startPoint: .top, endPoint: .bottom), lineWidth: 1.25)
                )
                .shadow(color: accent.opacity(0.25), radius: 14)

            HStack(spacing: 10) {
                if ready {
                    BladeActionButton("Play", systemImage: "play.fill", accent: accent, fillsWidth: true) {
                        viewModel.launchGame(game, saveState: nil)
                    }
                    .accessibilityLabel("Play \(game.displayName)")
                } else {
                    BladeActionButton("Add Game Archive", systemImage: "plus", accent: accent, isDisabled: viewModel.isImporting, fillsWidth: true) {
                        importTarget = ImportTarget(gameID: game.gameID)
                    }
                }
                BladeActionButton("Manage", systemImage: "slider.horizontal.3", accent: accent, isPrimary: false) {
                    viewModel.openGameSettings(for: game)
                }
                .fixedSize()
                .accessibilityLabel("Manage \(game.displayName)")
            }
        }
        .frame(maxWidth: isWide ? 460 : .infinity)
    }

    private func detailLine(for game: GameEntry) -> String {
        var parts: [String] = []
        if let badge = viewModel.saveStatusBadge(for: game) { parts.append(badge) }
        if let size = game.m360Metadata?.totalSize, size > 0 { parts.append(M360ArchiveMetadata.formatByteCount(size)) }
        if !Self.canPlay(game) { parts.append("Needs its game archive") }
        return parts.isEmpty ? "v\(game.version)" : parts.joined(separator: " · ")
    }

    /// iOS modules need their `.m360`; macOS bundles and embedded modules always open.
    static func canPlay(_ game: GameEntry) -> Bool {
        #if os(iOS)
        return game.source.isReadyToLaunch
        #else
        if case .iOSModule = game.source { return true }
        return game.source.isReadyToLaunch
        #endif
    }

    // MARK: Shelf

    private var shelf: some View {
        VStack(alignment: .leading, spacing: 10) {
            BladeSectionHeader(title: "Library", trailing: "\(viewModel.games.count) game\(viewModel.games.count == 1 ? "" : "s")")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: isWide ? 120 : 96), spacing: 12)], alignment: .leading, spacing: 14) {
                ForEach(Array(viewModel.games.enumerated()), id: \.element.id) { index, game in
                    tile(game, index: index)
                }
                importTile
            }
        }
    }

    private func tile(_ game: GameEntry, index: Int) -> some View {
        let selected = viewModel.gamesCardIndex == index
        return Button {
            viewModel.selectCard(at: index)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Color.clear
                    .aspectRatio(3 / 4, contentMode: .fit)
                    .overlay(GameCoverView(game: game, bookmarksDirectory: viewModel.iosLayout?.bookmarksRootURL))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(selected ? accent : Color.white.opacity(0.14), lineWidth: selected ? 2.5 : 1)
                    )
                    .shadow(color: selected ? accent.opacity(0.6) : .black.opacity(0.4), radius: selected ? 10 : 4)
                    .overlay(alignment: .topTrailing) {
                        if !Self.canPlay(game) {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(Color.orange)
                                .padding(6)
                                .accessibilityHidden(true)
                        }
                    }
                Text(game.displayName)
                    .font(.system(size: 12, weight: selected ? .bold : .semibold, design: .rounded))
                    .foregroundStyle(selected ? BladesTheme.textPrimary : BladesTheme.textSecondary)
                    .lineLimit(1)
            }
            .scaleEffect(selected ? 1.0 : 0.96)
            .animation(.spring(response: 0.3, dampingFraction: 0.8), value: selected)
        }
        .buttonStyle(BladePressStyle())
        .accessibilityLabel(game.displayName)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var importTile: some View {
        let selected = viewModel.gamesCardIndex == viewModel.games.count
        return Button {
            viewModel.selectCard(at: viewModel.games.count)
            importTarget = ImportTarget(gameID: nil)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white.opacity(0.04))
                    .aspectRatio(3 / 4, contentMode: .fit)
                    .overlay(
                        VStack(spacing: 6) {
                            Image(systemName: "plus")
                                .font(.system(size: 26, weight: .bold))
                            Text("Import")
                                .font(.system(size: 13, weight: .bold, design: .rounded))
                        }
                        .foregroundStyle(accent)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(selected ? accent : accent.opacity(0.45), style: StrokeStyle(lineWidth: selected ? 2.5 : 1.25, dash: selected ? [] : [6, 4]))
                    )
                Text(viewModel.isImporting ? "Importing…" : "Add a game")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(BladesTheme.textSecondary)
                    .lineLimit(1)
            }
        }
        .buttonStyle(BladePressStyle())
        .accessibilityLabel("Import a game")
    }

    // MARK: Empty library

    private var emptyLibrary: some View {
        VStack(spacing: 14) {
            Image(systemName: "opticaldisc")
                .font(.system(size: 54, weight: .light))
                .foregroundStyle(accent)
                .shadow(color: accent.opacity(0.7), radius: 12)
                .padding(.top, 24)
            Text("Your library is empty")
                .font(.system(size: 22, weight: .heavy, design: .rounded))
                .foregroundStyle(BladesTheme.textPrimary)
            #if os(iOS)
            Text("Add a .m360 game archive from Files, a link, or your Mac over Wi-Fi.")
            #else
            Text("Metal360 looks for game bundles in \(viewModel.settings.launchersDirectoryPath).")
            #endif
            BladeActionButton(viewModel.isImporting ? "Importing…" : "Import a Game", systemImage: "plus", accent: accent, isDisabled: viewModel.isImporting) {
                importTarget = ImportTarget(gameID: nil)
            }
            .fixedSize()
            .padding(.bottom, 24)
        }
        .font(.system(size: 14))
        .foregroundStyle(BladesTheme.textSecondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }
}
