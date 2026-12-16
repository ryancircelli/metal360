// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// System blade: everyday graphics and controls first; power-user tools folded away below.
/// Rows 0–4 carry the controller focus ring (`settingsCardIndex`, see `activatePrimary`).
public struct SettingsBladeView: View {
    @ObservedObject public var viewModel: BladesLauncherViewModel
    private let isWide: Bool
    private let accent = BladesTheme.accent(for: .settings)
    @State private var showMoreGraphics = false
    @State private var showMoreControls = false
    @State private var showAdvanced = false
    @State private var showAcknowledgements = false
    @State private var storageUsage = GameStorageBreakdown()
    @State private var freeBytes: UInt64?
    /// Mirrors `settings.gamertag`; a local copy lets the field drop a 16th character it has already shown.
    @State private var playerName = ""

    public init(viewModel: BladesLauncherViewModel, isWide: Bool = false) {
        self.viewModel = viewModel
        self.isWide = isWide
    }

    public var body: some View {
        BladeColumns(isWide: isWide) {
            graphics
            controls
        } trailing: {
            gameplay
            tools
        }
        .tint(BladesTheme.emerald)
        .sheet(isPresented: $showAcknowledgements) {
            AcknowledgementsSheetView().preferredColorScheme(.dark)
        }
        .onAppear { playerName = viewModel.settings.gamertag }
        .onChange(of: playerName) { _, typed in
            let clean = LauncherSettings.sanitizeGamertag(typed, trimming: false)
            if clean != typed { playerName = clean }
            if viewModel.settings.gamertag != clean { viewModel.settings.gamertag = clean }
        }
    }

    private func focused(_ index: Int) -> Bool {
        viewModel.selectedBlade == .settings && viewModel.settingsCardIndex == index && viewModel.isControllerConnected
    }

    // MARK: Graphics

    private var graphics: some View {
        VStack(alignment: .leading, spacing: 8) {
            BladeSectionHeader(title: "Graphics")
            BladeGroup {
                SettingToggleRow(icon: "sparkles.tv.fill", tint: BladesTheme.emerald, title: "MetalFX Upscaling",
                                 subtitle: "Sharper picture from a lower internal resolution",
                                 isOn: Binding(get: { viewModel.settings.upscaleMode == .metalFX },
                                               set: { viewModel.settings.upscaleMode = $0 ? .metalFX : .off }),
                                 isFocused: focused(0))
                SettingToggleRow(icon: "square.stack.3d.forward.dottedline.fill", tint: BladesTheme.emerald, title: "Frame Generation (2×)",
                                 subtitle: "Smoother motion, slight input delay",
                                 isOn: $viewModel.settings.frameGeneration, isFocused: focused(1))
                SettingPickerRow(icon: "aspectratio.fill", tint: BladesTheme.emerald, title: "Render Scale", isFocused: focused(2)) {
                    Picker("Render Scale", selection: $viewModel.settings.metalRenderScale) {
                        ForEach(RenderScalePreset.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 220)
                }
                SettingToggleRow(icon: "speedometer", tint: BladesTheme.emerald, title: "Show FPS",
                                 isOn: $viewModel.settings.video.showFPS, isFocused: focused(3))
                DisclosureRow(title: "More graphics", isExpanded: $showMoreGraphics)
                if showMoreGraphics {
                    SettingPickerRow(icon: "display", tint: BladesTheme.silver, title: "Refresh Rate",
                                     subtitle: "120 Hz lets titles that pace to the display run at 60 FPS") {
                        Picker("Refresh Rate", selection: $viewModel.settings.guestRefreshRate) {
                            ForEach(GuestRefreshRate.allCases) { Text($0.shortLabel).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 160)
                    }
                    SettingPickerRow(icon: "square.resize", tint: BladesTheme.silver, title: "Output Resolution") {
                        Picker("Output Resolution", selection: $viewModel.settings.video.renderScale) {
                            Text("0.75×").tag(0.75)
                            Text("1×").tag(1.0)
                            Text("1.5×").tag(1.5)
                            Text("2×").tag(2.0)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 220)
                    }
                    SettingToggleRow(icon: "bolt.fill", tint: BladesTheme.silver, title: "Precompile Shaders Before Play",
                                     subtitle: "Longer first load, fewer hitches while playing",
                                     isOn: $viewModel.settings.video.precompileShadersBeforePlay)
                    SettingToggleRow(icon: "rectangle.split.3x1", tint: BladesTheme.silver, title: "VSync", isOn: $viewModel.settings.video.vsync)
                    #if os(macOS)
                    SettingToggleRow(icon: "arrow.up.left.and.arrow.down.right", tint: BladesTheme.silver, title: "Start in Fullscreen",
                                     isOn: $viewModel.settings.video.fullscreen)
                    #endif
                }
            }
        }
    }

    // MARK: Controls

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            BladeSectionHeader(title: "Controls")
            BladeGroup {
                BladeRow(icon: "hand.tap.fill", tint: BladesTheme.cyan, title: "Touch Layout",
                         subtitle: "Button positions, size, opacity and gyro aim", isFocused: focused(4)) {
                    viewModel.showTouchGamepadEditor = true
                }
                #if os(iOS)
                SettingToggleRow(icon: "iphone.radiowaves.left.and.right", tint: BladesTheme.cyan, title: "Rumble",
                                 subtitle: "Feel game vibration through the Taptic Engine", isOn: $viewModel.settings.hapticsEnabled)
                #endif
                SettingToggleRow(icon: "hand.point.up.braille.fill", tint: BladesTheme.cyan, title: "Button Haptics",
                                 isOn: $viewModel.settings.touchPad.hapticFeedbackEnabled)
                DisclosureRow(title: "More controls", isExpanded: $showMoreControls)
                if showMoreControls {
                    SettingToggleRow(icon: "gamecontroller.fill", tint: BladesTheme.silver, title: "Hide Touch Controls with a Controller",
                                     isOn: $viewModel.settings.touchPad.autoHideWithHardwareController)
                    SettingPickerRow(icon: "circle.dotted", tint: BladesTheme.silver, title: "Thumbstick") {
                        Picker("Thumbstick", selection: $viewModel.settings.touchPad.thumbstickMode) {
                            ForEach(TouchStickMode.allCases) { Text($0.displayName).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 180)
                    }
                }
            }
        }
    }

    // MARK: Gameplay

    private var gameplay: some View {
        VStack(alignment: .leading, spacing: 8) {
            BladeSectionHeader(title: "Gameplay")
            BladeGroup {
                SettingPickerRow(icon: "thermometer.medium", tint: accent, title: "Performance",
                                 subtitle: viewModel.settings.performanceProfile.detail) {
                    Picker("Performance", selection: $viewModel.settings.performanceProfile) {
                        ForEach(PerformanceProfile.allCases) { Text($0 == .quiet ? "Quiet" : $0.displayName).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 280)
                }
                #if os(iOS)
                SettingToggleRow(icon: "bolt.horizontal.circle.fill", tint: accent, title: "Quick Resume",
                                 subtitle: "Saves your spot when you leave the app",
                                 isOn: $viewModel.settings.quickResumeEnabled)
                #endif
                SettingPickerRow(icon: "person.crop.circle.fill", tint: accent, title: "Player Name",
                                 subtitle: "Shown in games. Up to \(LauncherSettings.gamertagMaxLength) characters; applies next launch.") {
                    TextField("User", text: $playerName)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .frame(maxWidth: 180)
                        .accessibilityLabel("Player name")
                }
            }
        }
    }

    // MARK: Tools

    private var tools: some View {
        VStack(alignment: .leading, spacing: 8) {
            BladeSectionHeader(title: "Tools & About")
            BladeGroup {
                BladeRow(icon: "stethoscope", tint: viewModel.failureReport == nil ? BladesTheme.silver : Color.orange,
                         title: "Diagnostics & Logs",
                         subtitle: viewModel.failureReport == nil ? "Logs, crash reports and the Wi-Fi dashboard" : "The last session had a problem") {
                    viewModel.showDiagnosticsSheet = true
                }
                DisclosureRow(title: "Advanced", isExpanded: $showAdvanced)
                if showAdvanced { advanced }
                BladeRow(icon: "doc.text", tint: BladesTheme.silver, title: "Acknowledgements") {
                    showAcknowledgements = true
                }
            }
        }
    }

    @ViewBuilder private var advanced: some View {
        SettingPickerRow(icon: "cpu", tint: BladesTheme.silver, title: "Execution Engine",
                         subtitle: "A game's own setting in Manage still wins.") {
            Picker("Execution Engine", selection: $viewModel.settings.executionEngine) {
                ForEach(ExecutionEngineMode.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.menu)
            .tint(BladesTheme.accentInk(BladesTheme.amber))
        }
        #if os(macOS)
        SettingPickerRow(icon: "folder.fill", tint: BladesTheme.silver, title: "Games Folder") {
            TextField("~/Games/Launchers", text: $viewModel.settings.launchersDirectoryPath)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 260)
        }
        SettingPickerRow(icon: "folder", tint: BladesTheme.silver, title: "Support Folder") {
            TextField("~/Library/Application Support", text: $viewModel.settings.applicationSupportDirectoryPath)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 260)
        }
        #endif
        BladeRow(icon: "internaldrive.fill", tint: BladesTheme.silver, title: "Storage",
                 subtitle: storageLine) {
            viewModel.refreshLibrary()
            refreshStorage()
        }
        .onAppear(perform: refreshStorage)
    }

    private var storageLine: String {
        let fmt = M360ArchiveMetadata.formatByteCount
        var line = "Games \(fmt(storageUsage.archiveBytes)) · Shaders \(fmt(storageUsage.shaderCacheBytes)) · Saves \(fmt(storageUsage.savesBytes))"
        if let freeBytes { line += " · \(fmt(freeBytes)) free" }
        return line + ". Tap to rescan."
    }

    private func refreshStorage() {
        let overview = viewModel.storageOverview()
        storageUsage = overview.usage
        freeBytes = overview.freeBytes
    }
}

// MARK: - Row building blocks

/// Title (and optional detail) with a trailing switch.
struct SettingToggleRow: View {
    let icon: String
    let tint: Color
    let title: String
    var subtitle: String?
    @Binding var isOn: Bool
    var isFocused = false

    var body: some View {
        BladeRow(icon: icon, tint: tint, title: title, subtitle: subtitle, isFocused: isFocused, action: nil) {
            Toggle(title, isOn: $isOn).labelsHidden()
        }
    }
}

/// Title with any trailing control; wraps the control under the title when the row is narrow.
struct SettingPickerRow<Control: View>: View {
    let icon: String
    let tint: Color
    let title: String
    var subtitle: String?
    var isFocused = false
    @ViewBuilder var control: () -> Control

    var body: some View {
        ViewThatFits(in: .horizontal) {
            BladeRow(icon: icon, tint: tint, title: title, subtitle: subtitle, isFocused: isFocused, action: nil) {
                control().fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                BladeRow(icon: icon, tint: tint, title: title, subtitle: subtitle, isFocused: isFocused, action: nil) { EmptyView() }
                control()
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }
        }
    }
}

/// "More …" row that folds a group of power-user settings in and out.
struct DisclosureRow: View {
    let title: String
    @Binding var isExpanded: Bool

    var body: some View {
        Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { isExpanded.toggle() }
        } label: {
            HStack {
                Text(title)
                    .font(BladesTheme.font(14, .semibold))
                Spacer()
                Image(systemName: "chevron.down")
                    .font(.system(size: 12, weight: .bold))
                    .rotationEffect(.degrees(isExpanded ? 180 : 0))
            }
            .foregroundStyle(BladesTheme.textSecondary)
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
    }
}
