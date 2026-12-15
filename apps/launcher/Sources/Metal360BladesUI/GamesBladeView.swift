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

    /// Featured game card standing on the floor (with its reflection), then thumb-sized Play and Manage buttons.
    private func hero(_ game: GameEntry) -> some View {
        let ready = Self.canPlay(game)
        return VStack(alignment: .leading, spacing: 30) {
            // Portrait crops wide so the shelf stays on screen; tall widescreen (iPad, Mac) gives the art room.
            Color.clear
                .aspectRatio(isWide ? (isCompact ? 16 / 9 : 4 / 3) : (isCompact ? 2.0 : 2.4), contentMode: .fit)
                .frame(maxWidth: .infinity)
                .overlay(GameCoverView(game: game, bookmarksDirectory: viewModel.iosLayout?.bookmarksRootURL, showsTitle: false))
                .overlay {
                    // Darkens real cover art behind the title; the lime placeholder already has its dark band.
                    LinearGradient(stops: [
                        .init(color: .clear, location: 0.55),
                        .init(color: Color.black.opacity(0.35), location: 1),
                    ], startPoint: .top, endPoint: .bottom)
                }
                .aeroCard(selected: false)
                .floorReflection(depth: 0.2, opacity: 0.3)
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(game.displayName)
                            .font(BladesTheme.font(22, .semibold))
                            .lineLimit(1)
                        Text(detailLine(for: game))
                            .font(BladesTheme.font(12, .semibold))
                            .opacity(0.85)
                            .lineLimit(1)
                    }
                    .foregroundStyle(Color.white)
                    .aeroText()
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
                }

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
            // Row spacing leaves room for each tile's reflection on the floor.
            LazyVGrid(columns: [GridItem(.adaptive(minimum: isCompact ? 100 : 128), spacing: 12)], alignment: .leading, spacing: 24) {
                ForEach(Array(viewModel.games.enumerated()), id: \.element.id) { index, game in
                    tile(game, index: index)
                }
                importTile
            }
        }
    }

    /// Lime glass card with its name set in the dark footer band.
    private func tile(_ game: GameEntry, index: Int) -> some View {
        let selected = viewModel.gamesCardIndex == index
        return Button {
            viewModel.selectCard(at: index)
        } label: {
            Color.clear
                .aspectRatio(4 / 5, contentMode: .fit)
                .overlay(GameCoverView(game: game, bookmarksDirectory: viewModel.iosLayout?.bookmarksRootURL, showsTitle: false))
                .aeroCard(selected: selected)
                .floorReflection(depth: 0.16, opacity: 0.26)
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(game.displayName)
                            .font(BladesTheme.font(13, .bold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        if let meta = tileMeta(for: game) {
                            Text(meta)
                                .font(BladesTheme.font(10, .semibold))
                                .opacity(0.85)
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(Color.white)
                    .aeroText()
                    .padding(.horizontal, 9)
                    .padding(.bottom, 7)
                }
                .overlay(alignment: .topTrailing) {
                    if !Self.canPlay(game) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(Color.white, Color.orange)
                            .padding(7)
                            .accessibilityHidden(true)
                    }
                }
                .receding(from: viewModel.gamesCardIndex, at: index)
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

    /// Lime glass card with a big glossy plus, like the game cards beside it.
    private var importTile: some View {
        let selected = viewModel.gamesCardIndex == viewModel.games.count
        return Button {
            viewModel.selectCard(at: viewModel.games.count)
            importTarget = ImportTarget(gameID: nil)
        } label: {
            Color.clear
                .aspectRatio(4 / 5, contentMode: .fit)
                .overlay {
                    ZStack {
                        BladesTheme.coverGradient(for: "")
                        CardBokeh()
                        RadialGradient(colors: [Color.white.opacity(0.35), .clear], center: UnitPoint(x: 0.5, y: 0), startRadius: 0, endRadius: 160)
                        GeometryReader { geo in
                            AeroGlyph(symbol: "plus", size: min(min(geo.size.width, geo.size.height) * 0.42, 120), tilt: 0)
                                .frame(width: geo.size.width, height: geo.size.height * 0.74)
                        }
                    }
                }
                .aeroCard(selected: selected)
                .floorReflection(depth: 0.16, opacity: 0.26)
                .overlay(alignment: .bottomLeading) {
                    Text(viewModel.isImporting ? "Importing…" : "Import")
                        .font(BladesTheme.font(13, .bold))
                        .foregroundStyle(Color.white)
                        .aeroText()
                        .padding(.horizontal, 9)
                        .padding(.bottom, 8)
                }
                .receding(from: viewModel.gamesCardIndex, at: viewModel.games.count)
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
                .font(BladesTheme.font(22, .heavy))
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
        .font(BladesTheme.font(14, .medium))
        .foregroundStyle(Color.white)
        .aeroText()
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }
}

extension View {
    /// Tight-cornered glass card: glossy rim, grounded shadow, and a white outline with a glow when selected.
    func aeroCard(selected: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return clipShape(shape)
            .overlay(
                shape.strokeBorder(
                    selected ? AnyShapeStyle(Color.white)
                        : AnyShapeStyle(LinearGradient(colors: [Color.white.opacity(0.75), Color.white.opacity(0.12)], startPoint: .top, endPoint: .bottom)),
                    lineWidth: selected ? 2.5 : 1
                )
            )
            .shadow(color: selected ? BladesTheme.emeraldGlow.opacity(0.8) : .clear, radius: 8)
            .shadow(color: .black.opacity(0.32), radius: 10, y: 6)
    }
}

extension View {
    /// Cards beside the selected one turn away from it in perspective (text, art and reflection together), like a carousel.
    func receding(from selected: Int, at index: Int) -> some View {
        let offset = index - selected
        return modifier(AeroTurn(amount: offset == 0 ? 0 : (offset > 0 ? 0.6 : -0.6)))
    }
}
