// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

/// Saves blade: Quick Resume, every savepoint, backup & sync, and per-game saves and achievements, in one place.
public struct SaveStatesBladeView: View {
    @ObservedObject public var viewModel: BladesLauncherViewModel
    @ObservedObject private var achievements = AchievementStore.shared
    private let isWide: Bool
    private let accent = BladesTheme.accent(for: .saveStates)

    /// Where a picked `.zip` goes: every game (full backup) or one game.
    private enum RestoreTarget: Equatable {
        case all
        case game(GameEntry)
    }

    @State private var restoreTarget: RestoreTarget?
    @State private var pickingZip = false
    @State private var pendingRestore: (target: RestoreTarget, url: URL)?
    @State private var pendingDelete: SaveStateEntry?
    @State private var achievementsGame: GameEntry?
    #if os(iOS)
    @State private var shareURL: URL?
    #endif

    public init(viewModel: BladesLauncherViewModel, isWide: Bool = false) {
        self.viewModel = viewModel
        self.isWide = isWide
    }

    public var body: some View {
        BladeColumns(isWide: isWide) {
            QuickResumeBannerView(viewModel: viewModel, style: .card)
            savepoints
        } trailing: {
            backup
            if !viewModel.games.isEmpty { perGame }
        }
        .fileImporter(isPresented: $pickingZip, allowedContentTypes: [.zip]) { result in
            switch result {
            case .success(let url):
                if let target = restoreTarget { pendingRestore = (target, url) }
            case .failure(let error):
                viewModel.errorMessage = "Restore failed: \(error.localizedDescription)"
            }
        }
        .confirmationDialog(
            restoreTitle,
            isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } }),
            titleVisibility: .visible
        ) {
            Button("Restore & Replace", role: .destructive) {
                if let pending = pendingRestore {
                    switch pending.target {
                    case .all: viewModel.restoreAllSavesBackup(from: pending.url)
                    case .game(let game): viewModel.importSaves(from: pending.url, for: game)
                    }
                }
                pendingRestore = nil
            }
            Button("Cancel", role: .cancel) { pendingRestore = nil }
        } message: {
            Text("Saves in the backup replace the same files on this device. Other saves are kept.")
        }
        .confirmationDialog(
            "Delete savepoint \"\(pendingDelete?.name ?? "")\"?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let save = pendingDelete { viewModel.deleteSaveState(save) }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        }
        .sheet(item: $achievementsGame) { game in
            AchievementsSheetView(
                store: .shared, titleKey: game.titleKey, gameName: game.displayName,
                engineFileURL: viewModel.supportURL(for: game).map {
                    AchievementStore.engineFileURL(supportDirectory: $0, titleKey: game.titleKey)
                })
                .preferredColorScheme(.dark)
        }
        #if os(iOS)
        .sheet(isPresented: Binding(get: { shareURL != nil }, set: { if !$0 { shareURL = nil } })) {
            if let shareURL { ActivityShareSheet(url: shareURL) }
        }
        #endif
    }

    private var restoreTitle: String {
        switch pendingRestore?.target {
        case .game(let game): return "Restore saves into \(game.displayName)?"
        default: return "Restore saves from \(pendingRestore?.url.lastPathComponent ?? "backup")?"
        }
    }

    private func share(_ url: URL?) {
        guard let url else { return }
        #if os(iOS)
        shareURL = url
        #else
        NSWorkspace.shared.activateFileViewerSelecting([url])
        #endif
    }

    private func pickZip(for target: RestoreTarget) {
        restoreTarget = target
        pickingZip = true
    }

    // MARK: Savepoints

    private var savepoints: some View {
        let all = viewModel.allSaveStates
        return VStack(alignment: .leading, spacing: 8) {
            BladeSectionHeader(title: "Savepoints", trailing: all.isEmpty ? nil : "\(all.count)")
            BladeGroup {
                if all.isEmpty {
                    Text("Savepoints you make in a game appear here, newest first.")
                        .font(BladesTheme.font(13))
                        .foregroundStyle(BladesTheme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                ForEach(Array(all.enumerated()), id: \.element.save.id) { index, pair in
                    savepointRow(pair.game, pair.save, focused: viewModel.saveStatesCardIndex == index)
                }
                #if os(iOS)
                BladeRow(icon: "doc.badge.plus", tint: accent, title: "Import a savepoint (.rexsp)",
                         isFocused: viewModel.saveStatesCardIndex == max(1, all.count)) {
                    viewModel.triggerSaveImport(
                        context: .saveStates(gameID: viewModel.selectedGame?.gameID, titleKey: viewModel.selectedGame?.titleKey))
                }
                .disabled(viewModel.isImporting || viewModel.selectedGame == nil)
                #endif
            }
        }
    }

    private func savepointRow(_ game: GameEntry, _ save: SaveStateEntry, focused: Bool) -> some View {
        BladeRow(
            icon: "clock.arrow.circlepath",
            tint: accent,
            title: save.name,
            subtitle: [game.displayName, save.sceneLabel].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                + "\n" + save.modifiedAt.formatted(.relative(presentation: .named)).capitalizedFirst,
            isFocused: focused,
            action: nil
        ) {
            HStack(spacing: 4) {
                Button {
                    pendingDelete = save
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.red.opacity(0.85))
                        .frame(width: 40, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(BladePressStyle())
                .accessibilityLabel("Delete savepoint \(save.name)")
                Button {
                    viewModel.launchGame(game, saveState: save)
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(focused ? Color.white : accent)
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(focused ? AnyShapeStyle(BladesTheme.jewelFill(accent)) : AnyShapeStyle(accent.opacity(0.14))))
                        .contentShape(Circle())
                }
                .buttonStyle(BladePressStyle())
                .accessibilityLabel("Resume \(game.displayName), \(save.name)")
            }
        }
    }

    // MARK: Backup & sync

    private var backup: some View {
        VStack(alignment: .leading, spacing: 8) {
            BladeSectionHeader(title: "Backup & Sync")
            #if os(iOS)
            BladeGroup {
                BladeRow(icon: "square.and.arrow.up", tint: accent, title: "Back up all saves",
                         subtitle: "One small .zip with every game's saves, profiles, achievements and savepoints.") {
                    share(viewModel.exportAllSavesBackup())
                }
                BladeRow(icon: "square.and.arrow.down", tint: accent, title: "Restore a backup",
                         subtitle: "Keep a backup in Files before deleting or reinstalling the app.") {
                    pickZip(for: .all)
                }
            }
            #endif
            CloudSaveSyncSection(viewModel: viewModel, accent: accent)
        }
    }

    // MARK: Per game

    private var perGame: some View {
        VStack(alignment: .leading, spacing: 8) {
            BladeSectionHeader(title: "By Game")
            BladeGroup {
                ForEach(viewModel.games) { game in
                    BladeRow(
                        icon: "trophy.fill",
                        tint: BladesTheme.amber,
                        title: game.displayName,
                        subtitle: "\(achievements.gamerscore(for: game.titleKey)) points · \(game.saveStates.count) savepoint\(game.saveStates.count == 1 ? "" : "s")",
                        action: nil
                    ) {
                        Menu {
                            Button { achievementsGame = game } label: { Label("Achievements", systemImage: "trophy") }
                            Button { share(viewModel.exportSaves(for: game)) } label: { Label("Export saves", systemImage: "square.and.arrow.up") }
                            Button { pickZip(for: .game(game)) } label: { Label("Import saves…", systemImage: "square.and.arrow.down") }
                        } label: {
                            Image(systemName: "ellipsis.circle.fill")
                                .font(.system(size: 22))
                                .foregroundStyle(BladesTheme.textSecondary)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .accessibilityLabel("Saves and achievements for \(game.displayName)")
                    }
                }
            }
        }
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
