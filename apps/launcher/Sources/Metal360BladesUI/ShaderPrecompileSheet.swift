// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

#if os(iOS)
import UIKit
#endif

/// Foreground "Precompile Shaders" sheet: warms the Metal cache without booting the game.
/// Keeps the screen awake, polls progress at 5 Hz, and on iOS pauses (progress saved) when the app
/// leaves the foreground, resuming when it returns.
struct ShaderPrecompileSheet: View {
    @StateObject private var session: ShaderPrecompileSession
    let gameName: String
    let onFallbackLaunch: () -> Void
    let onClose: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @State private var previousIdleTimerDisabled = false
    #endif

    private let accent = BladesTheme.accent(for: .games)

    init(session: ShaderPrecompileSession, gameName: String, onFallbackLaunch: @escaping () -> Void, onClose: @escaping () -> Void) {
        _session = StateObject(wrappedValue: session)
        self.gameName = gameName
        self.onFallbackLaunch = onFallbackLaunch
        self.onClose = onClose
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            BladeCard(accent: accent) {
                VStack(alignment: .leading, spacing: 14) {
                    Label("Precompile Shaders", systemImage: "flame.fill")
                        .font(BladesTheme.font(18, .heavy))
                        .foregroundStyle(BladesTheme.textPrimary)
                    Text(gameName)
                        .font(BladesTheme.font(13, .semibold))
                        .foregroundStyle(BladesTheme.textSecondary)

                    if let fraction = session.fractionComplete {
                        AeroProgressBar(value: fraction, accent: accent)
                            .animation(.easeOut(duration: 0.2), value: fraction)
                    } else if session.isWorking {
                        ProgressView().tint(accent)
                    }

                    Text(session.statusText)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(statusColor)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Elapsed \(session.elapsedText)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(BladesTheme.textSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            buttons
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(minWidth: 320, maxWidth: .infinity, alignment: .leading)
        .aeroBackdrop(.games)
        .interactiveDismissDisabled(session.isWorking)
        .onAppear {
            #if os(iOS)
            previousIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
            #endif
            session.start()
        }
        .onDisappear {
            session.pause()
            #if os(iOS)
            UIApplication.shared.isIdleTimerDisabled = previousIdleTimerDisabled
            #endif
        }
        #if os(iOS)
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background, .inactive: session.systemPause()
            case .active: session.systemResume()
            @unknown default: break
            }
        }
        #endif
    }

    @ViewBuilder
    private var buttons: some View {
        HStack(spacing: 10) {
            switch session.phase {
            case .running, .pausing:
                BladeActionButton(
                    session.phase == .pausing ? "Pausing…" : "Pause",
                    systemImage: "pause.fill",
                    accent: accent,
                    isPrimary: true,
                    isDisabled: session.phase == .pausing
                ) {
                    session.pause()
                }
                BladeActionButton("Cancel", systemImage: "xmark", accent: .orange, isPrimary: false) {
                    session.pause()
                    onClose()
                }
            case .idle, .paused, .failed:
                BladeActionButton("Resume", systemImage: "play.fill", accent: accent, isPrimary: true) {
                    session.resume()
                }
                BladeActionButton("Close", systemImage: "xmark", accent: .orange, isPrimary: false, action: onClose)
            case .completed:
                BladeActionButton("Done", systemImage: "checkmark", accent: accent, isPrimary: true, action: onClose)
            case .unavailable:
                BladeActionButton("Launch & Precompile Instead", systemImage: "bolt.fill", accent: accent, isPrimary: true, action: onFallbackLaunch)
                BladeActionButton("Close", systemImage: "xmark", accent: .orange, isPrimary: false, action: onClose)
            }
        }
    }

    private var statusColor: Color {
        switch session.phase {
        case .completed: return BladesTheme.accent(for: .home)
        case .failed, .unavailable: return .orange
        default: return BladesTheme.textPrimary
        }
    }
}
