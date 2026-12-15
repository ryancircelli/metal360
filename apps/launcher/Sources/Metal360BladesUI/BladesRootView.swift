// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// Root multiplatform 2008 NXE-inspired Metal360 Console Home Screen supporting Controller, Touch swipe, and Keyboard/Mouse.
public struct BladesRootView: View {
    @ObservedObject public var viewModel: BladesLauncherViewModel

    public init(viewModel: BladesLauncherViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        content
            .sheet(isPresented: $viewModel.showDiagnosticsSheet) {
                DiagnosticsSheet(viewModel: viewModel)
                    .preferredColorScheme(.dark)
                    #if os(macOS)
                    .frame(minWidth: 620, minHeight: 480)
                    #endif
            }
            .sheet(item: $viewModel.gameSettingsTarget) { game in
                GameSettingsView(viewModel: viewModel, game: game)
                    .preferredColorScheme(.dark)
                    #if os(macOS)
                    .frame(minWidth: 560, minHeight: 540)
                    #endif
            }
            #if os(iOS)
            .fullScreenCover(isPresented: $viewModel.showTouchGamepadEditor) {
                TouchGamepadOverlayView(
                    layout: $viewModel.settings.touchPad,
                    hardwareControllerConnected: viewModel.isControllerConnected,
                    onSnapshotChange: { viewModel.forwardTouchSnapshot($0) },
                    onDismiss: { viewModel.showTouchGamepadEditor = false }
                )
                .preferredColorScheme(.dark)
            }
            .fullScreenCover(isPresented: $viewModel.isGameHostPresented) {
                GameHostView(viewModel: viewModel)
                    .preferredColorScheme(.dark)
            }
            #else
            .sheet(isPresented: $viewModel.showTouchGamepadEditor) {
                TouchGamepadOverlayView(
                    layout: $viewModel.settings.touchPad,
                    hardwareControllerConnected: viewModel.isControllerConnected,
                    onDismiss: { viewModel.showTouchGamepadEditor = false }
                )
                .frame(minWidth: 680, minHeight: 420)
            }
            #endif
            .task {
                viewModel.gameSession.isQuickResumeEnabled = { [weak vm = viewModel] in
                    vm?.settings.quickResumeEnabled ?? true
                }
                // A standalone app with a Quick Resume waiting shows its Home card instead of starting a fresh game.
                // (`games` may still be empty here, so match the index by title id.)
                let waiting = viewModel.standaloneTitleID.flatMap { id in
                    viewModel.quickResumeStore?.entries().first { $0.titleId.uppercased() == id }
                }
                if waiting == nil {
                    viewModel.autoLaunchStandaloneIfReady()
                }
            }
    }

    @ViewBuilder private var content: some View {
        if viewModel.isStandalone {
            StandaloneHomeView(viewModel: viewModel)
        } else {
            multiGameHome
        }
    }

    private var multiGameHome: some View {
        NXEConsoleHomeView(viewModel: viewModel)
            .safeAreaInset(edge: .top, spacing: 0) { QuickResumeBannerView(viewModel: viewModel) }
            .simultaneousGesture(
                DragGesture(minimumDistance: 28, coordinateSpace: .local)
                    .onEnded { value in
                        let dx = value.translation.width
                        let dy = value.translation.height
                        if abs(dx) > abs(dy) * 1.25 {
                            if dx < -36 {
                                viewModel.moveSelection(delta: 1)
                            } else if dx > 36 {
                                viewModel.moveSelection(delta: -1)
                            }
                        } else if abs(dy) > abs(dx) * 1.25 {
                            if dy < -36 {
                                viewModel.nextBlade()
                            } else if dy > 36 {
                                viewModel.previousBlade()
                            }
                        }
                    }
            )
            .focusable()
            .onKeyPress(.upArrow) {
                viewModel.previousBlade()
                return .handled
            }
            .onKeyPress(.downArrow) {
                viewModel.nextBlade()
                return .handled
            }
            .onKeyPress(.leftArrow) {
                viewModel.moveSelection(delta: -1)
                return .handled
            }
            .onKeyPress(.rightArrow) {
                viewModel.moveSelection(delta: 1)
                return .handled
            }
            .onKeyPress(.return) {
                viewModel.activatePrimary()
                return .handled
            }
            .onKeyPress(.escape) {
                viewModel.handleBack()
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "[]12345yY")) { press in
                switch press.characters {
                case "[": viewModel.previousBlade()
                case "]": viewModel.nextBlade()
                case "1": viewModel.selectBlade(.home)
                case "2": viewModel.selectBlade(.games)
                case "3": viewModel.selectBlade(.saveStates)
                case "4": viewModel.selectBlade(.splitScreen)
                case "5": viewModel.selectBlade(.settings)
                case "y", "Y": viewModel.showDiagnosticsSheet.toggle()
                default: return .ignored
                }
                return .handled
            }
    }
}
