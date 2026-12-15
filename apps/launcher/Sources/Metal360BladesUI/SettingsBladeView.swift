// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

/// Blade 4: Video defaults, Quiet/Performance profiles, Virtual Touch Gamepad layout, and library paths / Files import.
public struct SettingsBladeView: View {
    @ObservedObject public var viewModel: BladesLauncherViewModel
    private let accent = BladesTheme.accent(for: .settings)
    @State private var storageUsage = GameStorageBreakdown()
    @State private var freeBytes: UInt64?
    @State private var showMultiplayer = false
    @State private var showAcknowledgements = false
    /// File handed to the share sheet (diagnostics bundle or saves backup).
    @State private var shareURL: URL?
    @State private var showBackupImporter = false
    @State private var pendingRestoreURL: URL?
    @ObservedObject private var multiplayer = MultiplayerSessionState.shared
    /// Mirrors `settings.gamertag`; a local copy lets the field drop a 16th character it has already shown.
    @State private var gamertagText = ""

    public init(viewModel: BladesLauncherViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                profileCard
                videoCard
                performanceCard
                touchGamepadCard
                multiplayerCard
                #if os(iOS)
                TVModeAndControllersView(display: viewModel.externalDisplay, pads: viewModel.controllerSlots)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                #endif
                libraryStorageCard
                #if os(iOS)
                saveBackupCard
                #endif
                diagnosticsCard
                acknowledgementsCard
            }
        }
        .onAppear(perform: refreshStorageOverview)
        .sheet(isPresented: $showMultiplayer) { MultiplayerView() }
        .sheet(isPresented: $showAcknowledgements) { AcknowledgementsSheetView() }
        #if os(iOS)
        .sheet(isPresented: Binding(get: { shareURL != nil }, set: { if !$0 { shareURL = nil } })) {
            if let shareURL {
                ActivityShareSheet(url: shareURL)
            }
        }
        .fileImporter(isPresented: $showBackupImporter, allowedContentTypes: [.zip]) { result in
            switch result {
            case .success(let url): pendingRestoreURL = url
            case .failure(let error): viewModel.errorMessage = "Saves restore failed: \(error.localizedDescription)"
            }
        }
        .confirmationDialog(
            "Restore saves from \(pendingRestoreURL?.lastPathComponent ?? "backup")?",
            isPresented: Binding(get: { pendingRestoreURL != nil }, set: { if !$0 { pendingRestoreURL = nil } }),
            titleVisibility: .visible
        ) {
            Button("Restore & Replace", role: .destructive) {
                if let url = pendingRestoreURL {
                    viewModel.restoreAllSavesBackup(from: url)
                    refreshStorageOverview()
                }
                pendingRestoreURL = nil
            }
            Button("Cancel", role: .cancel) { pendingRestoreURL = nil }
        } message: {
            Text("Saves in the backup replace the same files on this device. Other saves are kept.")
        }
        #endif
    }

    /// Opens the share sheet (iOS) or reveals the file in Finder (macOS).
    private func share(_ url: URL?) {
        guard let url else { return }
        #if os(iOS)
        shareURL = url
        #else
        NSWorkspace.shared.activateFileViewerSelecting([url])
        #endif
    }

    #if os(iOS)
    /// Sideloaded builds have no iCloud entitlement, so deleting or re-signing the app can lose saves.
    private var saveBackupCard: some View {
        BladeCard(accent: accent) {
            VStack(alignment: .leading, spacing: 10) {
                Label("Save Backup", systemImage: "externaldrive.badge.timemachine")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)
                Text("Back up every game's saves, profiles, achievements and savepoints to one small .zip (shader caches skipped). Keep it in Files or iCloud Drive before deleting or re-signing the app.")
                    .font(.system(size: 12))
                    .foregroundStyle(BladesTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    BladeActionButton("Export Saves Backup (.zip)", systemImage: "square.and.arrow.up", accent: accent) {
                        share(viewModel.exportAllSavesBackup())
                    }
                    BladeActionButton("Restore Saves Backup", systemImage: "square.and.arrow.down", accent: accent, isPrimary: false) {
                        showBackupImporter = true
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    #endif

    private var profileCard: some View {
        BladeCard(accent: accent) {
            VStack(alignment: .leading, spacing: 8) {
                Label("Profile", systemImage: "person.crop.circle.fill")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)
                HStack(spacing: 10) {
                    Text("Gamertag")
                        .foregroundStyle(BladesTheme.textPrimary)
                    TextField("User", text: $gamertagText)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .accessibilityLabel("Gamertag")
                    Text("\(gamertagText.count)/\(LauncherSettings.gamertagMaxLength)")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(BladesTheme.textSecondary)
                        .accessibilityLabel("\(gamertagText.count) of \(LauncherSettings.gamertagMaxLength) characters")
                }
                Text("Player 1's name in games. Up to 15 letters, digits, spaces or symbols (no emoji or accents). Leave empty to use \"User\". Applies from the next launch.")
                    .font(.system(size: 11))
                    .foregroundStyle(BladesTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { gamertagText = viewModel.settings.gamertag }
        .onChange(of: gamertagText) { _, typed in
            let clean = LauncherSettings.sanitizeGamertag(typed, trimming: false)
            if clean != typed { gamertagText = clean }
            if viewModel.settings.gamertag != clean { viewModel.settings.gamertag = clean }
        }
    }

    private var multiplayerCard: some View {
        let env = multiplayer.launchEnvironmentOverrides()
        return BladeCard(accent: accent) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Play With Friends (System Link)", systemImage: "person.2.wave.2.fill")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(BladesTheme.textPrimary)
                    Spacer()
                    BladeActionButton("Set Up", systemImage: "person.2.fill", accent: accent) { showMultiplayer = true }
                }
                ForEach(env.keys.sorted(), id: \.self) { key in
                    Text("\(key)=\(env[key] ?? "")")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(BladesTheme.textSecondary)
                }
            }
        }
    }

    private var acknowledgementsCard: some View {
        BladeCard(accent: accent) {
            HStack {
                Label("Acknowledgements", systemImage: "doc.text")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)
                Spacer()
                BladeActionButton("Licences", systemImage: "list.bullet", accent: accent) { showAcknowledgements = true }
            }
        }
    }

    private func refreshStorageOverview() {
        let overview = viewModel.storageOverview()
        storageUsage = overview.usage
        freeBytes = overview.freeBytes
    }

    /// Compact totals across every title: archives, shader caches, saves, plus device free space.
    private var storageOverviewRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label("Storage Overview", systemImage: "internaldrive.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(BladesTheme.textPrimary)
                Spacer()
                if let freeBytes {
                    Text("\(M360ArchiveMetadata.formatByteCount(freeBytes)) free")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(accent)
                }
            }
            Text("Archives \(M360ArchiveMetadata.formatByteCount(storageUsage.archiveBytes)) • Shader caches \(M360ArchiveMetadata.formatByteCount(storageUsage.shaderCacheBytes)) • Saves \(M360ArchiveMetadata.formatByteCount(storageUsage.savesBytes))")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(BladesTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var diagnosticsCard: some View {
        BladeCard(accent: accent) {
            VStack(alignment: .leading, spacing: 10) {
                Label("Diagnostics & Logs", systemImage: "stethoscope")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)
                Text("Every launch writes Metal360/Logs/metal360-<date>.log (device, memory, dlopen results, argv, engine stdout/stderr, exit code, crash breadcrumbs). Save it to iCloud Drive › Metal360 › Logs to read it on your Mac.")
                    .font(.system(size: 12))
                    .foregroundStyle(BladesTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                BladeActionButton(
                    "Share Latest Log & Crash",
                    systemImage: "square.and.arrow.up.on.square",
                    accent: accent,
                    isDisabled: viewModel.diagnostics == nil
                ) {
                    share(viewModel.makeDiagnosticExport())
                }
                HStack(spacing: 10) {
                    DiagnosticExportControls(viewModel: viewModel, title: "Export / Save Latest Log to iCloud")
                    BladeActionButton("View Log", systemImage: "doc.text.magnifyingglass", accent: accent, isPrimary: false) {
                        viewModel.showDiagnosticsSheet = true
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var videoCard: some View {
        BladeCard(accent: accent) {
            VStack(alignment: .leading, spacing: 12) {
                Label("Video Defaults", systemImage: "display")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)

                Toggle("Start in Fullscreen (Solo)", isOn: $viewModel.settings.video.fullscreen)
                    .foregroundStyle(BladesTheme.textPrimary)

                Toggle("Enable VSync", isOn: $viewModel.settings.video.vsync)
                    .foregroundStyle(BladesTheme.textPrimary)

                Toggle("Show FPS Counter", isOn: $viewModel.settings.video.showFPS)
                    .foregroundStyle(BladesTheme.textPrimary)

                Toggle("Precompile Shaders Before Play", isOn: $viewModel.settings.video.precompileShadersBeforePlay)
                    .foregroundStyle(BladesTheme.textPrimary)

                VStack(alignment: .leading, spacing: 2) {
                    Toggle("Frame Generation (2×)", isOn: $viewModel.settings.frameGeneration)
                        .foregroundStyle(BladesTheme.textPrimary)
                    Text("Smooths 30→60 or 60→120 FPS on GPU (adds ~1 frame latency)")
                        .font(.system(size: 11))
                        .foregroundStyle(BladesTheme.textSecondary)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("Refresh Rate")
                            .foregroundStyle(BladesTheme.textPrimary)
                        Spacer()
                        Picker("Refresh Rate", selection: $viewModel.settings.guestRefreshRate) {
                            ForEach(GuestRefreshRate.allCases) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.menu)
                    }
                    Text("120 Hz lets titles that pace to the display run at 60 FPS. Applies on next launch.")
                        .font(.system(size: 11))
                        .foregroundStyle(BladesTheme.textSecondary)
                }

                HStack {
                    Text("MetalFX Spatial Upscaling")
                        .foregroundStyle(BladesTheme.textPrimary)
                    Spacer()
                    Picker("MetalFX Spatial Upscaling", selection: $viewModel.settings.upscaleMode) {
                        ForEach(UpscaleMode.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 260)
                }

                HStack {
                    Text("Metal Render Scale")
                        .foregroundStyle(BladesTheme.textPrimary)
                    Spacer()
                    Picker("Metal Render Scale", selection: $viewModel.settings.metalRenderScale) {
                        ForEach(RenderScalePreset.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 260)
                }

                HStack {
                    Text("Render Scale")
                        .foregroundStyle(BladesTheme.textPrimary)
                    Spacer()
                    Picker("Render Scale", selection: $viewModel.settings.video.renderScale) {
                        Text("0.75x").tag(0.75)
                        Text("1.0x").tag(1.0)
                        Text("1.5x").tag(1.5)
                        Text("2.0x").tag(2.0)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 260)
                }
            }
        }
    }

    private var performanceCard: some View {
        BladeCard(accent: accent) {
            VStack(alignment: .leading, spacing: 10) {
                Label("Thermal & Performance Mode", systemImage: "cpu")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)

                HStack(spacing: 10) {
                    ForEach(PerformanceProfile.allCases) { profile in
                        let active = viewModel.settings.performanceProfile == profile
                        Button {
                            viewModel.settings.performanceProfile = profile
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(profile.displayName)
                                    .font(.system(size: 13, weight: .bold, design: .rounded))
                                Text(profile.detail)
                                    .font(.system(size: 11))
                                    .opacity(0.8)
                            }
                            .foregroundStyle(active ? Color.black : BladesTheme.textPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(active ? accent : Color.white.opacity(0.08))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Execution Engine")
                            .foregroundStyle(BladesTheme.textPrimary)
                        Spacer()
                        Picker("Execution Engine", selection: $viewModel.settings.executionEngine) {
                            ForEach(ExecutionEngineMode.allCases) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.menu)
                    }
                    Text("Force Zero-JIT VM runs any game in the Universal PPC VM (librexppc-vm.dylib) instead of its bundled AOT dylib, so you can compare the two. A per-game Execution setting still wins.")
                        .font(.system(size: 11))
                        .foregroundStyle(BladesTheme.textSecondary)
                }

                #if os(iOS)
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Quick Resume", isOn: $viewModel.settings.quickResumeEnabled)
                        .foregroundStyle(BladesTheme.textPrimary)
                    Text("Saves your game when you leave the app, so you can jump straight back in after iOS closes it. Needs an engine build with save states.")
                        .font(.system(size: 11))
                        .foregroundStyle(BladesTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                #endif
            }
        }
    }

    private var touchGamepadCard: some View {
        BladeCard(accent: accent) {
            VStack(alignment: .leading, spacing: 12) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Label("Virtual Touch Gamepad (iOS)", systemImage: "hand.tap.fill")
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                            .foregroundStyle(BladesTheme.textPrimary)
                        Spacer()
                        BladeActionButton("Preview & Edit Layout", systemImage: "slider.horizontal.below.rectangle", accent: accent) {
                            viewModel.showTouchGamepadEditor = true
                        }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Virtual Touch Gamepad (iOS)", systemImage: "hand.tap.fill")
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                            .foregroundStyle(BladesTheme.textPrimary)
                        BladeActionButton("Preview & Edit Layout", systemImage: "slider.horizontal.below.rectangle", accent: accent) {
                            viewModel.showTouchGamepadEditor = true
                        }
                    }
                }

                Toggle("Auto-hide when Bluetooth/MFi controller is connected", isOn: $viewModel.settings.touchPad.autoHideWithHardwareController)
                    .foregroundStyle(BladesTheme.textPrimary)

                Toggle("Haptic Feedback on Virtual Buttons", isOn: $viewModel.settings.touchPad.hapticFeedbackEnabled)
                    .foregroundStyle(BladesTheme.textPrimary)

                Toggle("Game Rumble Haptics (Taptic Engine)", isOn: $viewModel.settings.hapticsEnabled)
                    .foregroundStyle(BladesTheme.textPrimary)

                HStack {
                    Text("Thumbstick Anchor")
                        .foregroundStyle(BladesTheme.textPrimary)
                    Spacer()
                    Picker("Thumbstick Anchor", selection: $viewModel.settings.touchPad.thumbstickMode) {
                        ForEach(TouchStickMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 200)
                }
            }
        }
    }

    private var libraryStorageCard: some View {
        BladeCard(accent: accent) {
            VStack(alignment: .leading, spacing: 10) {
                #if os(macOS)
                Label("macOS Library & Savepoints", systemImage: "folder.fill")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Launchers Folder")
                        .font(.caption)
                        .foregroundStyle(BladesTheme.textSecondary)
                    TextField("~/Games/Launchers", text: $viewModel.settings.launchersDirectoryPath)
                        .textFieldStyle(.roundedBorder)

                    Text("Application Support Root")
                        .font(.caption)
                        .foregroundStyle(BladesTheme.textSecondary)
                    TextField("~/Library/Application Support", text: $viewModel.settings.applicationSupportDirectoryPath)
                        .textFieldStyle(.roundedBorder)
                }

                BladeActionButton("Rescan Folders", systemImage: "arrow.clockwise", accent: accent, isPrimary: false) {
                    viewModel.refreshLibrary()
                    refreshStorageOverview()
                }
                #else
                Label("iOS Retail Archive Import (.m360)", systemImage: "opticaldisc.fill")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)
                Text("Import .m360 archives (auto-routed by Title ID) or place .m360 files in Metal360/Assets/ via the iOS Files app.")
                    .font(.system(size: 12))
                    .foregroundStyle(BladesTheme.textSecondary)
                BladeActionButton("Refresh Library", systemImage: "arrow.clockwise", accent: accent) {
                    viewModel.refreshLibrary()
                    refreshStorageOverview()
                }
                #endif
                Divider().overlay(Color.white.opacity(0.08))
                storageOverviewRow
            }
        }
    }
}
