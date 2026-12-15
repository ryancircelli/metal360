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

/// "Quick Resume" card: jump straight back into the save point the app took when it last went to the background.
struct QuickResumeBannerView: View {
    @ObservedObject var viewModel: BladesLauncherViewModel
    var gameID: String?
    @State private var current: (entry: QuickResumeEntry, game: GameEntry)?

    private let accent = BladesTheme.accent(for: .games)

    init(viewModel: BladesLauncherViewModel, gameID: String? = nil) {
        self.viewModel = viewModel
        self.gameID = gameID
        let initial = viewModel.isGameHostPresented ? nil : viewModel.quickResume(gameID: gameID)
        self._current = State(initialValue: initial)
    }

    var body: some View {
        Group {
            if let current {
                BladeCard(accent: accent, isHighlighted: true) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 14) {
                            bannerSummary(current)
                            Spacer(minLength: 8)
                            bannerActions(current)
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            bannerSummary(current)
                            bannerActions(current)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
            }
        }
        .onAppear(perform: reload)
        .onChange(of: viewModel.isGameHostPresented) { _, _ in reload() }
        .onChange(of: viewModel.games) { _, _ in reload() }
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
