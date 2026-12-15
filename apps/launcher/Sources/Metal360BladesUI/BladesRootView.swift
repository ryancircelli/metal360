// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// Root view: the blades dashboard (or a standalone app's single-game home), driven by touch, controller and keyboard.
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
        BladesDashboardView(viewModel: viewModel)
            .focusable()
            .focusEffectDisabled()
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
            .onKeyPress(characters: CharacterSet(charactersIn: "[]1234yY")) { press in
                switch press.characters {
                case "[": viewModel.previousBlade()
                case "]": viewModel.nextBlade()
                case "1", "2", "3", "4":
                    let index = Int(press.characters)! - 1
                    viewModel.selectBlade(BladeTab.dashboardBlades[index])
                case "y", "Y": viewModel.showDiagnosticsSheet.toggle()
                default: return .ignored
                }
                return .handled
            }
    }
}
