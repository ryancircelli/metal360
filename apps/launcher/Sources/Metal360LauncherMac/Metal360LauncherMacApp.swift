// SPDX-License-Identifier: 0BSD

import Metal360BladesUI
import Metal360LauncherCore
import SwiftUI

@main
struct Metal360LauncherMacApp: App {
    @StateObject private var viewModel = BladesLauncherViewModel()

    var body: some Scene {
        WindowGroup("Metal360 Blades Launcher") {
            BladesRootView(viewModel: viewModel)
                .frame(minWidth: 920, minHeight: 580)
                .preferredColorScheme(.dark)
        }
        .commands {
            CommandMenu("Blades") {
                ForEach(BladeTab.allCases) { blade in
                    Button(blade.title) {
                        viewModel.selectBlade(blade)
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(blade.rawValue + 1)")), modifiers: .command)
                }
                Divider()
                Button("Refresh Library") {
                    viewModel.refreshLibrary()
                }
                .keyboardShortcut("r", modifiers: .command)
            }
        }
    }
}
