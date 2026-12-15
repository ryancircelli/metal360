// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// Per-game unlocked achievements with timestamps and total Gamerscore.
struct AchievementsSheetView: View {
    @ObservedObject var store: AchievementStore
    let titleKey: String
    let gameName: String
    /// The engine's `achievements/<TITLE_ID>.json`, merged when the sheet opens.
    var engineFileURL: URL?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Label("Gamerscore", systemImage: "trophy.fill")
                        Spacer()
                        Text("\(store.gamerscore(for: titleKey))G")
                            .font(.system(.body, design: .rounded).weight(.bold))
                    }
                }
                Section("Unlocked (\(store.achievements(for: titleKey).count))") {
                    if store.achievements(for: titleKey).isEmpty {
                        Text("No achievements unlocked yet.").foregroundStyle(.secondary)
                    }
                    ForEach(store.achievements(for: titleKey)) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(item.name).font(.headline)
                                Spacer()
                                Text("\(item.gamerscore)G").font(.subheadline.weight(.semibold))
                            }
                            if !item.detail.isEmpty {
                                Text(item.detail).font(.subheadline).foregroundStyle(.secondary)
                            }
                            Text(item.unlockedAt.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle(gameName)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear { if let engineFileURL { store.importEngineFile(titleKey: titleKey, at: engineFileURL) } }
        }
    }
}
