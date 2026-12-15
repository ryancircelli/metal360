// SPDX-License-Identifier: 0BSD

import CoreGraphics
import Foundation
#if os(iOS)
import QuartzCore
import UIKit
#endif

/// Pure TV-mode state: what is plugged in and where gameplay should go.
public struct ExternalDisplayState: Equatable, Sendable {
    public private(set) var isConnected = false
    public private(set) var displayName: String?
    /// Native pixel size of the external display.
    public private(set) var pixelSize: CGSize = .zero
    public private(set) var preferredScale: CGFloat = 1
    /// User setting; survives plug/unplug so reconnecting the TV goes straight back to TV mode.
    public var tvModeEnabled: Bool

    public init(tvModeEnabled: Bool = true) {
        self.tvModeEnabled = tvModeEnabled
    }

    /// Gameplay renders on the TV only when one is attached and the user wants it there.
    public var isPresentingOnExternal: Bool { isConnected && tvModeEnabled }

    /// The phone becomes a status/controller screen, so the touch gamepad hides.
    public var shouldSuppressTouchOverlay: Bool { isPresentingOnExternal }

    /// Largest 16:9 render size that fits the TV (letterboxed/pillarboxed), even pixel counts.
    public var gameplayPixelSize: CGSize {
        guard pixelSize.width > 0, pixelSize.height > 0 else { return .zero }
        let width = min(pixelSize.width, pixelSize.height * 16 / 9)
        let height = width * 9 / 16
        return CGSize(width: (width / 2).rounded(.down) * 2, height: (height / 2).rounded(.down) * 2)
    }

    public mutating func connect(name: String?, pixelSize: CGSize, scale: CGFloat) {
        isConnected = true
        displayName = name
        self.pixelSize = pixelSize
        preferredScale = scale > 0 ? scale : 1
    }

    public mutating func disconnect() {
        isConnected = false
        displayName = nil
        pixelSize = .zero
        preferredScale = 1
    }
}

/// Owns the external-display window and moves the engine's `CAMetalLayer` between phone and TV.
///
/// Mount: keep one instance alongside the game host; set `bridge` and `reattachDeviceLayer` (the phone
/// host view's forced re-register) and read `state.shouldSuppressTouchOverlay` to hide the touch pad.
/// The app must offer a scene configuration for `.windowExternalDisplayNonInteractive`; without one
/// iOS mirrors the phone and no external scene connects.
@MainActor
public final class ExternalDisplayManager: ObservableObject {
    @Published public private(set) var state: ExternalDisplayState

    /// Runtime to bind the TV layer into. Leave `nil` outside a game session.
    public var bridge: Metal360RuntimeBridge? {
        didSet { applyRouting() }
    }

    /// Re-registers the phone's own host layer after gameplay leaves the TV. If unset, the bridge's
    /// layer is cleared instead so the engine never draws into a freed TV layer.
    public var reattachDeviceLayer: (() -> Void)?

    #if os(iOS)
    private weak var externalScene: UIWindowScene?
    private var externalWindow: UIWindow?
    private var tvHost: TVMetalHostViewController?
    private var observers: [NSObjectProtocol] = []
    private var boundToTV = false
    #endif

    public init(tvModeEnabled: Bool = true, observe: Bool = true) {
        state = ExternalDisplayState(tvModeEnabled: tvModeEnabled)
        #if os(iOS)
        guard observe else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIScene.willConnectNotification, object: nil, queue: .main) { [weak self] note in
                guard let scene = note.object as? UIWindowScene else { return }
                MainActor.assumeIsolated { self?.sceneConnected(scene) }
            },
            center.addObserver(forName: UIScene.didDisconnectNotification, object: nil, queue: .main) { [weak self] note in
                guard let scene = note.object as? UIWindowScene else { return }
                MainActor.assumeIsolated { self?.sceneDisconnected(scene) }
            },
        ]
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.forEach(sceneConnected)
        #endif
    }

    deinit {
        #if os(iOS)
        observers.forEach(NotificationCenter.default.removeObserver)
        #endif
    }

    public func setTVModeEnabled(_ enabled: Bool) {
        guard state.tvModeEnabled != enabled else { return }
        state.tvModeEnabled = enabled
        applyRouting()
    }

    /// Replaces the displayed external-display state directly (used by SwiftUI previews and snapshot tests).
    public func setPreviewState(_ newState: ExternalDisplayState) {
        state = newState
    }

    #if os(iOS)
    private func sceneConnected(_ scene: UIWindowScene) {
        guard scene.session.role == .windowExternalDisplayNonInteractive, externalScene == nil else { return }
        externalScene = scene
        let screen = scene.screen
        let scale = screen.nativeScale
        state.connect(
            name: screen.currentMode.map { "External display \(Int($0.size.width))×\(Int($0.size.height))" }
                ?? "External display",
            pixelSize: CGSize(width: screen.bounds.width * scale, height: screen.bounds.height * scale),
            scale: scale
        )
        applyRouting()
    }

    private func sceneDisconnected(_ scene: UIWindowScene) {
        guard scene === externalScene else { return }
        state.disconnect()
        applyRouting()
        externalScene = nil
    }

    private func applyRouting() {
        if state.isPresentingOnExternal, let scene = externalScene {
            if externalWindow == nil {
                let host = TVMetalHostViewController()
                let window = UIWindow(windowScene: scene)
                window.backgroundColor = .black
                window.rootViewController = host
                window.isHidden = false
                externalWindow = window
                tvHost = host
            }
            bindTVLayer()
        } else {
            leaveTV()
        }
    }

    private func bindTVLayer() {
        guard let bridge, let tvHost else { return }
        let size = state.gameplayPixelSize
        let scale = state.preferredScale
        tvHost.loadViewIfNeeded()
        tvHost.configure(pixelSize: size, scale: scale)
        let layerPtr = Unmanaged.passUnretained(tvHost.metalLayer).toOpaque()
        _ = bridge.setHostMetalLayer(
            layerPtr,
            pixelWidth: Int32(size.width),
            pixelHeight: Int32(size.height),
            backingScale: Float(scale)
        )
        boundToTV = true
    }

    /// Hands the engine back to the phone before the TV layer is released.
    private func leaveTV() {
        if boundToTV {
            if let reattachDeviceLayer {
                reattachDeviceLayer()
            } else {
                _ = bridge?.clearHostMetalLayer()
            }
            boundToTV = false
        }
        externalWindow?.isHidden = true
        externalWindow = nil
        tvHost = nil
    }
    #else
    private func applyRouting() {}
    #endif
}

#if os(iOS)
/// Black full-screen view holding a 16:9 `CAMetalLayer`, centered with letter/pillar boxing.
final class TVMetalHostViewController: UIViewController {
    let metalLayer = CAMetalLayer()
    private var pointSize: CGSize = .zero

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.layer.addSublayer(metalLayer)
    }

    func configure(pixelSize: CGSize, scale: CGFloat) {
        pointSize = CGSize(width: pixelSize.width / scale, height: pixelSize.height / scale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = pixelSize
        CATransaction.commit()
        view.setNeedsLayout()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.frame = CGRect(
            x: (view.bounds.width - pointSize.width) / 2,
            y: (view.bounds.height - pointSize.height) / 2,
            width: pointSize.width,
            height: pointSize.height
        )
        CATransaction.commit()
    }
}
#endif
