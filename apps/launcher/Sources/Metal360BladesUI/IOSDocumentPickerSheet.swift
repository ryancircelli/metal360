// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI
import UniformTypeIdentifiers

/// Mode for the native iOS `UIDocumentPickerViewController` presentation (`.m360`-only for games, `.rexsp` for saves).
public enum IOSDocumentPickerMode: String, Identifiable, Equatable, Sendable {
    /// Feather-safe `.m360` copy import (`asCopy: true`), routed automatically by `title_id` / `game_id`.
    case m360Copy
    /// In-place `.m360` Security-Scoped Bookmark link (`asCopy: false`), routed automatically by `title_id` / `game_id`.
    case m360Link
    /// Tail-append add-on `.m360` merge (DLC / Title Update).
    case mergeM360
    /// `.rexsp` save state import.
    case saveFiles

    public var id: String { rawValue }
}

#if os(iOS)
import UIKit

/// Direct UIKit presenter for `UIDocumentPickerViewController`.
///
/// Presenting `UIDocumentPickerViewController` inside a SwiftUI `.sheet { UIViewControllerRepresentable }`
/// breaks the out-of-process `_UIDocumentPickerRemoteViewController` "Open" callback on iOS 17–27.
/// Presenting it directly on the topmost UIKit view controller keeps the XPC delegate chain intact.
@MainActor
public final class IOSDocumentPickerPresenter: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    /// Strongly retains the active presenter while a picker is on screen.
    public static var shared: IOSDocumentPickerPresenter?

    private let mode: IOSDocumentPickerMode
    private weak var picker: UIDocumentPickerViewController?
    private let diagnostics: DiagnosticLogStore?
    private let onPick: ([URL]) -> Void
    private let onCancel: () -> Void
    private var didComplete = false

    private init(
        mode: IOSDocumentPickerMode,
        diagnostics: DiagnosticLogStore?,
        onPick: @escaping ([URL]) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.mode = mode
        self.diagnostics = diagnostics
        self.onPick = onPick
        self.onCancel = onCancel
        super.init()
    }

    /// Presents a native `UIDocumentPickerViewController` directly on the topmost presented `UIViewController`.
    ///
    /// `onError` gets a user-facing message when the picker could not be shown at all.
    public static func present(
        mode: IOSDocumentPickerMode,
        diagnostics: DiagnosticLogStore? = nil,
        onPick: @escaping ([URL]) -> Void,
        onCancel: @escaping () -> Void = {},
        onError: @escaping (String) -> Void = { _ in }
    ) {
        // A second trigger while a picker is up would replace `shared` and orphan the first picker's delegate.
        if let active = shared, let activePicker = active.picker,
           activePicker.presentingViewController != nil || activePicker.isBeingPresented {
            diagnostics?.log(
                "ignored trigger mode=\(mode.rawValue): picker already on screen (mode=\(active.mode.rawValue))",
                category: "picker"
            )
            return
        }

        let contentTypes: [UTType]
        let allowsMultipleSelection: Bool
        let asCopy: Bool
        switch mode {
        case .m360Copy:
            contentTypes = Metal360ImportTypes.m360Archive
            allowsMultipleSelection = false
            asCopy = true
        case .m360Link:
            contentTypes = Metal360ImportTypes.m360Archive
            allowsMultipleSelection = false
            asCopy = false
        case .mergeM360:
            contentTypes = Metal360ImportTypes.m360Archive
            allowsMultipleSelection = false
            asCopy = false
        case .saveFiles:
            contentTypes = Metal360ImportTypes.saveFiles
            allowsMultipleSelection = true
            asCopy = false
        }

        let presenter = IOSDocumentPickerPresenter(
            mode: mode,
            diagnostics: diagnostics,
            onPick: onPick,
            onCancel: onCancel
        )
        Self.shared = presenter

        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: asCopy)
        picker.allowsMultipleSelection = allowsMultipleSelection
        picker.shouldShowFileExtensions = true
        // Intentionally leave picker.directoryURL = nil so iOS opens the user's last browsed
        // location (e.g. iCloud Drive -> Metal360 -> Assets) without confusing the XPC picker.
        picker.delegate = presenter
        picker.presentationController?.delegate = presenter
        presenter.picker = picker

        let m360Registered = UTType("io.metal360.archive") != nil
        diagnostics?.log(
            "configure mode=\(mode.rawValue) asCopy=\(asCopy) multi=\(allowsMultipleSelection) types=[\(contentTypes.map(\.identifier).joined(separator: ", "))] io.metal360.archive-registered=\(m360Registered)",
            category: "picker"
        )
        presentWhenSettled(picker, label: "picker mode=\(mode.rawValue)", diagnostics: diagnostics) { reason in
            if Self.shared === presenter { Self.shared = nil }
            onError("Couldn't open the Files picker (\(reason)). Close any open menu and try again, or use Download from URL.")
            onCancel()
        }
    }

    /// Presents `viewController` on the topmost view controller once no transition is running.
    ///
    /// UIKit refuses `present` while a sheet, menu, or `confirmationDialog` is still animating and only logs a
    /// console warning, so this retries every 150 ms (up to ~4.5 s) and checks the presentation actually started.
    public static func presentWhenSettled(
        _ viewController: UIViewController,
        label: String,
        diagnostics: DiagnosticLogStore?,
        attempt: Int = 0,
        onFailure: @escaping (String) -> Void
    ) {
        let maxAttempts = 30
        func retry(_ reason: String) {
            guard attempt < maxAttempts else {
                diagnostics?.log("present FAILED \(label) after \(attempt + 1) attempts: \(reason)", category: "picker")
                onFailure(reason)
                return
            }
            if attempt == 0 {
                diagnostics?.log("present deferred \(label): \(reason)", category: "picker")
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 150_000_000)
                presentWhenSettled(viewController, label: label, diagnostics: diagnostics, attempt: attempt + 1, onFailure: onFailure)
            }
        }

        // Guard against re-presenting a view controller that already started presenting
        // asynchronously between retries (UIKit throws NSInvalidArgumentException if we
        // present a controller that is already presented or present it on itself).
        if viewController.presentingViewController != nil
            || viewController.isBeingPresented
            || viewController.parent != nil
            || viewController.viewIfLoaded?.window != nil
        {
            diagnostics?.log("present already active \(label) (attempt=\(attempt))", category: "picker")
            return
        }

        guard let top = topmostViewController() else {
            retry("no key window")
            return
        }
        if top === viewController {
            diagnostics?.log("present skipped \(label): target is already topmost", category: "picker")
            return
        }
        let topName = shortTypeName(top)
        if top.viewIfLoaded?.window == nil {
            retry("\(topName) not in window hierarchy")
            return
        }
        if top.isBeingPresented || top.isBeingDismissed || top.transitionCoordinator != nil {
            retry("\(topName) is mid-transition")
            return
        }
        if let busy = top.presentedViewController {
            retry("\(topName) still presenting \(shortTypeName(busy))")
            return
        }
        // On iPad, modal popovers (such as UIActivityViewController or popover-style sheets)
        // throw NSInvalidArgumentException unless sourceView/sourceRect is configured.
        if let popover = viewController.popoverPresentationController,
           popover.sourceView == nil && popover.barButtonItem == nil {
            popover.sourceView = top.view
            popover.sourceRect = CGRect(
                x: top.view.bounds.midX,
                y: top.view.bounds.midY,
                width: 1,
                height: 1
            )
            popover.permittedArrowDirections = []
        }
        let presentingName = top.presentingViewController.map(shortTypeName) ?? "nil"
        diagnostics?.log(
            "present \(label) on topVC=\(topName) presentingVC=\(presentingName) attempt=\(attempt)",
            category: "picker"
        )
        top.present(viewController, animated: true) {
            diagnostics?.log("present completed \(label)", category: "picker")
        }
        if viewController.presentingViewController == nil && !viewController.isBeingPresented {
            retry("UIKit refused presentation on \(topName)")
        }
    }

    private static func shortTypeName(_ object: AnyObject) -> String {
        let full = String(describing: type(of: object))
        return full.split(separator: "<", maxSplits: 1).first.map(String.init) ?? full
    }

    private static func topmostViewController() -> UIViewController? {
        let windowScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = windowScenes.first { $0.activationState == .foregroundActive }
            ?? windowScenes.first { $0.activationState == .foregroundInactive }
            ?? windowScenes.first
        let keyWindow = activeScene?.windows.first(where: \.isKeyWindow)
            ?? activeScene?.windows.first(where: { !$0.isHidden && $0.windowLevel == .normal })
            ?? activeScene?.windows.first
        var top = keyWindow?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed {
            top = next
        }
        return top
    }

    public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let paths = urls.map(\.path).joined(separator: ", ")
        diagnostics?.log("didPickDocumentsAt count=\(urls.count) urls=[\(paths)]", category: "picker")
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .fileSizeKey])
            let isUbiquitous = values?.isUbiquitousItem ?? false
            let status = values?.ubiquitousItemDownloadingStatus
            let statusName = status?.rawValue ?? "local"
            let readable = FileManager.default.isReadableFile(atPath: url.path)
            let size = values?.fileSize.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? "?"
            diagnostics?.log(
                "picked item=\(url.lastPathComponent) m360=\(Metal360ImportTypes.isM360Pick(url)) securityScoped=\(scoped) readable=\(readable) size=\(size) ubiquitous=\(isUbiquitous) downloadingStatus=\(statusName)",
                category: "picker"
            )
            if !readable && !(isUbiquitous && status == .notDownloaded) {
                diagnostics?.log("ACCESS DENIED for \(url.path) (securityScoped=\(scoped))", category: "picker")
            }
            if isUbiquitous && status == .notDownloaded {
                do {
                    try FileManager.default.startDownloadingUbiquitousItem(at: url)
                    diagnostics?.log("startDownloadingUbiquitousItem triggered for \(url.path)", category: "picker")
                } catch {
                    diagnostics?.log("startDownloadingUbiquitousItem failed for \(url.path): \(error.localizedDescription)", category: "picker")
                }
            }
        }
        guard !didComplete else { return }
        didComplete = true
        let callback = onPick
        Self.shared = nil
        callback(urls)
    }

    public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        diagnostics?.log("cancelled mode=\(mode.rawValue)", category: "picker")
        guard !didComplete else { return }
        didComplete = true
        let callback = onCancel
        Self.shared = nil
        callback()
    }

    public func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        diagnostics?.log("presentationControllerDidDismiss mode=\(mode.rawValue)", category: "picker")
        guard !didComplete else { return }
        didComplete = true
        let callback = onCancel
        Self.shared = nil
        callback()
    }
}
#endif
