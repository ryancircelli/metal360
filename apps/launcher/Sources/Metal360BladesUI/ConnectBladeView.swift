// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// Connect blade: TV Mode, controller slots and local / online play with friends.
struct ConnectBladeView: View {
    @ObservedObject var viewModel: BladesLauncherViewModel
    @ObservedObject private var room = MultiplayerRoomClient.shared
    @ObservedObject private var session = MultiplayerSessionState.shared
    var isWide = false
    @State private var showFriends = false
    private let accent = BladesTheme.accent(for: .splitScreen)

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            #if os(iOS)
            if let game = viewModel.selectedGame, GamesBladeView.canPlay(game) {
                BladeActionButton("Play \(game.displayName)", systemImage: "play.fill", accent: accent, fillsWidth: true) {
                    viewModel.launchGame(game, saveState: nil)
                }
            }
            #endif
            columns
        }
        .sheet(isPresented: $showFriends) {
            MultiplayerView()
                .preferredColorScheme(.dark)
                #if os(macOS)
                .frame(minWidth: 520, minHeight: 560)
                #endif
        }
    }

    private var columns: some View {
        BladeColumns(isWide: isWide) {
            #if os(iOS)
            VStack(alignment: .leading, spacing: 8) {
                BladeSectionHeader(title: "TV & Controllers")
                TVModeAndControllersView(display: viewModel.externalDisplay, pads: viewModel.controllerSlots)
            }
            #else
            VStack(alignment: .leading, spacing: 8) {
                BladeSectionHeader(title: "Split Screen")
                SplitScreenBladeView(viewModel: viewModel)
            }
            #endif
        } trailing: {
            VStack(alignment: .leading, spacing: 8) {
                BladeSectionHeader(title: "Play With Friends")
                BladeGroup {
                    BladeRow(icon: "person.2.wave.2.fill", tint: BladesTheme.violet, title: "Play with friends",
                             subtitle: friendsStatus) {
                        showFriends = true
                    }
                }
            }
        }
    }

    private var friendsStatus: String {
        if let code = room.roomCode { return "In room \(code)" }
        let overrides = session.launchEnvironmentOverrides().count
        return overrides > 0
            ? "Set up · applies when the next game starts"
            : "Same Wi-Fi, a direct address, or an online room you host"
    }
}
