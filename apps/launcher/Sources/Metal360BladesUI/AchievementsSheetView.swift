// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// Per-game unlocked achievements with timestamps and total score.
struct AchievementsSheetView: View {
    @ObservedObject var store: AchievementStore
    let titleKey: String
    let gameName: String
    /// The engine's `achievements/<TITLE_ID>.json`, merged when the sheet opens.
    var engineFileURL: URL?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    BladeCard(accent: accent, isHighlighted: true) {
                        HStack {
                            Label("Score", systemImage: "trophy.fill")
                                .font(BladesTheme.font(17, .semibold))
                                .foregroundStyle(BladesTheme.textPrimary)
                            Spacer()
                            Text("\(store.gamerscore(for: titleKey)) pts")
                                .font(BladesTheme.font(20, .bold))
                                .foregroundStyle(BladesTheme.textPrimary)
                        }
                    }
                    BladeSectionHeader(title: "Unlocked (\(unlocked.count))")
                    if unlocked.isEmpty {
                        BladeCard {
                            Text("No achievements unlocked yet.")
                                .font(BladesTheme.font(15))
                                .foregroundStyle(BladesTheme.textSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    ForEach(unlocked) { item in
                        BladeCard {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(item.name)
                                        .font(BladesTheme.font(17, .semibold))
                                        .foregroundStyle(BladesTheme.textPrimary)
                                    Spacer()
                                    Text("\(item.gamerscore) pts")
                                        .font(BladesTheme.font(15, .semibold))
                                        .foregroundStyle(BladesTheme.accentInk(accent))
                                }
                                if !item.detail.isEmpty {
                                    Text(item.detail)
                                        .font(BladesTheme.font(15))
                                        .foregroundStyle(BladesTheme.textSecondary)
                                }
                                Text(item.unlockedAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(BladesTheme.font(12))
                                    .foregroundStyle(BladesTheme.textSecondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                .padding(16)
            }
            .aeroSheet(.saveStates, title: gameName) {
            } trailing: {
                AeroDoneButton { dismiss() }
            }
            .onAppear { if let engineFileURL { store.importEngineFile(titleKey: titleKey, at: engineFileURL) } }
        }
    }

    private let accent = BladesTheme.accent(for: .saveStates)

    private var unlocked: [UnlockedAchievement] { store.achievements(for: titleKey) }
}
