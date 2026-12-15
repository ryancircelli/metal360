// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// Blade 2: Browse, inspect, resume, and manage `.rexsp` save state snapshots per game.
public struct SaveStatesBladeView: View {
    @ObservedObject public var viewModel: BladesLauncherViewModel
    private let accent = BladesTheme.accent(for: .saveStates)

    public init(viewModel: BladesLauncherViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !viewModel.games.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(viewModel.games.enumerated()), id: \.element.id) { index, game in
                            let selected = index == viewModel.selectedGameIndex
                            Button {
                                viewModel.selectedGameIndex = index
                                viewModel.selectedSaveStateIndex = 0
                            } label: {
                                HStack(spacing: 6) {
                                    Text(game.displayName)
                                    Text("\(game.saveStates.count)")
                                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(Color.black.opacity(0.25)))
                                }
                                .font(.system(size: 13, weight: .semibold, design: .rounded))
                                .foregroundStyle(selected ? Color.black : BladesTheme.textPrimary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(selected ? accent : Color.white.opacity(0.10)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            CloudSaveSyncSection(viewModel: viewModel, accent: accent)

            let saves = viewModel.selectedGameSaveStates
            #if os(iOS)
            HStack(spacing: 10) {
                BladeActionButton(
                    viewModel.isImporting ? "Importing…" : "Import .rexsp Save",
                    systemImage: "doc.badge.plus",
                    accent: accent,
                    isPrimary: false,
                    isDisabled: viewModel.isImporting || viewModel.selectedGame == nil
                ) {
                    viewModel.triggerSaveImport(
                        context: .saveStates(gameID: viewModel.selectedGame?.gameID, titleKey: viewModel.selectedGame?.titleKey)
                    )
                }
                Spacer()
            }
            #endif
            if saves.isEmpty {
                BladeCard(accent: accent) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("No Save States Yet", systemImage: "tray")
                            .font(.system(size: 17, weight: .bold, design: .rounded))
                            .foregroundStyle(BladesTheme.textPrimary)
                        if let game = viewModel.selectedGame {
                            #if os(iOS)
                            Text("Import .rexsp snapshots into Metal360/Savepoints/\(game.gameID)/ or a profile/save folder into Metal360/Support/\(game.titleKey)/ from the Files app.")
                                .font(.system(size: 13))
                                .foregroundStyle(BladesTheme.textSecondary)
                            #else
                            Text("Snapshots saved as *.rexsp inside Application Support/\(game.titleKey)/savepoints/ appear here automatically.")
                                .font(.system(size: 13))
                                .foregroundStyle(BladesTheme.textSecondary)
                            #endif
                        } else {
                            Text("Select a Metal360 game to browse its .rexsp savepoints.")
                                .font(.system(size: 13))
                                .foregroundStyle(BladesTheme.textSecondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(Array(saves.enumerated()), id: \.element.id) { index, save in
                            saveRow(save, isSelected: index == viewModel.selectedSaveStateIndex)
                                .onTapGesture {
                                    viewModel.selectedSaveStateIndex = index
                                }
                        }
                    }
                }
            }

            Spacer(minLength: 0)
        }
    }

    private func saveRow(_ save: SaveStateEntry, isSelected: Bool) -> some View {
        BladeCard(accent: accent, isHighlighted: isSelected) {
            HStack(spacing: 14) {
                Image(systemName: "doc.zipper")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(accent)
                    .frame(width: 40, height: 40)
                    .background(RoundedRectangle(cornerRadius: 10).fill(accent.opacity(0.16)))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(save.name)
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                            .foregroundStyle(BladesTheme.textPrimary)
                        if let label = save.sceneLabel, !label.isEmpty {
                            Text(label)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(accent)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(accent.opacity(0.16)))
                        }
                    }
                    Text("\(save.formattedSize) • Modified \(save.modifiedAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(BladesTheme.textSecondary)
                }

                Spacer()

                BladeActionButton("Load State", systemImage: "play.fill", accent: accent, isPrimary: isSelected) {
                    viewModel.launchSelectedSolo(saveState: save)
                }

                Button(role: .destructive) {
                    viewModel.deleteSaveState(save)
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(Color.red.opacity(0.85))
                        .padding(8)
                        .background(Circle().fill(Color.red.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .help("Delete snapshot")
            }
        }
    }
}
