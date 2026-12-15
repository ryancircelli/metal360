// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// Single-game Home screen of a standalone app (`Metal360StandaloneTitleID`): cover art, title and the few actions
/// that matter. No carousel, blades or other titles.
struct StandaloneHomeView: View {
    @ObservedObject var viewModel: BladesLauncherViewModel
    @State private var precompileSession: ShaderPrecompileSession?

    private let accent = BladesTheme.accent(for: .home)

    private var game: GameEntry? { viewModel.standaloneGame }

    var body: some View {
        ZStack {
            BladesTheme.canvasBackground.ignoresSafeArea()
            VStack(spacing: 18) {
                Spacer(minLength: 12)
                cover
                Text(game?.displayName ?? "Metal360")
                    .font(.system(size: 26, weight: .heavy, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)
                    .multilineTextAlignment(.center)
                Text(statusLine)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(BladesTheme.textSecondary)
                    .multilineTextAlignment(.center)
                if let game {
                    QuickResumeBannerView(viewModel: viewModel, gameID: game.gameID)
                }
                actions
                if let error = viewModel.errorMessage {
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundStyle(.red.opacity(0.9))
                        .multilineTextAlignment(.center)
                }
                Spacer(minLength: 12)
            }
            .padding(.horizontal, 28)
            .frame(maxWidth: 520)
        }
        .sheet(isPresented: Binding(get: { precompileSession != nil }, set: { if !$0 { closePrecompile() } })) {
            if let session = precompileSession, let game {
                ShaderPrecompileSheet(
                    session: session,
                    gameName: game.displayName,
                    onFallbackLaunch: {
                        precompileSession = nil
                        viewModel.launchGame(game, saveState: nil, forcePrecompileShaders: true)
                    },
                    onClose: closePrecompile
                )
                .preferredColorScheme(.dark)
            }
        }
    }

    private var isReady: Bool { game?.source.isReadyToLaunch ?? false }

    private var statusLine: String {
        guard game != nil else { return "This app's game module is missing." }
        return isReady ? "Ready to play" : "Import your .m360 game archive to start playing."
    }

    @ViewBuilder private var cover: some View {
        if let game, let image = BladesArtworkCache.shared.image(for: game, bookmarksDirectory: viewModel.iosLayout?.bookmarksRootURL) {
            #if os(macOS)
            Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                .frame(maxHeight: 280).clipShape(RoundedRectangle(cornerRadius: 14))
            #else
            Image(uiImage: image).resizable().aspectRatio(contentMode: .fit)
                .frame(maxHeight: 280).clipShape(RoundedRectangle(cornerRadius: 14))
            #endif
        } else {
            RoundedRectangle(cornerRadius: 14)
                .fill(accent.opacity(0.25))
                .frame(width: 200, height: 200)
                .overlay(Image(systemName: "gamecontroller.fill").font(.system(size: 54)).foregroundStyle(accent))
        }
    }

    @ViewBuilder private var actions: some View {
        VStack(spacing: 10) {
            if let game, isReady {
                BladeActionButton("Play", systemImage: "play.fill", accent: accent) {
                    viewModel.launchGame(game, saveState: nil)
                }
                BladeActionButton("Precompile Shaders", systemImage: "bolt.fill", accent: accent, isPrimary: false) {
                    if let request = viewModel.headlessShaderPrecompileRequest(for: game) {
                        precompileSession = ShaderPrecompileSession(bridge: viewModel.runtimeBridge, request: request)
                    } else {
                        viewModel.launchGame(game, saveState: nil, forcePrecompileShaders: true)
                    }
                }
            } else {
                BladeActionButton("Import .m360", systemImage: "square.and.arrow.down", accent: accent) {
                    viewModel.triggerM360Import()
                }
                #if os(iOS)
                BladeActionButton("Download from URL", systemImage: "arrow.down.circle", accent: accent, isPrimary: false) {
                    viewModel.triggerURLDownload()
                }
                #endif
            }
            if let game {
                BladeActionButton("Game Settings", systemImage: "gearshape.fill", accent: accent, isPrimary: false) {
                    viewModel.openGameSettings(for: game)
                }
            }
        }
        .frame(maxWidth: 360)
    }

    private func closePrecompile() {
        precompileSession?.pause()
        precompileSession = nil
    }
}
