// SPDX-License-Identifier: 0BSD

import Metal360BladesUI
import Metal360LauncherCore
import SwiftUI
import UIKit

/// Allows both portrait and landscape in the Metal360 launcher, while `GameHostView` locks to landscape during gameplay.
final class OrientationAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        Metal360OrientationLock.mask
    }
}

@main
struct Metal360LauncherApp: App {
    @UIApplicationDelegateAdaptor(OrientationAppDelegate.self) private var appDelegate
    @StateObject private var viewModel: BladesLauncherViewModel
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Per-launch log + crash breadcrumbs first, before any engine code can install handlers.
        let diagnostics = Metal360IOSLayout.current().flatMap { Metal360IOSBootstrap.startDiagnostics(layout: $0) }
        // Seed Documents/Metal360 (incl. first-launch SeedSupport saves) before the first scan.
        Self.prepareDocuments()
        // Binds rex_touch_input_* when Frameworks/librexbase.dylib is embedded; no-op otherwise.
        let engineBound = Metal360RuntimeBridge.shared.bind()
        diagnostics?.log("librexbase touch ABI: \(engineBound ? "bound" : "not bundled (UI-only build)")", category: "dyld")
        _viewModel = StateObject(wrappedValue: BladesLauncherViewModel(diagnostics: diagnostics))
    }

    var body: some Scene {
        WindowGroup("Metal360") {
            BladesRootView(viewModel: viewModel)
                .preferredColorScheme(.dark)
                .statusBarHidden(true)
                .persistentSystemOverlays(.hidden)
                .onOpenURL { url in
                    viewModel.handleIncomingOpenURL(url)
                }
                .task {
                    guard let autoID = ProcessInfo.processInfo.environment["METAL360_AUTOLAUNCH_GAME"],
                          !autoID.isEmpty,
                          !viewModel.isGameHostPresented
                    else { return }
                    viewModel.refreshLibrary()
                    let target = autoID.lowercased()
                    if let game = viewModel.games.first(where: { $0.gameID.lowercased() == target }) {
                        DiagnosticLogStore.shared?.log("auto-launching \(game.gameID) via METAL360_AUTOLAUNCH_GAME", category: "session")
                        viewModel.launchEmbeddedGame(game, saveState: nil)
                    } else {
                        DiagnosticLogStore.shared?.log(
                            "METAL360_AUTOLAUNCH_GAME=\(autoID) not found in library: \(viewModel.games.map(\.gameID))",
                            category: "session"
                        )
                    }
                }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active, !viewModel.isGameHostPresented {
                Self.prepareDocuments()
                viewModel.refreshLibrary()
            }
        }
    }

    /// Creates `Metal360/{Assets,Support,Savepoints}` in Documents (visible in Files), copies
    /// bundled `SeedSupport/<support_name>/` and shader caches only where nothing exists yet.
    private static func prepareDocuments() {
        guard let layout = Metal360IOSLayout.current() else { return }
        let result = Metal360IOSBootstrap.prepare(layout: layout)
        if !result.seededSupport.isEmpty || !result.seededShaderCaches.isEmpty {
            DiagnosticLogStore.shared?.log(
                "seeded support: \(result.seededSupport) shader caches: \(result.seededShaderCaches)",
                category: "seed"
            )
        }
    }
}
