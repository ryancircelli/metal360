// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

extension BladesLauncherViewModel {
    /// iOS only: macOS titles run as their own processes and are never suspended by the launcher.
    var quickResumeStore: QuickResumeStore? {
        iosLayout.map { QuickResumeStore(supportRoot: $0.supportRootURL) }
    }

    /// The newest Quick Resume whose game is in the library (`gameID` limits it to one game).
    func quickResume(gameID: String? = nil) -> (entry: QuickResumeEntry, game: GameEntry)? {
        guard let store = quickResumeStore else { return nil }
        for entry in store.entries() where gameID == nil || entry.gameId == gameID {
            if let game = games.first(where: { $0.gameID == entry.gameId }) { return (entry, game) }
        }
        return nil
    }
}

/// "Quick Resume": jump straight back into the save point the app took when it last went to the background.
/// `.pill` is the one-line strip on the Games hub; `.card` is the full card on the Saves blade.
struct QuickResumeBannerView: View {
    enum Style { case card, pill }

    @ObservedObject var viewModel: BladesLauncherViewModel
    var gameID: String?
    var style: Style
    @State private var current: (entry: QuickResumeEntry, game: GameEntry)?

    private let accent = BladesTheme.accent(for: .games)

    init(viewModel: BladesLauncherViewModel, gameID: String? = nil, style: Style = .card) {
        self.viewModel = viewModel
        self.gameID = gameID
        self.style = style
        let initial = viewModel.isGameHostPresented ? nil : viewModel.quickResume(gameID: gameID)
        self._current = State(initialValue: initial)
    }

    var body: some View {
        Group {
            if let current {
                switch style {
                case .pill: pill(current)
                case .card: card(current)
                }
            }
        }
        .onAppear(perform: reload)
        .onChange(of: viewModel.isGameHostPresented) { _, _ in reload() }
        .onChange(of: viewModel.games) { _, _ in reload() }
    }

    private func pill(_ item: (entry: QuickResumeEntry, game: GameEntry)) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return Button { resume(item) } label: {
            HStack(spacing: 12) {
                GameCoverView(game: item.game, bookmarksDirectory: viewModel.iosLayout?.bookmarksRootURL, showsTitle: false)
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 9, weight: .black))
                            .foregroundStyle(Color.black)
                            .frame(width: 18, height: 18)
                            .background(Circle().fill(accent))
                            .shadow(color: accent.opacity(0.8), radius: 4)
                            .offset(x: 5, y: 5)
                    }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Quick Resume")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(BladesTheme.textPrimary)
                        .lineLimit(1)
                    Text("\(item.entry.displayName) · \(item.entry.savedAt.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)))")
                        .font(.system(size: 12))
                        .foregroundStyle(BladesTheme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                Image(systemName: "play.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(Color.black)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(accent))
                    .shadow(color: accent.opacity(0.6), radius: 6)
            }
            .padding(10)
            .background(shape.fill(accent.opacity(0.10)))
            .background(shape.fill(BladesTheme.gunmetal))
            .overlay(shape.strokeBorder(LinearGradient(colors: [accent.opacity(0.75), accent.opacity(0.18)], startPoint: .top, endPoint: .bottom), lineWidth: 1))
            .contentShape(shape)
        }
        .buttonStyle(BladePressStyle())
        .accessibilityLabel("Quick Resume \(item.entry.displayName)")
    }

    private func card(_ item: (entry: QuickResumeEntry, game: GameEntry)) -> some View {
        BladeCard(accent: accent, isHighlighted: true) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    bannerSummary(item)
                    Spacer(minLength: 8)
                    bannerActions(item)
                }
                VStack(alignment: .leading, spacing: 10) {
                    bannerSummary(item)
                    bannerActions(item)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func bannerSummary(_ item: (entry: QuickResumeEntry, game: GameEntry)) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "bolt.horizontal.circle.fill")
                .font(.system(size: 28))
                .foregroundStyle(accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Quick Resume")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)
                    .lineLimit(1)
                Text("\(item.entry.displayName) · saved \(item.entry.savedAt.formatted(.relative(presentation: .named)))")
                    .font(.system(size: 12))
                    .foregroundStyle(BladesTheme.textSecondary)
                    .lineLimit(1)
            }
        }
    }

    private func bannerActions(_ item: (entry: QuickResumeEntry, game: GameEntry)) -> some View {
        HStack(spacing: 8) {
            BladeActionButton("Resume", systemImage: "play.fill", accent: accent) { resume(item) }
                .fixedSize(horizontal: true, vertical: false)
            BladeActionButton("Dismiss", systemImage: "xmark", accent: accent, isPrimary: false) { dismiss(item) }
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func reload() {
        current = viewModel.isGameHostPresented ? nil : viewModel.quickResume(gameID: gameID)
    }

    private func resume(_ item: (entry: QuickResumeEntry, game: GameEntry)) {
        guard let store = viewModel.quickResumeStore else { return }
        viewModel.launchGame(item.game, saveState: store.saveState(for: item.entry))
    }

    private func dismiss(_ item: (entry: QuickResumeEntry, game: GameEntry)) {
        viewModel.quickResumeStore?.remove(gameID: item.entry.gameId)
        current = nil
        viewModel.refreshLibrary()
    }
}
