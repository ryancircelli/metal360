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
                ForEach(Array(BladeTab.dashboardBlades.enumerated()), id: \.element) { index, blade in
                    Button(blade.dashboardTitle) {
                        viewModel.selectBlade(blade)
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                }
                Divider()
                Button("Refresh Library") {
                    viewModel.refreshLibrary()
                }
                .keyboardShortcut("r", modifiers: .command)
                #if os(macOS)
                Divider()
                OpenPackerButton()
                #endif
            }
        }
        #if os(macOS)
        Window(OpenPackerButton.title, id: OpenPackerButton.windowID) {
            MacPackerCompanionView()
                .preferredColorScheme(.dark)
        }
        #endif
    }
}

#if os(macOS)
/// Menu entry that opens the Mac packer window (disc folder or .iso -> .m360 -> iPhone over Wi-Fi).
private struct OpenPackerButton: View {
    static let title = "Pack & Send (.m360)"
    static let windowID = "mac-packer"
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("\(Self.title)…") { openWindow(id: Self.windowID) }
            .keyboardShortcut("p", modifiers: [.command, .shift])
    }
}
#endif
