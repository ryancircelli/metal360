// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// Saves-blade card: iCloud Drive sync toggle plus a manual "Sync Now" for every installed title.
struct CloudSaveSyncSection: View {
    @ObservedObject var viewModel: BladesLauncherViewModel
    let accent: Color
    @AppStorage(CloudSaveSync.enabledKey) private var enabled = false
    @State private var syncing = false
    @State private var status: String?

    var body: some View {
        BladeCard(accent: accent) {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Sync saves with iCloud Drive", isOn: $enabled)
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)
                Text("Newest save wins; the older copy is kept in .sync-conflicts. Nothing is ever deleted.")
                    .font(.system(size: 12))
                    .foregroundStyle(BladesTheme.textSecondary)
                if enabled {
                    HStack(spacing: 10) {
                        BladeActionButton(syncing ? "Syncing…" : "Sync Now", systemImage: "icloud", accent: accent,
                                          isPrimary: false, isDisabled: syncing) { syncNow() }
                        if let status {
                            Text(status).font(.system(size: 12, design: .monospaced)).foregroundStyle(BladesTheme.textSecondary)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func syncNow() {
        var titles: [(titleKey: String, localDirectory: URL)] = []
        var seen = Set<String>()
        for game in viewModel.games where seen.insert(game.titleKey).inserted {
            if let url = viewModel.supportURL(for: game) { titles.append((game.titleKey, url)) }
        }
        syncing = true
        Task.detached {
            let reports = CloudSaveSync.iCloudSavesRoot().map { CloudSaveSync(savesRoot: $0).syncAllTitles(titles) }
            let text: String
            if let reports {
                let all = reports.values
                text = all.compactMap(\.error).first.map { "Error: \($0)" }
                    ?? "↑\(all.map(\.uploaded).reduce(0, +)) ↓\(all.map(\.downloaded).reduce(0, +)) backups \(all.map(\.conflictsBackedUp).reduce(0, +))"
            } else {
                text = "iCloud Drive is unavailable"
            }
            await MainActor.run { status = text; syncing = false }
        }
    }
}
