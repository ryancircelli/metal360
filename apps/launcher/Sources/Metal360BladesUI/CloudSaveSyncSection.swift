// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI
import UniformTypeIdentifiers

/// Saves-blade card: iCloud Drive sync toggle, an optional user-picked sync folder, and a manual "Sync Now" for every installed title.
struct CloudSaveSyncSection: View {
    @ObservedObject var viewModel: BladesLauncherViewModel
    let accent: Color
    @AppStorage(CloudSaveSync.enabledKey) private var enabled = false
    @AppStorage(CloudSaveSync.customSyncRootBookmarkKey) private var customRoot: Data?
    @State private var syncing = false
    @State private var status: String?
    @State private var pickingFolder = false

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
                        BladeActionButton("Choose Folder…", systemImage: "folder", accent: accent, isPrimary: false) {
                            pickingFolder = true
                        }
                        if customRoot != nil {
                            BladeActionButton("Use iCloud Drive", systemImage: "arrow.uturn.backward", accent: accent, isPrimary: false) {
                                customRoot = nil
                            }
                        }
                    }
                    Text(customRoot == nil
                         ? "Syncing to iCloud Drive. Sideloaded builds without iCloud can pick any Files folder instead."
                         : "Syncing to the folder you chose.")
                        .font(.system(size: 12))
                        .foregroundStyle(BladesTheme.textSecondary)
                    if let status {
                        Text(status).font(.system(size: 12, design: .monospaced)).foregroundStyle(BladesTheme.textSecondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                try CloudSaveSync.setCustomSyncRoot(url)
                status = "Sync folder: \(url.lastPathComponent)"
            } catch {
                status = "Error: \(error.localizedDescription)"
            }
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
            // Same serial queue as launch/exit syncs so they never touch one folder at once.
            let text: String = await withCheckedContinuation { done in
                CloudSaveSync.queue.async {
                    let reports = CloudSaveSync.withSavesRoot { CloudSaveSync(savesRoot: $0).syncAllTitles(titles) }
                    guard let reports else { return done.resume(returning: "iCloud Drive is unavailable. Choose a sync folder.") }
                    let all = reports.values
                    done.resume(returning: all.compactMap(\.error).first.map { "Error: \($0)" }
                        ?? "↑\(all.map(\.uploaded).reduce(0, +)) ↓\(all.map(\.downloaded).reduce(0, +)) backups \(all.map(\.conflictsBackedUp).reduce(0, +))")
                }
            }
            await MainActor.run { status = text; syncing = false }
        }
    }
}
