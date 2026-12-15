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
        VStack(alignment: .leading, spacing: 18) {
            if viewModel.games.isEmpty {
                QuickResumeBannerView(viewModel: viewModel, style: .pill)
                emptyLibrary
            } else if isWide {
                HStack(alignment: .top, spacing: 20) {
                    if let game = heroGame { hero(game).frame(maxWidth: 560) }
                    VStack(alignment: .leading, spacing: 16) {
                        QuickResumeBannerView(viewModel: viewModel, style: .pill)
                        shelf
                    }
                    .frame(maxWidth: .infinity)
                }
            } else {
                QuickResumeBannerView(viewModel: viewModel, style: .pill)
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

    /// Featured game card: cover art with its name, then thumb-sized Play and Manage buttons on graphite.
    private func hero(_ game: GameEntry) -> some View {
        let ready = Self.canPlay(game)
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            // Portrait crops wide so the shelf stays on screen; tall widescreen (iPad, Mac) gives the art room.
            Color.clear
                .aspectRatio(isWide ? (isCompact ? 16 / 9 : 4 / 3) : (isCompact ? 2.0 : 2.4), contentMode: .fit)
                .frame(maxWidth: .infinity)
                .overlay(GameCoverView(game: game, bookmarksDirectory: viewModel.iosLayout?.bookmarksRootURL, showsTitle: false))
                .overlay {
                    LinearGradient(stops: [
                        .init(color: .clear, location: 0.35),
                        .init(color: Color.black.opacity(0.78), location: 1),
                    ], startPoint: .top, endPoint: .bottom)
                }
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(game.displayName)
                            .font(.system(size: 24, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.white)
                            .lineLimit(2)
                        Text(detailLine(for: game))
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.white.opacity(0.78))
                            .lineLimit(1)
                    }
                    .padding(16)
                }
                .clipped()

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
            .padding(12)
        }
        .background(BladesTheme.gunmetal)
        .clipShape(shape)
        .overlay(
            // Specular rim: bright where light catches the top edge, the hub colour down the sides.
            shape.strokeBorder(
                LinearGradient(colors: [Color.white.opacity(0.45), accent.opacity(0.55), Color.white.opacity(0.06)], startPoint: .top, endPoint: .bottom),
                lineWidth: 1.25
            )
        )
        .shadow(color: accent.opacity(0.22), radius: 18, y: 4)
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
            LazyVGrid(columns: [GridItem(.adaptive(minimum: isCompact ? 100 : 128), spacing: 12)], alignment: .leading, spacing: 12) {
                ForEach(Array(viewModel.games.enumerated()), id: \.element.id) { index, game in
                    tile(game, index: index)
                }
                importTile
            }
        }
    }

    /// Cover tile with its name set inside the art, bottom-left, like a live tile.
    private func tile(_ game: GameEntry, index: Int) -> some View {
        let selected = viewModel.gamesCardIndex == index
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return Button {
            viewModel.selectCard(at: index)
        } label: {
            Color.clear
                .aspectRatio(4 / 5, contentMode: .fit)
                .overlay(GameCoverView(game: game, bookmarksDirectory: viewModel.iosLayout?.bookmarksRootURL, showsTitle: false))
                .overlay {
                    LinearGradient(stops: [
                        .init(color: .clear, location: 0.45),
                        .init(color: Color.black.opacity(0.72), location: 1),
                    ], startPoint: .top, endPoint: .bottom)
                }
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(game.displayName)
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        if let meta = tileMeta(for: game) {
                            Text(meta)
                                .font(.system(size: 10, weight: .semibold, design: .rounded))
                                .foregroundStyle(Color.white.opacity(0.7))
                                .lineLimit(1)
                        }
                    }
                    .padding(10)
                }
                .overlay(alignment: .topTrailing) {
                    if !Self.canPlay(game) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(Color.orange)
                            .padding(7)
                            .accessibilityHidden(true)
                    }
                }
                .clipShape(shape)
                .overlay(
                    shape.strokeBorder(
                        selected
                            ? AnyShapeStyle(accent)
                            : AnyShapeStyle(LinearGradient(colors: [Color.white.opacity(0.28), Color.white.opacity(0.06)], startPoint: .top, endPoint: .bottom)),
                        lineWidth: selected ? 2.5 : 1
                    )
                )
                .shadow(color: selected ? accent.opacity(0.55) : .black.opacity(0.45), radius: selected ? 10 : 5, y: selected ? 0 : 3)
                .scaleEffect(selected ? 1.0 : 0.97)
                .animation(.spring(response: 0.3, dampingFraction: 0.8), value: selected)
        }
        .buttonStyle(BladePressStyle())
        .accessibilityLabel(game.displayName)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func tileMeta(for game: GameEntry) -> String? {
        if !Self.canPlay(game) { return "Needs archive" }
        if let badge = viewModel.saveStatusBadge(for: game) { return badge }
        if let size = game.m360Metadata?.totalSize, size > 0 { return M360ArchiveMetadata.formatByteCount(size) }
        return nil
    }

    /// Solid emerald tile, the one bright tile on the shelf.
    private var importTile: some View {
        let selected = viewModel.gamesCardIndex == viewModel.games.count
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return Button {
            viewModel.selectCard(at: viewModel.games.count)
            importTarget = ImportTarget(gameID: nil)
        } label: {
            shape
                .fill(LinearGradient(colors: [accent, Color(red: 0.05, green: 0.58, blue: 0.34)], startPoint: .topLeading, endPoint: .bottomTrailing))
                .aspectRatio(4 / 5, contentMode: .fit)
                .overlay {
                    Image(systemName: "plus")
                        .font(.system(size: 30, weight: .medium))
                        .foregroundStyle(Color.black.opacity(0.8))
                }
                .overlay(alignment: .bottomLeading) {
                    Text(viewModel.isImporting ? "Importing…" : "Import")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.black.opacity(0.85))
                        .padding(10)
                }
                .overlay(
                    shape.strokeBorder(selected ? Color.white : Color.white.opacity(0.35), lineWidth: selected ? 2.5 : 1)
                )
                .shadow(color: accent.opacity(selected ? 0.6 : 0.25), radius: selected ? 10 : 6)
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
