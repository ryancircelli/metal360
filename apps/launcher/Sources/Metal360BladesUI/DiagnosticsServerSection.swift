// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Main-actor controller owning the opt-in `LocalDiagnosticsServer` lifecycle for the UI.
/// Always starts OFF and automatically stops when toggled OFF or when the app leaves active state.
@MainActor
public final class DiagnosticsServerController: ObservableObject {
    public static let shared = DiagnosticsServerController()

    @Published public private(set) var isRunning = false
    @Published public private(set) var status = LocalDiagnosticsServerStatus.stopped
    @Published public var errorMessage: String?

    private var server: LocalDiagnosticsServer?
    private var backgroundObserver: NSObjectProtocol?

    public init() {
        #if canImport(UIKit)
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.stop()
            }
        }
        #endif
    }

    deinit {
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
        }
    }

    public func setEnabled(_ enabled: Bool, diagnostics: DiagnosticLogStore?) {
        if enabled {
            start(diagnostics: diagnostics)
        } else {
            stop()
        }
    }

    public func start(diagnostics: DiagnosticLogStore?) {
        errorMessage = nil
        let instance = LocalDiagnosticsServer(
            diagnosticsProvider: { diagnostics ?? DiagnosticLogStore.shared }
        )
        do {
            let activeStatus = try instance.start()
            server?.stop()
            server = instance
            status = activeStatus
            isRunning = activeStatus.isRunning
        } catch {
            instance.stop()
            server = nil
            status = .stopped
            isRunning = false
            errorMessage = error.localizedDescription
        }
    }

    public func stop() {
        server?.stop()
        server = nil
        status = LocalDiagnosticsServerStatus(isRunning: false, port: 0, token: "", host: "127.0.0.1")
        isRunning = false
    }
}

/// Opt-in Wi-Fi Local Diagnostics Server toggle card mounted inside `DiagnosticsViews`.
public struct DiagnosticsServerSection: View {
    public let diagnostics: DiagnosticLogStore?
    @ObservedObject private var controller: DiagnosticsServerController
    @Environment(\.scenePhase) private var scenePhase
    @State private var copiedFeedback = false

    @MainActor
    public init(
        diagnostics: DiagnosticLogStore?,
        controller: DiagnosticsServerController? = nil
    ) {
        self.diagnostics = diagnostics
        self._controller = ObservedObject(wrappedValue: controller ?? .shared)
    }

    public var body: some View {
        BladeCard(accent: BladesTheme.accent(for: .games), isHighlighted: controller.isRunning) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Circle()
                        .fill(controller.isRunning ? Color.green : Color.gray.opacity(0.45))
                        .frame(width: 10, height: 10)
                        .shadow(color: controller.isRunning ? Color.green.opacity(0.75) : .clear, radius: 4)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Wi-Fi Local Diagnostics")
                            .font(.system(size: 14, weight: .bold, design: .rounded))
                            .foregroundStyle(BladesTheme.textPrimary)
                        Text(controller.isRunning
                             ? "Read-only dashboard active on local Wi-Fi"
                             : "Off by default • Open live headroom & logs from a Mac browser")
                            .font(.system(size: 11))
                            .foregroundStyle(BladesTheme.textSecondary)
                    }
                    Spacer()
                    Toggle(
                        "Wi-Fi Local Diagnostics",
                        isOn: Binding(
                            get: { controller.isRunning },
                            set: { controller.setEnabled($0, diagnostics: diagnostics) }
                        )
                    )
                    .labelsHidden()
                    .tint(BladesTheme.accent(for: .games))
                }

                if controller.isRunning, let urlString = controller.status.urlString {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Text(urlString)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(BladesTheme.textPrimary)
                                .textSelection(.enabled)
                                .lineLimit(2)
                            Spacer(minLength: 4)
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.4)))

                        HStack(spacing: 10) {
                            Label("PIN: \(controller.status.token)", systemImage: "lock.fill")
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(BladesTheme.accent(for: .games))
                            Spacer()
                            BladeActionButton(
                                copiedFeedback ? "Copied" : "Copy URL",
                                systemImage: copiedFeedback ? "checkmark" : "doc.on.doc",
                                accent: BladesTheme.accent(for: .games),
                                isPrimary: true
                            ) {
                                copyToPasteboard(urlString)
                                copiedFeedback = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                    copiedFeedback = false
                                }
                            }
                        }
                    }
                }

                if let error = controller.errorMessage {
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase != .active, controller.isRunning {
                controller.stop()
            }
        }
    }

    private func copyToPasteboard(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #elseif canImport(AppKit)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        #endif
    }
}
