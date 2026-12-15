// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Tri-state picker backing for optional boolean per-game overrides (`nil` = Global, `true` = On, `false` = Off).
private enum TriStateOverride: Int, CaseIterable, Identifiable {
    case global = 0
    case on = 1
    case off = 2

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .global: return "Global"
        case .on: return "On"
        case .off: return "Off"
        }
    }

    init(boolValue: Bool?) {
        switch boolValue {
        case nil: self = .global
        case .some(true): self = .on
        case .some(false): self = .off
        }
    }

    var boolValue: Bool? {
        switch self {
        case .global: return nil
        case .on: return true
        case .off: return false
        }
    }
}

/// Virtual gamepad per-game override choice (iOS).
private enum TouchControlsChoice: String, CaseIterable, Identifiable {
    case auto = "auto"
    case always = "always"
    case hidden = "hidden"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "Auto"
        case .always: return "Always On"
        case .hidden: return "Hidden"
        }
    }

    init(rawOverride: String?) {
        switch rawOverride?.lowercased() {
        case PerGameSettingsOverride.touchControlsAlways:
            self = .always
        case PerGameSettingsOverride.touchControlsHidden:
            self = .hidden
        default:
            self = .auto
        }
    }

    var rawOverride: String? {
        switch self {
        case .auto: return nil
        case .always: return PerGameSettingsOverride.touchControlsAlways
        case .hidden: return PerGameSettingsOverride.touchControlsHidden
        }
    }
}

/// Rumble haptics per-game override choice (iOS): inherit global, force on, or force off.
private enum HapticsChoice: CaseIterable, Identifiable {
    case global, on, off

    var id: Self { self }

    init(override: Bool?) {
        switch override {
        case true?: self = .on
        case false?: self = .off
        case nil: self = .global
        }
    }

    var override: Bool? {
        switch self {
        case .global: return nil
        case .on: return true
        case .off: return false
        }
    }
}

/// Touch-native and controller-friendly Per-Game Settings sheet (iOS Portrait & Landscape + macOS).
public struct GameSettingsView: View {
    @ObservedObject public var viewModel: BladesLauncherViewModel
    public let game: GameEntry
    @Environment(\.dismiss) private var dismiss

    @State private var showAchievements = false
    @State private var shaderCacheBytes: UInt64 = 0
    @State private var shaderCacheStatusText: String = "Not yet compiled"
    @State private var showClearCacheConfirmation: Bool = false
    @State private var precompileSession: ShaderPrecompileSession?
    @State private var archiveSummary: M360ArchiveSummary?
    @State private var storage = GameStorageBreakdown()
    @State private var localArchiveURL: URL?
    @State private var showDeleteArchiveConfirmation = false
    @State private var showSaveImporter = false
    @State private var pendingSaveImportURL: URL?
    @State private var compressionArchiveURL: URL?
    @State private var showPatches = false
    @State private var patchesXexSha256: String?
    @State private var showCoverPicker = false
    #if os(iOS)
    @State private var sharedSavesURL: URL?
    #endif

    private let accent = BladesTheme.accent(for: .games)

    public init(viewModel: BladesLauncherViewModel, game: GameEntry) {
        self.viewModel = viewModel
        self.game = game
    }

    private var liveGame: GameEntry {
        viewModel.liveGame(for: game)
    }

    private var currentOverride: PerGameSettingsOverride {
        viewModel.gameOverride(for: liveGame)
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    gameHeaderCard
                    videoAndShadersCard
                    storageCard
                    #if os(iOS)
                    controlsCard
                    gameArchiveCard
                    #endif
                    resetSection
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .background(BladesTheme.canvasBackground.ignoresSafeArea())
            .navigationTitle("Game Settings")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        viewModel.gameSettingsTarget = nil
                        dismiss()
                    }
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            refreshShaderCacheStatus()
            refreshStorage()
        }
        .sheet(isPresented: $showAchievements) {
            AchievementsSheetView(
                store: .shared, titleKey: liveGame.titleKey, gameName: liveGame.displayName,
                engineFileURL: viewModel.supportURL(for: liveGame).map {
                    AchievementStore.engineFileURL(supportDirectory: $0, titleKey: liveGame.titleKey)
                })
        }
        .sheet(isPresented: Binding(
            get: { precompileSession != nil },
            set: { if !$0 { closePrecompileSheet() } }
        )) {
            if let session = precompileSession {
                ShaderPrecompileSheet(
                    session: session,
                    gameName: liveGame.displayName,
                    onFallbackLaunch: {
                        precompileSession = nil
                        launchAndPrecompile()
                    },
                    onClose: closePrecompileSheet
                )
            }
        }
        .sheet(isPresented: Binding(
            get: { compressionArchiveURL != nil },
            set: { if !$0 { compressionArchiveURL = nil } }
        )) {
            if let url = compressionArchiveURL {
                M360CompressionSheetView(
                    archiveURL: url,
                    displayName: liveGame.displayName,
                    onFinished: { _ in
                        viewModel.refreshLibrary()
                        refreshStorage()
                    },
                    onClose: { compressionArchiveURL = nil }
                )
            }
        }
        .sheet(isPresented: $showPatches) {
            GamePatchesSheetView(
                titleKey: liveGame.titleKey, gameName: liveGame.displayName, activeXexSha256: patchesXexSha256)
        }
        .sheet(isPresented: $showCoverPicker) {
            CustomCoverPickerView(
                titleKey: liveGame.titleKey, gameDisplayName: liveGame.displayName, fallbackArtworkURL: liveGame.artworkURL)
        }
        #if os(iOS)
        .sheet(isPresented: Binding(get: { sharedSavesURL != nil }, set: { if !$0 { sharedSavesURL = nil } })) {
            if let url = sharedSavesURL {
                ActivityShareSheet(url: url)
            }
        }
        #endif
        .fileImporter(isPresented: $showSaveImporter, allowedContentTypes: [.zip]) { result in
            switch result {
            case .success(let url): pendingSaveImportURL = url
            case .failure(let error): viewModel.errorMessage = "Save import failed: \(error.localizedDescription)"
            }
        }
        .confirmationDialog(
            "Import saves into \(liveGame.displayName)?",
            isPresented: Binding(get: { pendingSaveImportURL != nil }, set: { if !$0 { pendingSaveImportURL = nil } }),
            titleVisibility: .visible
        ) {
            Button("Import & Replace", role: .destructive) {
                if let url = pendingSaveImportURL {
                    viewModel.importSaves(from: url, for: liveGame)
                    refreshStorage()
                }
                pendingSaveImportURL = nil
            }
            Button("Cancel", role: .cancel) { pendingSaveImportURL = nil }
        } message: {
            Text("Save files with the same name on this device are replaced. Export first if you want a backup.")
        }
        .confirmationDialog(
            "Delete local copy of \(localArchiveURL?.lastPathComponent ?? "the .m360")?",
            isPresented: $showDeleteArchiveConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete \(M360ArchiveMetadata.formatByteCount(storage.archiveBytes))", role: .destructive) {
                viewModel.deleteLocalArchive(for: liveGame)
                refreshStorage()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes only the .m360 inside Metal360/Assets. Saves, savepoints and the shader cache stay; re-import the archive to play again.")
        }
        .confirmationDialog(
            "Clear Shader Cache for \(liveGame.displayName)?",
            isPresented: $showClearCacheConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear Shader Cache", role: .destructive) {
                viewModel.clearShaderCache(for: liveGame)
                refreshShaderCacheStatus()
                refreshStorage()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes only compiled Metal shaders in <support>/cache. Your game saves and savepoints are never touched.")
        }
    }

    // MARK: - Section 1: Game Header

    private var gameHeaderCard: some View {
        BladeCard(accent: accent, isHighlighted: true) {
            HStack(alignment: .top, spacing: 14) {
                artworkThumbnail
                    .frame(width: 84, height: 84)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.22), lineWidth: 1)
                    )

                VStack(alignment: .leading, spacing: 6) {
                    Text(liveGame.displayName)
                        .font(.system(size: 18, weight: .heavy, design: .rounded))
                        .foregroundStyle(BladesTheme.textPrimary)
                        .lineLimit(2)

                    HStack(spacing: 6) {
                        badgePill(liveGame.gameID.uppercased(), tint: accent)
                        if let titleId = liveGame.titleId, !titleId.isEmpty {
                            badgePill("TID \(titleId)", tint: BladesTheme.accent(for: .settings))
                        }
                        if !currentOverride.isEmpty {
                            badgePill("CUSTOM", tint: BladesTheme.accent(for: .home))
                        }
                    }

                    assetStatusSummary
                }

                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder
    private var artworkThumbnail: some View {
        if let image = loadCoverImage(for: liveGame) {
            image
                .resizable()
                .scaledToFill()
        } else {
            ZStack {
                BladesTheme.coverGradient(for: liveGame.gameID)
                Image(systemName: "opticaldisc.fill")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.88))
            }
        }
    }

    @ViewBuilder
    private var assetStatusSummary: some View {
        switch liveGame.source {
        case .macOSBundle(let bundleURL, _, _):
            VStack(alignment: .leading, spacing: 2) {
                Label("macOS Bundle • v\(liveGame.version)", systemImage: "macstudio.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(accent)
                Text(bundleURL.path)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(BladesTheme.textSecondary)
                    .lineLimit(2)
            }

        case .iOSModule(_, _, let assetsURL, let assetsImported):
            if assetsImported, let assetsURL {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Image(systemName: "opticaldisc.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(BladesTheme.accent(for: .home))
                        Text(assetsURL.lastPathComponent)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(BladesTheme.textPrimary)
                            .lineLimit(1)
                    }
                    if let m360 = liveGame.m360Metadata {
                        Text(m360.badgeSummary)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(accent)
                            .lineLimit(2)
                    } else if let size = fileSize(at: assetsURL) {
                        Text(M360ArchiveMetadata.formatByteCount(size))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(BladesTheme.textSecondary)
                    }
                }
            } else {
                Label("Retail .m360 archive not yet imported", systemImage: "exclamationmark.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.orange)
            }
        }
    }

    // MARK: - Section 2: Video & Shaders

    private var videoAndShadersCard: some View {
        BladeCard(accent: Color(red: 0.24, green: 0.72, blue: 0.96)) {
            VStack(alignment: .leading, spacing: 14) {
                Label("Video & Shaders", systemImage: "display")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)

                // Show FPS Counter
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Show FPS Counter")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(BladesTheme.textPrimary)
                        Spacer()
                        Text("Global: \(viewModel.settings.video.showFPS ? "On" : "Off")")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(BladesTheme.textSecondary)
                    }
                    Picker("Show FPS Counter", selection: showFPSBinding) {
                        ForEach(TriStateOverride.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Divider().overlay(Color.white.opacity(0.08))

                // Frame Generation (2x)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Frame Generation (2×)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(BladesTheme.textPrimary)
                        Spacer()
                        Text("Global: \(viewModel.settings.frameGeneration ? "2×" : "Off")")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(BladesTheme.textSecondary)
                    }
                    Picker("Frame Generation (2×)", selection: frameGenBinding) {
                        Text("Global (\(viewModel.settings.frameGeneration ? "2×" : "Off"))").tag(TriStateOverride.global)
                        Text("Off").tag(TriStateOverride.off)
                        Text("2×").tag(TriStateOverride.on)
                    }
                    .pickerStyle(.segmented)
                    Text("Smooths 30→60 or 60→120 FPS on GPU (adds ~1 frame latency)")
                        .font(.system(size: 11))
                        .foregroundStyle(BladesTheme.textSecondary)
                }

                Divider().overlay(Color.white.opacity(0.08))

                // Execution mode (Native AOT vs Universal Zero-JIT VM)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Execution")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(BladesTheme.textPrimary)
                    Picker("Execution", selection: executionModeBinding) {
                        ForEach(ExecutionMode.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text(liveGame.isUniversalVMOnly
                         ? "No native build is bundled for this game, so Auto runs it on the Zero-JIT VM."
                         : "Auto uses the bundled native build; Zero-JIT VM runs the same archive on the interpreter.")
                        .font(.system(size: 11))
                        .foregroundStyle(BladesTheme.textSecondary)
                }

                Divider().overlay(Color.white.opacity(0.08))

                // MetalFX Upscaling + Metal render scale
                VStack(alignment: .leading, spacing: 6) {
                    Text("MetalFX Upscaling")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(BladesTheme.textPrimary)
                    Picker("MetalFX Upscaling", selection: upscaleModeBinding) {
                        Text("Global (\(viewModel.settings.upscaleMode.label))").tag(UpscaleMode?.none)
                        ForEach(UpscaleMode.allCases) { Text($0.label).tag(UpscaleMode?.some($0)) }
                    }
                    .pickerStyle(.segmented)
                    Text("Metal Render Scale")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(BladesTheme.textPrimary)
                    Picker("Metal Render Scale", selection: metalScaleBinding) {
                        Text("Global (\(viewModel.settings.metalRenderScale.label))").tag(RenderScalePreset?.none)
                        ForEach(RenderScalePreset.allCases) { Text($0.label).tag(RenderScalePreset?.some($0)) }
                    }
                    .pickerStyle(.segmented)
                    Text("Renders at a lower or higher internal scale; MetalFX upscales to the screen")
                        .font(.system(size: 11))
                        .foregroundStyle(BladesTheme.textSecondary)
                }

                Divider().overlay(Color.white.opacity(0.08))

                VStack(alignment: .leading, spacing: 6) {
                    Text("Refresh Rate")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(BladesTheme.textPrimary)
                    Picker("Refresh Rate", selection: refreshRateBinding) {
                        Text("Global (\(viewModel.settings.guestRefreshRate.shortLabel))").tag(GuestRefreshRate?.none)
                        ForEach(GuestRefreshRate.allCases) { Text($0.shortLabel).tag(GuestRefreshRate?.some($0)) }
                    }
                    .pickerStyle(.segmented)
                    Text("120 Hz unlocks 60 FPS in titles that pace to the display; 60 Hz is the console default")
                        .font(.system(size: 11))
                        .foregroundStyle(BladesTheme.textSecondary)
                }

                Divider().overlay(Color.white.opacity(0.08))

                Button {
                    showAchievements = true
                } label: {
                    Label("Achievements · \(AchievementStore.shared.gamerscore(for: liveGame.titleKey))G", systemImage: "trophy.fill")
                }

                Divider().overlay(Color.white.opacity(0.08))

                // Precompile Shaders Before Play
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Precompile Shaders Before Play")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(BladesTheme.textPrimary)
                        Spacer()
                        Text("Global: \(viewModel.settings.video.precompileShadersBeforePlay ? "On" : "Off")")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(BladesTheme.textSecondary)
                    }
                    Picker("Precompile Shaders Before Play", selection: precompileBinding) {
                        ForEach(TriStateOverride.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Divider().overlay(Color.white.opacity(0.08))

                // Render Scale
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Render Scale")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(BladesTheme.textPrimary)
                        Spacer()
                        Text(String(format: "Global: %.2gx", viewModel.settings.video.renderScale))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(BladesTheme.textSecondary)
                    }
                    Picker("Render Scale", selection: renderScaleBinding) {
                        Text("Global").tag(0.0)
                        Text("0.75x").tag(0.75)
                        Text("1.0x").tag(1.0)
                        Text("1.5x").tag(1.5)
                        Text("2.0x").tag(2.0)
                    }
                    .pickerStyle(.segmented)
                }

                Divider().overlay(Color.white.opacity(0.08))

                // Shader Cache Status & Actions
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("Shader Cache", systemImage: "flame.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(BladesTheme.textPrimary)
                        Spacer()
                        Text(shaderCacheStatusText)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(shaderCacheBytes > 0 ? BladesTheme.accent(for: .home) : BladesTheme.textSecondary)
                    }

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            launchPrecompileButton
                            clearCacheButton
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            launchPrecompileButton
                            clearCacheButton
                        }
                    }
                }
            }
        }
    }

    private var launchPrecompileButton: some View {
        BladeActionButton(
            "Precompile Shaders",
            systemImage: "bolt.fill",
            accent: accent,
            isPrimary: true,
            isDisabled: !liveGame.source.isReadyToLaunch
        ) {
            // No-boot sheet when the engine exports the headless precompile ABI; otherwise the one-shot launch path.
            if let request = viewModel.headlessShaderPrecompileRequest(for: liveGame) {
                precompileSession = ShaderPrecompileSession(bridge: viewModel.runtimeBridge, request: request)
            } else {
                launchAndPrecompile()
            }
        }
    }

    private func launchAndPrecompile() {
        let target = liveGame
        viewModel.gameSettingsTarget = nil
        dismiss()
        viewModel.launchGame(target, saveState: nil, forcePrecompileShaders: true)
    }

    private func closePrecompileSheet() {
        precompileSession?.pause()
        precompileSession = nil
        refreshShaderCacheStatus()
        refreshStorage()
    }

    // MARK: - Storage & Contents

    private var storageCard: some View {
        BladeCard(accent: BladesTheme.accent(for: .settings)) {
            VStack(alignment: .leading, spacing: 12) {
                Label("Storage & Contents", systemImage: "internaldrive.fill")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)

                if let summary = archiveSummary {
                    storageRow("Archive", value: summary.summaryLine)
                    if let audit = ContentCatalog.bundled?.audit(titleID: liveGame.titleKey, summary: summary) {
                        contentAuditView(audit)
                    } else if !summary.dlcs.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(summary.dlcs, id: \.name) { dlc in
                                Text("\(dlc.name) • \(M360ArchiveMetadata.formatByteCount(dlc.size))")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(BladesTheme.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.leading, 8)
                    }
                    if summary.hasShaderSeed {
                        storageRow("Shader Seed", value: "\(summary.shaderSeedFileCount) files • \(M360ArchiveMetadata.formatByteCount(summary.shaderSeedBytes))")
                    }
                    if summary.hasShaderPrebuild {
                        storageRow("Shader Prebuild", value: "\(summary.shaderPrebuildFileCount) files • \(M360ArchiveMetadata.formatByteCount(summary.shaderPrebuildBytes))")
                    }
                    storageRow("Cover Art", value: summary.hasCover ? "Embedded" : "None")
                }
                storageRow("Shader Cache", value: M360ArchiveMetadata.formatByteCount(storage.shaderCacheBytes))
                storageRow("Saves & Savepoints", value: M360ArchiveMetadata.formatByteCount(storage.savesBytes))

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { saveButtons }
                    VStack(alignment: .leading, spacing: 8) { saveButtons }
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { customizeButtons }
                    VStack(alignment: .leading, spacing: 8) { customizeButtons }
                }

                if let archiveURL = localArchiveURL {
                    BladeActionButton(
                        "Compress Game (Save Space)",
                        systemImage: "archivebox.fill",
                        accent: BladesTheme.accent(for: .settings),
                        isPrimary: false,
                        isDisabled: viewModel.isImporting || isThisGameRunning
                    ) {
                        compressionArchiveURL = archiveURL
                    }
                }

                if localArchiveURL != nil {
                    BladeActionButton(
                        "Delete Local .m360 Copy",
                        systemImage: "trash.fill",
                        accent: .red,
                        isPrimary: false,
                        isDisabled: viewModel.isImporting
                    ) {
                        showDeleteArchiveConfirmation = true
                    }
                }
            }
        }
    }

    /// The archive must not be rewritten while the engine has it open.
    private var isThisGameRunning: Bool {
        viewModel.gameSession.isRunning && viewModel.gameSession.activePlan?.titleKey == liveGame.titleKey
    }

    @ViewBuilder
    private var customizeButtons: some View {
        BladeActionButton("Game Patches", systemImage: "wrench.and.screwdriver.fill", accent: accent, isPrimary: false) {
            if case .iOSModule(_, _, let assetsURL, _) = liveGame.source {
                patchesXexSha256 = GamePatchStore.executableSha256(dataURL: assetsURL)
            }
            showPatches = true
        }
        BladeActionButton("Custom Cover Art", systemImage: "photo.fill", accent: accent, isPrimary: false) {
            showCoverPicker = true
        }
    }

    @ViewBuilder
    private var saveButtons: some View {
        BladeActionButton(
            "Export Saves",
            systemImage: "square.and.arrow.up",
            accent: BladesTheme.accent(for: .saveStates),
            isPrimary: false,
            isDisabled: storage.savesBytes == 0
        ) {
            exportSaves()
        }
        BladeActionButton(
            "Import Saves",
            systemImage: "square.and.arrow.down",
            accent: BladesTheme.accent(for: .saveStates),
            isPrimary: false
        ) {
            showSaveImporter = true
        }
    }

    private func contentAuditView(_ audit: TitleContentAudit) -> some View {
        let good = audit.status == .upToDate || audit.status == .notNeeded
        return VStack(alignment: .leading, spacing: 4) {
            Label(audit.badgeText, systemImage: good ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(good ? Color.green : Color.orange)
            if !audit.installed.isEmpty || !audit.missing.isEmpty {
                Text(audit.dlcCountLine)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(BladesTheme.textSecondary)
            }
            ForEach(audit.installed, id: \.dlc.id) { item in
                Label("\(item.dlc.name) • \(M360ArchiveMetadata.formatByteCount(item.size))", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(BladesTheme.textSecondary)
                    .lineLimit(1)
            }
            ForEach(audit.missing, id: \.id) { dlc in
                HStack(spacing: 6) {
                    Text(dlc.name)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(BladesTheme.textSecondary)
                        .lineLimit(1)
                    Text("Missing")
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 5)
                        .background(Capsule().fill(Color.orange.opacity(0.25)))
                        .foregroundStyle(Color.orange)
                }
            }
            if !audit.missing.isEmpty {
                Text("Use Merge .m360 to add missing content.")
                    .font(.system(size: 9))
                    .foregroundStyle(BladesTheme.textSecondary)
            }
        }
        .padding(.leading, 8)
    }

    private func storageRow(_ title: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(BladesTheme.textPrimary)
            Spacer()
            Text(value)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(BladesTheme.textSecondary)
                .multilineTextAlignment(.trailing)
        }
    }

    private func exportSaves() {
        guard let url = viewModel.exportSaves(for: liveGame) else { return }
        #if os(iOS)
        sharedSavesURL = url
        #else
        let panel = NSSavePanel()
        panel.nameFieldStringValue = url.lastPathComponent
        panel.allowedContentTypes = [.zip]
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: url, to: destination)
            viewModel.statusMessage = "Saved \(destination.lastPathComponent)"
        } catch {
            viewModel.errorMessage = "Save export failed: \(error.localizedDescription)"
        }
        #endif
    }

    private func refreshStorage() {
        let game = liveGame
        archiveSummary = viewModel.archiveSummary(for: game)
        localArchiveURL = viewModel.localArchiveURL(for: game)
        storage = viewModel.storageBreakdown(for: game, archiveSize: archiveSummary?.totalSize)
    }

    private var clearCacheButton: some View {
        BladeActionButton(
            "Clear Shader Cache",
            systemImage: "trash.fill",
            accent: .orange,
            isPrimary: false,
            isDisabled: shaderCacheBytes == 0
        ) {
            showClearCacheConfirmation = true
        }
    }

    // MARK: - Section 3: Controls (iOS)

    #if os(iOS)
    private var controlsCard: some View {
        BladeCard(accent: Color(red: 0.20, green: 0.78, blue: 0.86)) {
            VStack(alignment: .leading, spacing: 12) {
                Label("Controls", systemImage: "gamecontroller.fill")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Virtual Gamepad")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(BladesTheme.textPrimary)
                    Picker("Virtual Gamepad", selection: touchControlsBinding) {
                        ForEach(TouchControlsChoice.allCases) { choice in
                            Text(choice.label).tag(choice)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Rumble Haptics")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(BladesTheme.textPrimary)
                    Picker("Rumble Haptics", selection: hapticsBinding) {
                        ForEach(HapticsChoice.allCases) { choice in
                            Text(hapticsLabel(choice)).tag(choice)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                BladeActionButton(
                    "Edit Touch Layout",
                    systemImage: "slider.horizontal.below.rectangle",
                    accent: Color(red: 0.20, green: 0.78, blue: 0.86),
                    isPrimary: false
                ) {
                    viewModel.gameSettingsTarget = nil
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        viewModel.showTouchGamepadEditor = true
                    }
                }
            }
        }
    }

    // MARK: - Section 4: Game Archive (.m360 — iOS)

    private var gameArchiveCard: some View {
        BladeCard(accent: BladesTheme.accent(for: .saveStates)) {
            VStack(alignment: .leading, spacing: 12) {
                Label("Game Archive (.m360)", systemImage: "shippingbox.fill")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)

                if let m360 = liveGame.m360Metadata {
                    Text(m360.badgeSummary)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(accent)
                } else {
                    Text("Import a single-file .m360 archive (Copy to Local or Link In-Place from iCloud Drive).")
                        .font(.system(size: 12))
                        .foregroundStyle(BladesTheme.textSecondary)
                }

                VStack(alignment: .leading, spacing: 10) {
                    if liveGame.m360Metadata != nil {
                        BladeActionButton(
                            viewModel.isImporting ? "Merging…" : "Merge DLC / Update (.m360)",
                            systemImage: "plus.rectangle.on.folder.fill",
                            accent: accent,
                            isPrimary: true,
                            isDisabled: viewModel.isImporting
                        ) {
                            viewModel.triggerMergeM360(for: liveGame)
                        }
                    }

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            importCopyButton
                            importLinkButton
                            importURLButton
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            importCopyButton
                            importLinkButton
                            importURLButton
                        }
                    }

                    // This sheet covers the launcher's status banner, so import results show here too.
                    if let error = viewModel.errorMessage {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.orange)
                    } else if let status = viewModel.statusMessage {
                        Text(status)
                            .font(.system(size: 12))
                            .foregroundStyle(BladesTheme.textSecondary)
                    }

                    if viewModel.hasBookmarkedAsset(for: liveGame) {
                        BladeActionButton(
                            "Unlink Archive",
                            systemImage: "link.badge.minus",
                            accent: .orange,
                            isPrimary: false,
                            isDisabled: viewModel.isImporting
                        ) {
                            viewModel.unlinkAsset(for: liveGame)
                        }
                    }
                }
            }
        }
    }

    private var importCopyButton: some View {
        BladeActionButton(
            viewModel.isImporting ? "Importing…" : "Import / Replace (.m360)",
            systemImage: "opticaldisc.fill",
            accent: BladesTheme.accent(for: .saveStates),
            isPrimary: liveGame.m360Metadata == nil,
            isDisabled: viewModel.isImporting
        ) {
            viewModel.triggerM360Import(context: .games(gameID: liveGame.gameID))
        }
    }

    private var importLinkButton: some View {
        BladeActionButton(
            "Link In-Place (.m360)",
            systemImage: "link",
            accent: BladesTheme.accent(for: .saveStates),
            isPrimary: false,
            isDisabled: viewModel.isImporting
        ) {
            viewModel.triggerM360LinkImport(context: .games(gameID: liveGame.gameID))
        }
    }

    private var importURLButton: some View {
        BladeActionButton(
            "Download from URL…",
            systemImage: "network",
            accent: BladesTheme.accent(for: .saveStates),
            isPrimary: false,
            isDisabled: viewModel.isImporting
        ) {
            viewModel.triggerURLDownload()
        }
    }
    #endif

    // MARK: - Section 5: Reset to Global Defaults

    private var resetSection: some View {
        HStack {
            BladeActionButton(
                "Reset to Global Defaults",
                systemImage: "arrow.counterclockwise",
                accent: BladesTheme.accent(for: .settings),
                isPrimary: false,
                isDisabled: currentOverride.isEmpty
            ) {
                viewModel.resetGameOverrides(for: liveGame)
            }
            Spacer()
        }
        .padding(.bottom, 12)
    }

    // MARK: - Bindings & Helpers

    private var showFPSBinding: Binding<TriStateOverride> {
        Binding(
            get: { TriStateOverride(boolValue: currentOverride.showFPS) },
            set: { newValue in
                viewModel.updateGameOverride(for: liveGame) { $0.showFPS = newValue.boolValue }
            }
        )
    }

    private var frameGenBinding: Binding<TriStateOverride> {
        Binding(
            get: { TriStateOverride(boolValue: currentOverride.frameGeneration) },
            set: { newValue in
                viewModel.updateGameOverride(for: liveGame) { $0.frameGeneration = newValue.boolValue }
            }
        )
    }

    private var executionModeBinding: Binding<ExecutionMode> {
        Binding(
            get: { currentOverride.executionMode ?? .auto },
            set: { newValue in
                viewModel.updateGameOverride(for: liveGame) { $0.executionMode = newValue == .auto ? nil : newValue }
            }
        )
    }

    private var upscaleModeBinding: Binding<UpscaleMode?> {
        Binding(
            get: { currentOverride.upscaleMode },
            set: { newValue in viewModel.updateGameOverride(for: liveGame) { $0.upscaleMode = newValue } }
        )
    }

    private var refreshRateBinding: Binding<GuestRefreshRate?> {
        Binding(
            get: { currentOverride.guestRefreshRate },
            set: { newValue in viewModel.updateGameOverride(for: liveGame) { $0.guestRefreshRate = newValue } }
        )
    }

    private var metalScaleBinding: Binding<RenderScalePreset?> {
        Binding(
            get: { currentOverride.metalRenderScale },
            set: { newValue in viewModel.updateGameOverride(for: liveGame) { $0.metalRenderScale = newValue } }
        )
    }

    private var precompileBinding: Binding<TriStateOverride> {
        Binding(
            get: { TriStateOverride(boolValue: currentOverride.precompileShadersBeforePlay) },
            set: { newValue in
                viewModel.updateGameOverride(for: liveGame) { $0.precompileShadersBeforePlay = newValue.boolValue }
            }
        )
    }

    private var renderScaleBinding: Binding<Double> {
        Binding(
            get: { currentOverride.renderScale ?? 0.0 },
            set: { newValue in
                viewModel.updateGameOverride(for: liveGame) {
                    $0.renderScale = newValue > 0.0 ? newValue : nil
                }
            }
        )
    }

    private var hapticsBinding: Binding<HapticsChoice> {
        Binding(
            get: { HapticsChoice(override: currentOverride.hapticsEnabled) },
            set: { newValue in
                viewModel.updateGameOverride(for: liveGame) { $0.hapticsEnabled = newValue.override }
            }
        )
    }

    private func hapticsLabel(_ choice: HapticsChoice) -> String {
        switch choice {
        case .global: return "Global (\(viewModel.settings.hapticsEnabled ? "On" : "Off"))"
        case .on: return "On"
        case .off: return "Off"
        }
    }

    private var touchControlsBinding: Binding<TouchControlsChoice> {
        Binding(
            get: { TouchControlsChoice(rawOverride: currentOverride.touchControlsOverride) },
            set: { newValue in
                viewModel.updateGameOverride(for: liveGame) {
                    $0.touchControlsOverride = newValue.rawOverride
                }
            }
        )
    }

    private func refreshShaderCacheStatus() {
        shaderCacheBytes = viewModel.shaderCacheSizeBytes(for: liveGame)
        shaderCacheStatusText = viewModel.shaderCacheStatus(for: liveGame)
    }

    private func badgePill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundStyle(Color.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(tint.opacity(0.24)))
            .overlay(Capsule().strokeBorder(tint.opacity(0.6), lineWidth: 1))
    }

    private func fileSize(at url: URL) -> UInt64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value
        else {
            return nil
        }
        return size
    }

    private func loadCoverImage(for game: GameEntry) -> Image? {
        if let data = GameArtworkLoader.loadArtworkData(
            for: game,
            bookmarksDirectory: viewModel.iosLayout?.bookmarksRootURL,
            useUserDefaultsBookmarkFallback: true
        ) {
            #if os(macOS)
            if let nsImg = NSImage(data: data) {
                return Image(nsImage: nsImg)
            }
            #else
            if let uiImg = UIImage(data: data) {
                return Image(uiImage: uiImg)
            }
            #endif
        }
        #if os(macOS)
        if case .macOSBundle(let bundleURL, _, _) = game.source {
            return Image(nsImage: NSWorkspace.shared.icon(forFile: bundleURL.path))
        }
        #endif
        return nil
    }
}

#if os(iOS)
/// iOS share sheet for an exported file.
struct ActivityShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif
