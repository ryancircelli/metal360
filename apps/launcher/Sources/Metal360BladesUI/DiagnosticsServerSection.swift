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
    /// Latest `.m360` wireless push (nil until one starts). Cleared when the server stops.
    @Published public private(set) var transfer: AssetTransferStatus?
    public var isReceiving: Bool { transfer?.phase == .receiving }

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
                if self?.isReceiving != true { self?.stop() }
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
        instance.onTransferUpdate = { [weak self] status in
            Task { @MainActor in self?.applyTransfer(status) }
        }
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

    private func applyTransfer(_ status: AssetTransferStatus) {
        guard server != nil else { return }
        transfer = status
        #if os(iOS)
        // A multi-GiB push must not be cut off by auto-lock.
        UIApplication.shared.isIdleTimerDisabled = status.phase == .receiving
        #endif
    }

    public func stop() {
        server?.stop()
        server = nil
        transfer = nil
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = false
        #endif
        status = LocalDiagnosticsServerStatus(isRunning: false, port: 0, token: "", host: "127.0.0.1")
        isRunning = false
    }
}

/// Opt-in Wi-Fi Local Diagnostics Server toggle card mounted inside `DiagnosticsViews`.
public struct DiagnosticsServerSection: View {
    public let diagnostics: DiagnosticLogStore?
    /// Called on the main queue after a pushed `.m360` is fully written (refresh the library here).
    private let onAssetReceived: (() -> Void)?
    @ObservedObject private var controller: DiagnosticsServerController
    @Environment(\.scenePhase) private var scenePhase
    @State private var copiedFeedback = false

    @MainActor
    public init(
        diagnostics: DiagnosticLogStore?,
        controller: DiagnosticsServerController? = nil,
        onAssetReceived: (() -> Void)? = nil
    ) {
        self.diagnostics = diagnostics
        self.onAssetReceived = onAssetReceived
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
                            .font(BladesTheme.font(14, .bold))
                            .foregroundStyle(BladesTheme.textPrimary)
                        Text(controller.isRunning
                             ? "Dashboard and wireless game transfer active on local Wi-Fi"
                             : "Off by default • Live headroom & logs, and `metal360 push` game transfer from a Mac")
                            .font(BladesTheme.font(11))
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
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(BladesTheme.well))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(BladesTheme.cardBorder, lineWidth: 1))

                        HStack(spacing: 10) {
                            Label("PIN: \(controller.status.token)", systemImage: "lock.fill")
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(BladesTheme.accentInk(BladesTheme.accent(for: .games)))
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

                        Text("On your Mac: metal360 push <game.m360> --host \(controller.status.host):\(controller.status.port) --pin \(controller.status.token)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(BladesTheme.textSecondary)
                            .textSelection(.enabled)

                        if let transfer = controller.transfer {
                            transferRow(transfer)
                        }
                    }
                }

                if let error = controller.errorMessage {
                    Text(error)
                        .font(BladesTheme.font(11))
                        .foregroundStyle(Color.orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onReceive(NotificationCenter.default.publisher(for: AssetUploadWriter.notificationName).receive(on: DispatchQueue.main)) { _ in
            onAssetReceived?()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase != .active, controller.isRunning, !controller.isReceiving {
                controller.stop()
            }
        }
    }

    @ViewBuilder
    private func transferRow(_ t: AssetTransferStatus) -> some View {
        let mb = { (b: UInt64) in String(format: "%.0f", Double(b) / 1_048_576) }
        VStack(alignment: .leading, spacing: 4) {
            switch t.phase {
            case .receiving:
                Text("Receiving \(t.filename): \(mb(t.bytesReceived)) / \(mb(t.totalBytes)) MB")
                AeroProgressBar(value: Double(t.bytesReceived) / Double(max(t.totalBytes, 1)))
            case .completed:
                Text("Received \(t.filename) (\(mb(t.totalBytes)) MB)")
            case .failed(let reason):
                Text("Transfer of \(t.filename) failed: \(reason)").foregroundStyle(Color.orange)
            }
        }
        .font(BladesTheme.font(11))
        .foregroundStyle(BladesTheme.textSecondary)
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
