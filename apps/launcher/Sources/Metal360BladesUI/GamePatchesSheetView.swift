// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI
import UniformTypeIdentifiers

/// Self-contained per-game sheet for browsing, importing, toggling, and safety-resetting
/// SHA-256-verified `.patch.toml` runtime patches.
public struct GamePatchesSheetView: View {
    @ObservedObject private var store: GamePatchStore
    private let titleKey: String
    private let gameName: String
    private let activeXexSha256: String?
    private let accent: Color

    @Environment(\.dismiss) private var dismiss

    @State private var showFileImporter = false
    @State private var showDisableAllConfirmation = false
    @State private var statusBanner: StatusBanner?
    @State private var filePendingRemoval: String?

    private struct StatusBanner: Equatable {
        let message: String
        let isError: Bool
    }

    private static var patchFileTypes: [UTType] {
        var types: [UTType] = [.plainText, .data]
        if let toml = UTType(filenameExtension: "toml") {
            types.insert(toml, at: 0)
        }
        return types
    }

    public init(
        store: GamePatchStore = .shared,
        titleKey: String,
        gameName: String,
        activeXexSha256: String? = nil,
        accent: Color = BladesTheme.accent(for: .games)
    ) {
        self.store = store
        self.titleKey = titleKey
        self.gameName = gameName
        self.activeXexSha256 = activeXexSha256
        self.accent = accent
    }

    private var canonicalTitleID: String {
        GamePatchValidator.canonicalTitleFolder(for: titleKey)
    }

    private var allItems: [GamePatchItem] {
        store.items(for: titleKey, activeXexSha256: activeXexSha256)
    }

    private var loadIssues: [GamePatchLoadIssue] {
        store.loadIssues(for: titleKey)
    }

    private var activeCount: Int {
        store.activeEnabledCount(for: titleKey, activeXexSha256: activeXexSha256)
    }

    private var enabledToggleCount: Int {
        store.totalEnabledCount(for: titleKey, activeXexSha256: activeXexSha256)
    }

    private var categorizedSections: [(category: GamePatchCategory, items: [GamePatchItem])] {
        GamePatchCategory.allCases.compactMap { category in
            let matching = allItems.filter { $0.patch.category == category }
            return matching.isEmpty ? nil : (category, matching)
        }
    }

    private var importedFileNames: [String] {
        var seen: Set<String> = []
        var names: [String] = []
        for item in allItems {
            if seen.insert(item.sourceFileName).inserted {
                names.append(item.sourceFileName)
            }
        }
        return names
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                BladesTheme.canvasBackground.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        headerCard
                        if let banner = statusBanner {
                            bannerCard(banner)
                        }
                        if !loadIssues.isEmpty {
                            loadIssuesCard
                        }
                        if allItems.isEmpty {
                            emptyStateCard
                        } else {
                            ForEach(categorizedSections, id: \.category) { section in
                                categorySection(section.category, items: section.items)
                            }
                            importedFilesCard
                        }
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Game Patches")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        _ = store.reload(for: titleKey)
                    } label: {
                        Label("Rescan", systemImage: "arrow.clockwise")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .onAppear {
                _ = store.reload(for: titleKey)
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: Self.patchFileTypes,
                allowsMultipleSelection: false
            ) { result in
                handleImportResult(result)
            }
            .confirmationDialog(
                "Disable all patches for \(gameName)?",
                isPresented: $showDisableAllConfirmation,
                titleVisibility: .visible
            ) {
                Button("Disable All Patches", role: .destructive) {
                    store.disableAll(for: titleKey)
                    statusBanner = StatusBanner(
                        message: "Disabled all patches for \(gameName).",
                        isError: false
                    )
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This resets every patch toggle for \(canonicalTitleID) back to Off so the title boots stock.")
            }
            .confirmationDialog(
                "Remove imported patch file?",
                isPresented: Binding(
                    get: { filePendingRemoval != nil },
                    set: { if !$0 { filePendingRemoval = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let fileName = filePendingRemoval {
                    Button("Remove \(fileName)", role: .destructive) {
                        removeFile(fileName)
                    }
                }
                Button("Cancel", role: .cancel) {
                    filePendingRemoval = nil
                }
            } message: {
                Text("The .patch.toml file will be removed from Patches/\(canonicalTitleID)/.")
            }
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 520)
        #endif
    }

    // MARK: - Subviews

    private var headerCard: some View {
        BladeCard(accent: accent) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(gameName)
                            .font(.system(size: 18, weight: .bold, design: .rounded))
                            .foregroundStyle(BladesTheme.textPrimary)
                        HStack(spacing: 8) {
                            Text(canonicalTitleID)
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(accent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(accent.opacity(0.16)))

                            hashVerificationPill
                        }
                    }

                    Spacer()

                    VStack(alignment: .trailing, spacing: 2) {
                        Text("\(activeCount)")
                            .font(.system(size: 22, weight: .bold, design: .rounded))
                            .foregroundStyle(activeCount > 0 ? accent : BladesTheme.textSecondary)
                        Text("Active")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(BladesTheme.textSecondary)
                    }
                }

                if let sha = activeXexSha256.flatMap(GamePatchValidator.canonicalSha256) {
                    Text("XEX SHA-256: \(Self.shortHash(sha))")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(BladesTheme.textSecondary)
                } else {
                    Text("Patches are only applied at launch when the title's XEX SHA-256 matches the patch header.")
                        .font(.system(size: 12))
                        .foregroundStyle(BladesTheme.textSecondary)
                }

                HStack(spacing: 10) {
                    BladeActionButton(
                        "Import .patch.toml",
                        systemImage: "square.and.arrow.down",
                        accent: accent,
                        isPrimary: true
                    ) {
                        showFileImporter = true
                    }

                    BladeActionButton(
                        "Disable All",
                        systemImage: "shield.slash",
                        accent: Color.orange,
                        isPrimary: false,
                        isDisabled: enabledToggleCount == 0
                    ) {
                        showDisableAllConfirmation = true
                    }

                    Spacer(minLength: 0)
                }
            }
        }
    }

    @ViewBuilder
    private var hashVerificationPill: some View {
        if activeXexSha256.flatMap(GamePatchValidator.canonicalSha256) != nil {
            Label("SHA-256 Verified", systemImage: "checkmark.shield.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.green)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.green.opacity(0.16)))
        } else {
            Label("Hash Unverified", systemImage: "questionmark.circle")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(BladesTheme.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.white.opacity(0.10)))
        }
    }

    private func bannerCard(_ banner: StatusBanner) -> some View {
        let tint: Color = banner.isError ? .red : accent
        return HStack(spacing: 10) {
            Image(systemName: banner.isError ? "exclamationmark.octagon.fill" : "checkmark.circle.fill")
                .foregroundStyle(tint)
            Text(banner.message)
                .font(.system(size: 13))
                .foregroundStyle(BladesTheme.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                statusBanner = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(BladesTheme.textSecondary)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(tint.opacity(0.14))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(tint.opacity(0.40), lineWidth: 1)
        )
    }

    private var loadIssuesCard: some View {
        BladeCard(accent: Color.orange) {
            VStack(alignment: .leading, spacing: 8) {
                Label("Skipped Malformed Patch Files (\(loadIssues.count))", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.orange)
                ForEach(loadIssues) { issue in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(issue.fileURL.lastPathComponent)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(BladesTheme.textPrimary)
                        Text(issue.message)
                            .font(.system(size: 12))
                            .foregroundStyle(BladesTheme.textSecondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var emptyStateCard: some View {
        BladeCard(accent: accent) {
            VStack(alignment: .leading, spacing: 10) {
                Label("No Patches Imported Yet", systemImage: "doc.text.magnifyingglass")
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)
                Text("Import a clean-room .patch.toml file or place files in Patches/\(canonicalTitleID)/ to enable per-game Framerate, Visuals, or Quality of Life toggles.")
                    .font(.system(size: 13))
                    .foregroundStyle(BladesTheme.textSecondary)
                Text("Metal360 ships zero proprietary patches and checks each file's xex_sha256 before applying writes at launch.")
                    .font(.system(size: 12))
                    .foregroundStyle(BladesTheme.textSecondary.opacity(0.85))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func categorySection(_ category: GamePatchCategory, items: [GamePatchItem]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: category.systemImage)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(accent)
                Text(category.displayTitle)
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)
                Text("\(items.count)")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(BladesTheme.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.white.opacity(0.10)))
            }
            .padding(.horizontal, 4)

            VStack(spacing: 10) {
                ForEach(items) { item in
                    patchRow(item)
                }
            }
        }
    }

    private func patchRow(_ item: GamePatchItem) -> some View {
        let isMismatch = item.hashStatus.isMismatch
        let toggleBinding = Binding<Bool>(
            get: { item.isEnabled },
            set: { newValue in
                store.setEnabled(
                    newValue,
                    patchName: item.patch.name,
                    titleKey: titleKey,
                    xexSha256: item.xexSha256
                )
            }
        )

        return BladeCard(accent: isMismatch ? .orange : accent, isHighlighted: item.isEnabled && item.canApplyAtLaunch) {
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(item.patch.name)
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                            .foregroundStyle(BladesTheme.textPrimary)
                        hashBadge(for: item.hashStatus)
                    }

                    if !item.patch.description.isEmpty {
                        Text(item.patch.description)
                            .font(.system(size: 13))
                            .foregroundStyle(BladesTheme.textSecondary)
                    }

                    HStack(spacing: 10) {
                        if !item.patch.author.isEmpty {
                            Label(item.patch.author, systemImage: "person.fill")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(BladesTheme.textSecondary)
                        }
                        Label(
                            "\(item.patch.writes.count) \(item.patch.writes.count == 1 ? "write" : "writes")",
                            systemImage: "memorychip"
                        )
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(BladesTheme.textSecondary)

                        Text(Self.shortHash(item.xexSha256))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(BladesTheme.textSecondary.opacity(0.8))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Toggle("", isOn: toggleBinding)
                    .labelsHidden()
                    .tint(accent)
                    .disabled(isMismatch)
                    .accessibilityLabel("Toggle \(item.patch.name)")
            }
            .opacity(isMismatch ? 0.65 : 1.0)
        }
    }

    @ViewBuilder
    private func hashBadge(for status: GamePatchHashStatus) -> some View {
        switch status {
        case .matched:
            Label("SHA-256 Match", systemImage: "checkmark.shield.fill")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Color.green)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.green.opacity(0.16)))
        case .mismatch:
            Label("TU / Hash Mismatch", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Color.orange)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.orange.opacity(0.20)))
        case .unverified:
            Label("Hash Unverified", systemImage: "questionmark.circle")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(BladesTheme.textSecondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.white.opacity(0.10)))
        }
    }

    private var importedFilesCard: some View {
        BladeCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("Installed Patch Files")
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)

                ForEach(importedFileNames, id: \.self) { fileName in
                    HStack {
                        Image(systemName: "doc.text")
                            .font(.system(size: 12))
                            .foregroundStyle(BladesTheme.textSecondary)
                        Text(fileName)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(BladesTheme.textPrimary)
                            .lineLimit(1)
                        Spacer()
                        Button(role: .destructive) {
                            filePendingRemoval = fileName
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 12))
                                .foregroundStyle(Color.red.opacity(0.85))
                                .padding(6)
                                .background(Circle().fill(Color.red.opacity(0.12)))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(fileName)")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Actions

    private func handleImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            statusBanner = StatusBanner(message: "Import failed: \(error.localizedDescription)", isError: true)
        case .success(let urls):
            guard let url = urls.first else { return }
            do {
                let doc = try store.importPatch(from: url, expectedTitleKey: titleKey)
                let count = doc.patches.count
                statusBanner = StatusBanner(
                    message: "Imported \(doc.sourceFileName ?? url.lastPathComponent) (\(count) \(count == 1 ? "patch" : "patches")).",
                    isError: false
                )
            } catch {
                statusBanner = StatusBanner(message: error.localizedDescription, isError: true)
            }
        }
    }

    private func removeFile(_ fileName: String) {
        filePendingRemoval = nil
        do {
            try store.removePatchFile(named: fileName, for: titleKey)
            statusBanner = StatusBanner(message: "Removed \(fileName).", isError: false)
        } catch {
            statusBanner = StatusBanner(message: error.localizedDescription, isError: true)
        }
    }

    private static func shortHash(_ sha256: String) -> String {
        guard sha256.count > 16 else { return sha256 }
        return "\(sha256.prefix(8))…\(sha256.suffix(6))"
    }
}
