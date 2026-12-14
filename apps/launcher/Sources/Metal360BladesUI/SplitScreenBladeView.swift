// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// Blade 3: Local 2–4 Player Split Screen configurator (macOS) with clean iOS fallback.
public struct SplitScreenBladeView: View {
    @ObservedObject public var viewModel: BladesLauncherViewModel
    private let accent = BladesTheme.accent(for: .splitScreen)

    public init(viewModel: BladesLauncherViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        #if os(iOS)
        iOSFallbackView
        #else
        macOSConfiguratorView
        #endif
    }

    private var macOSConfiguratorView: some View {
        VStack(alignment: .leading, spacing: 16) {
            BladeCard(accent: accent, isHighlighted: true) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(viewModel.selectedGame?.displayName ?? "No Game Selected")
                                .font(.system(size: 20, weight: .bold, design: .rounded))
                                .foregroundStyle(BladesTheme.textPrimary)
                            Text("Launches local multi-instance copies with isolated controller claims and LAN port offsets.")
                                .font(.system(size: 12))
                                .foregroundStyle(BladesTheme.textSecondary)
                        }
                        Spacer()
                        viewportPreviewGrid(copies: viewModel.settings.splitScreen.copies)
                    }

                    Divider().overlay(Color.white.opacity(0.12))

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Copy Count (2–4 Players)")
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(BladesTheme.textPrimary)

                        HStack(spacing: 10) {
                            ForEach(2...4, id: \.self) { count in
                                let active = viewModel.settings.splitScreen.copies == count
                                Button {
                                    viewModel.settings.splitScreen.copies = count
                                } label: {
                                    Text("\(count) Copies")
                                        .font(.system(size: 13, weight: .bold, design: .rounded))
                                        .foregroundStyle(active ? Color.black : BladesTheme.textPrimary)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 10)
                                        .background(
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .fill(active ? accent : Color.white.opacity(0.08))
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Audio Routing")
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(BladesTheme.textPrimary)

                        HStack(spacing: 10) {
                            ForEach(SplitScreenAudioMode.allCases) { mode in
                                let active = viewModel.settings.splitScreen.audioMode == mode
                                Button {
                                    viewModel.settings.splitScreen.audioMode = mode
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(mode.displayName)
                                            .font(.system(size: 13, weight: .bold, design: .rounded))
                                        Text(mode.detail)
                                            .font(.system(size: 11))
                                            .opacity(0.82)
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
                    }

                    HStack(spacing: 12) {
                        Text("REX_SPLIT_SCREEN_COPIES=\(viewModel.settings.splitScreen.copies)   REX_UI_SPLIT_SCREEN_AUDIO=\(viewModel.settings.splitScreen.audioMode.rawValue)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(BladesTheme.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.32)))

                        Spacer()

                        BladeActionButton(
                            "Launch \(viewModel.settings.splitScreen.copies)-Player Split Screen",
                            systemImage: "play.fill",
                            accent: accent,
                            isPrimary: true,
                            isDisabled: viewModel.selectedGame == nil
                        ) {
                            viewModel.launchSelectedSplitScreen()
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func viewportPreviewGrid(copies: Int) -> some View {
        let cells = Array(1...copies)
        return VStack(spacing: 4) {
            if copies == 2 {
                HStack(spacing: 4) {
                    ForEach(cells, id: \.self) { idx in
                        viewportCell("P\(idx)")
                    }
                }
            } else {
                HStack(spacing: 4) {
                    viewportCell("P1")
                    viewportCell("P2")
                }
                HStack(spacing: 4) {
                    viewportCell("P3")
                    if copies >= 4 {
                        viewportCell("P4")
                    } else {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.white.opacity(0.04))
                            .frame(width: 44, height: 24)
                    }
                }
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.35)))
    }

    private func viewportCell(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundStyle(Color.black)
            .frame(width: 44, height: 24)
            .background(RoundedRectangle(cornerRadius: 4).fill(accent.opacity(0.9)))
    }

    private var iOSFallbackView: some View {
        BladeCard(accent: accent) {
            VStack(alignment: .leading, spacing: 12) {
                Label("Split Screen Is Available on macOS", systemImage: "macbook.and.iphone")
                    .font(.system(size: 18, weight: .bold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)
                Text("iOS runs one Metal360 title inside the active app process. Connect a Bluetooth controller or use the Virtual Touch Gamepad for Solo play on iPhone and iPad.")
                    .font(.system(size: 13))
                    .foregroundStyle(BladesTheme.textSecondary)
                BladeActionButton("Launch Selected Game Solo", systemImage: "play.fill", accent: BladesTheme.accent(for: .games), isDisabled: viewModel.selectedGame == nil) {
                    viewModel.launchSelectedSolo(saveState: nil)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
