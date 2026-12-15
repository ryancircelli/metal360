// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import QuartzCore
import UIKit
#endif

/// Full-screen landscape host for an embedded `libgame_<id>.dylib` title.
///
/// The engine presents its own Metal surface; this view supplies the black canvas, a compact
/// top pill (touch toggle, Guide, Exit), the live auto-hiding touch gamepad wired to
/// `Metal360RuntimeBridge`, and a status banner when assets still need to be imported.
public struct GameHostView: View {
    @ObservedObject public var viewModel: BladesLauncherViewModel
    @ObservedObject private var session: IOSGameSessionController
    @ObservedObject private var display: ExternalDisplayManager
    @State private var showQuitConfirmation = false
    @State private var isTopBarCollapsed = false
    @State private var autoCollapseTask: Task<Void, Never>?

    private static let initialAutoCollapseDelay: TimeInterval = 3.0
    private static let expandedAutoCollapseDelay: TimeInterval = 4.0

    public init(viewModel: BladesLauncherViewModel) {
        self.viewModel = viewModel
        self.session = viewModel.gameSession
        self.display = viewModel.externalDisplay
    }

    /// Touch pad is hidden while gameplay is on the TV (the phone is not the screen then).
    private var showsTouchOverlay: Bool {
        viewModel.shouldShowInGameTouchOverlay && !display.state.shouldSuppressTouchOverlay
    }

    /// Hands the running title to the TV when TV Mode presents on an external display.
    private func syncExternalDisplay(running: Bool) {
        display.bridge = running ? viewModel.runtimeBridge : nil
    }

    private var plan: IOSGameLaunchPlan? { session.activePlan }

    private var isRunning: Bool { session.isRunning }

    /// Routes engine unlocks to the HUD toast; no-op when the engine predates `rex_set_achievement_callback`.
    private func installAchievementHandler() {
        guard let titleKey = plan?.titleKey else { return }
        viewModel.runtimeBridge.setAchievementHandler { _, id, score, name, detail in
            DispatchQueue.main.async {
                AchievementStore.shared.recordUnlock(
                    titleKey: titleKey,
                    UnlockedAchievement(id: id, name: name, detail: detail, gamerscore: score))
            }
        }
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            #if os(iOS)
            if isRunning {
                MetalHostLayerView(bridge: viewModel.runtimeBridge, diagnostics: viewModel.diagnostics, display: display)
                    .ignoresSafeArea()
            }
            #endif

            stateCanvas

            if isRunning && showsTouchOverlay {
                TouchGamepadOverlayView(
                    layout: $viewModel.settings.touchPad,
                    hardwareControllerConnected: viewModel.isControllerConnected,
                    presentation: .inGame,
                    onSnapshotChange: { snapshot in
                        viewModel.forwardTouchSnapshot(snapshot)
                    },
                    titleKey: TouchLayoutStore.canonicalTitleKey(plan?.titleKey)
                        ?? TouchLayoutStore.canonicalTitleKey(plan?.gameID),
                    gameDisplayName: plan?.displayName
                )
                .ignoresSafeArea()
                .transition(.opacity)
            }

            AchievementToastView(store: .shared)

            // Row 1 (FPS + VM badge, top-bar handle) stays clear of the top-center touch-layout button;
            // row 2 (shader progress, toasts) sits below it so a wide pill can never run under that button.
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top) {
                    GameHUDPills(
                        hud: session.hud, row: .status, isRunning: isRunning,
                        showHeadroom: viewModel.settings.video.showFPS,
                        isUniversalVM: plan?.executionKind == .universalVM)
                    Spacer(minLength: 0)
                    topBarOverlay
                }
                GameHUDPills(
                    hud: session.hud, row: .notices, isRunning: isRunning,
                    showHeadroom: false, isUniversalVM: false)
                    .padding(.top, 4)
                Spacer()
            }
            .padding(.top, 6)
            .padding(.horizontal, 10)
        }
        .animation(.easeInOut(duration: 0.2), value: showsTouchOverlay)
        .animation(.easeInOut(duration: 0.22), value: isTopBarCollapsed)
        .confirmationDialog("Quit \(plan?.displayName ?? "game")?", isPresented: $showQuitConfirmation, titleVisibility: .visible) {
            Button("Quit to Launcher", role: .destructive) {
                viewModel.quitRunningTitle()
            }
            Button("Keep Playing", role: .cancel) {}
        } message: {
            if session.supportsInAppShutdown {
                Text("Unsaved progress will be lost. You will return to the Metal360 Launcher.")
            } else {
                Text("Unsaved progress will be lost. Metal360 closes and returns to the Blades on next launch.")
            }
        }
        .onAppear {
            Self.lockLandscape(true)
            viewModel.syncVirtualTouchConnection(reason: "host-appear")
            installAchievementHandler()
            syncExternalDisplay(running: isRunning)
            if isRunning {
                isTopBarCollapsed = false
                scheduleAutoCollapse(after: Self.initialAutoCollapseDelay)
            }
        }
        .onDisappear {
            cancelAutoCollapse()
            viewModel.runtimeBridge.setAchievementHandler(nil)
            display.reattachDeviceLayer = nil
            syncExternalDisplay(running: false)
            viewModel.runtimeBridge.clearTouchState()
            viewModel.runtimeBridge.clearHostMetalLayer()
            Self.lockLandscape(false)
        }
        .onChange(of: isRunning) { _, running in
            syncExternalDisplay(running: running)
            if running {
                installAchievementHandler()
                viewModel.syncVirtualTouchConnection(reason: "session-running")
                isTopBarCollapsed = false
                scheduleAutoCollapse(after: Self.initialAutoCollapseDelay)
            } else {
                cancelAutoCollapse()
                isTopBarCollapsed = false
            }
        }
        .onChange(of: showQuitConfirmation) { _, showing in
            if showing {
                cancelAutoCollapse()
            } else if isRunning && !isTopBarCollapsed {
                scheduleAutoCollapse(after: Self.expandedAutoCollapseDelay)
            }
        }
        .onChange(of: viewModel.isControllerConnected) { _, _ in
            if viewModel.touchOverlayOverride == nil {
                viewModel.syncVirtualTouchConnection(reason: "controller-change")
            }
        }
        #if os(iOS)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        #endif
    }

    // MARK: - Canvas

    @ViewBuilder
    private var stateCanvas: some View {
        switch session.state {
        case .running:
            EmptyView()

        case .needsAssets(let message):
            banner(
                icon: "opticaldisc.fill",
                tint: .orange,
                title: "Retail .m360 archive needed",
                message: message
            ) {
                HStack(spacing: 10) {
                    BladeActionButton("Import Game (.m360)", systemImage: "opticaldisc.fill", accent: .orange) {
                        viewModel.triggerM360Import(context: .games(gameID: nil))
                    }
                    BladeActionButton("Link In-Place", systemImage: "link", accent: .orange, isPrimary: false) {
                        viewModel.triggerM360LinkImport(context: .games(gameID: nil))
                    }
                    #if os(iOS)
                    BladeActionButton("From URL…", systemImage: "network", accent: .orange, isPrimary: false) {
                        viewModel.triggerURLDownload()
                    }
                    #endif
                    BladeActionButton("Retry", systemImage: "arrow.clockwise", accent: BladesTheme.accent(for: .games), isPrimary: false) {
                        retry()
                    }
                }
            }

        case .finished(_, let code):
            let canSwitchGames = !session.isSessionLocked
            let finishMessage: String = {
                if canSwitchGames && code == 0 {
                    return "Returned cleanly. You can play again or switch to another title in the Launcher."
                } else if canSwitchGames {
                    return "Exit code \(code). Startup failed before gameplay — you can retry immediately or return to the Blades."
                } else {
                    return "Exit code \(code). Relaunch Metal360 to start another session."
                }
            }()
            banner(
                icon: code == 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                tint: code == 0 ? BladesTheme.accent(for: .games) : .orange,
                title: "\(plan?.displayName ?? "Title") exited",
                message: finishMessage
            ) {
                if canSwitchGames {
                    BladeActionButton(code == 0 ? "Play Again" : "Retry", systemImage: "arrow.clockwise", accent: BladesTheme.accent(for: .games)) {
                        retry()
                    }
                }
                BladeActionButton("Back to Launcher", systemImage: "chevron.left", accent: BladesTheme.accent(for: .games), isPrimary: !canSwitchGames) {
                    viewModel.closeGameHost()
                }
                if code != 0 {
                    DiagnosticExportControls(viewModel: viewModel, title: "Save Log to iCloud")
                }
            }

        case .failed(let message):
            banner(icon: "xmark.octagon.fill", tint: .red, title: "Could not start title", message: message) {
                BladeActionButton("Back to Blades", systemImage: "chevron.left", accent: BladesTheme.accent(for: .games)) {
                    viewModel.closeGameHost()
                }
                DiagnosticExportControls(viewModel: viewModel, title: "Save Log to iCloud")
            }

        case .idle:
            EmptyView()
        }
    }

    private func banner<Actions: View>(
        icon: String,
        tint: Color,
        title: String,
        message: String,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon)
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .foregroundStyle(tint)
            Text(message)
                .font(.system(size: 13))
                .foregroundStyle(BladesTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let plan {
                Text("Support: Metal360/Support/\(plan.titleKey)/")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(BladesTheme.textSecondary.opacity(0.8))
            }
            HStack(spacing: 10) { actions() }
                .padding(.top, 4)
        }
        .padding(18)
        .frame(maxWidth: 520, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(tint.opacity(0.45), lineWidth: 1))
        .padding(24)
    }

    // MARK: - Top-right auto-collapsing HUD handle

    @ViewBuilder
    private var topBarOverlay: some View {
        if isRunning {
            if isTopBarCollapsed {
                collapsedCornerHandle
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
            } else {
                topPill
                    .transition(.scale(scale: 0.92, anchor: .topTrailing).combined(with: .opacity))
            }
        } else {
            topPill
        }
    }

    private var collapsedCornerHandle: some View {
        Button {
            expandTopBar()
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Color.white)
                .frame(width: 28, height: 28)
                .background(Circle().fill(Color.black.opacity(0.75)))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.35), lineWidth: 0.75))
                .opacity(0.28)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show game controls")
    }

    private var topPill: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(isRunning ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
            Text(plan?.displayName ?? "Metal360")
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(BladesTheme.textPrimary)
                .lineLimit(1)
            if plan?.assetSource == .bundled {
                Text("BUNDLED DATA")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.black)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.yellow.opacity(0.85)))
            }

            Divider().frame(height: 14).overlay(Color.white.opacity(0.25))

            pillButton(
                systemImage: viewModel.shouldShowInGameTouchOverlay ? "hand.tap.fill" : "hand.tap",
                label: viewModel.shouldShowInGameTouchOverlay ? "Hide touch controls" : "Show touch controls",
                highlighted: viewModel.shouldShowInGameTouchOverlay
            ) {
                viewModel.toggleInGameTouchOverlay()
                resetAutoCollapseIfExpanded()
            }
            .disabled(!isRunning)

            pillButton(
                systemImage: "speedometer",
                label: viewModel.settings.video.showFPS ? "Hide FPS & Headroom" : "Show FPS & Headroom",
                title: "FPS",
                highlighted: viewModel.settings.video.showFPS
            ) {
                viewModel.settings.video.showFPS.toggle()
                resetAutoCollapseIfExpanded()
            }

            if viewModel.isControllerConnected {
                Image(systemName: "gamecontroller.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(BladesTheme.accent(for: .games))
                    .accessibilityLabel("Controller connected")
            }

            if isRunning && viewModel.runtimeBridge.isSavepointCaptureAvailable {
                Button {
                    quickSave()
                    resetAutoCollapseIfExpanded()
                } label: {
                    Label("Quick Save", systemImage: "square.and.arrow.down")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background(Capsule().fill(Color.white.opacity(0.14)))
                }
                .buttonStyle(.plain)
            }

            pillButton(systemImage: "circle.grid.cross.fill", label: "Guide", highlighted: false) {
                viewModel.pulseGuideButton()
                resetAutoCollapseIfExpanded()
            }
            .disabled(!isRunning)

            pillButton(systemImage: "xmark", label: "Exit", highlighted: false) {
                if isRunning {
                    showQuitConfirmation = true
                } else {
                    viewModel.closeGameHost()
                }
            }

            if isRunning {
                pillButton(systemImage: "chevron.right", label: "Collapse controls", highlighted: false) {
                    collapseTopBarImmediately()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Capsule().fill(Color.black.opacity(0.55)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
    }

    private func scheduleAutoCollapse(after seconds: TimeInterval) {
        cancelAutoCollapse()
        guard isRunning else { return }
        autoCollapseTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, isRunning, !showQuitConfirmation else { return }
            withAnimation(.easeInOut(duration: 0.22)) {
                isTopBarCollapsed = true
            }
        }
    }

    private func cancelAutoCollapse() {
        autoCollapseTask?.cancel()
        autoCollapseTask = nil
    }

    private func expandTopBar() {
        withAnimation(.easeInOut(duration: 0.2)) {
            isTopBarCollapsed = false
        }
        scheduleAutoCollapse(after: Self.expandedAutoCollapseDelay)
    }

    private func collapseTopBarImmediately() {
        cancelAutoCollapse()
        withAnimation(.easeInOut(duration: 0.2)) {
            isTopBarCollapsed = true
        }
    }

    private func resetAutoCollapseIfExpanded() {
        if isRunning && !isTopBarCollapsed {
            scheduleAutoCollapse(after: Self.expandedAutoCollapseDelay)
        }
    }

    /// Snapshots to `quick.rexsp` on a background task: the engine blocks while it writes the file.
    private func quickSave() {
        guard let plan else { return }
        let bridge = viewModel.runtimeBridge
        let store = SavepointStore(supportRoot: plan.supportURL.deletingLastPathComponent())
        let titleKey = plan.titleKey
        let hud = session.hud
        Task.detached {
            let result = store.quickSave(titleKey: titleKey) { bridge.captureSavepoint(to: $0) }
            await MainActor.run {
                switch result {
                case .success:
                    hud.showToast("State Saved")
                    viewModel.refreshLibrary()
                case .failure(let error):
                    hud.showToast(error.localizedDescription)
                }
            }
        }
    }

    private func pillButton(systemImage: String, label: String, title: String? = nil, highlighted: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: systemImage)
                if let title {
                    Text(title).font(.system(size: 10, weight: .bold, design: .rounded))
                }
            }
            .font(.system(size: 12, weight: .bold))
            .foregroundStyle(highlighted ? Color.black : Color.white)
            .padding(.horizontal, title == nil ? 0 : 6)
            .frame(minWidth: 26, minHeight: 22)
            .background(Capsule().fill(highlighted ? BladesTheme.accent(for: .games) : Color.white.opacity(0.14)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func retry() {
        let saveState = plan?.saveState
        let gameID = plan?.gameID
        viewModel.closeGameHost()
        if let gameID, let index = viewModel.games.firstIndex(where: { $0.gameID == gameID }) {
            viewModel.selectedGameIndex = index
        }
        viewModel.launchSelectedSolo(saveState: saveState)
    }

    // MARK: - Orientation

    static func lockLandscape(_ landscape: Bool) {
        #if os(iOS)
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            return
        }
        // Force landscape while inside GameHostView, and restore portrait + landscape on dismiss.
        let targetMask: UIInterfaceOrientationMask = landscape ? .landscape : .allButUpsideDown
        Metal360OrientationLock.mask = targetMask
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: targetMask)) { _ in }
        #endif
    }
}

/// Top-left HUD pills, split in two rows (see `GameHostView`). Observes only `session.hud`, so shader polls and 1 Hz
/// headroom ticks redraw this view alone and never re-evaluate `GameHostView` or its touch overlay.
private struct GameHUDPills: View {
    enum Row { case status, notices }

    @ObservedObject var hud: IOSGameSessionController.HUDState
    let row: Row
    let isRunning: Bool
    let showHeadroom: Bool
    let isUniversalVM: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            switch row {
            case .status:
                if isRunning && isUniversalVM { vmBadge }
                if isRunning && showHeadroom,
                   let text = LiveFpsTelemetry.pillText(fps: hud.fpsTelemetry, headroom: hud.vmHeadroom) {
                    fpsPill(text, headroom: hud.vmHeadroom, upscale: hud.fpsTelemetry?.upscaleActive == true)
                }
            case .notices:
                if isRunning && hud.isCompilingShaders {
                    shaderCompilePill
                        .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .topLeading)))
                }
                if let toast = hud.toast {
                    Text(toast)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.black.opacity(0.6)))
                        .transition(.opacity)
                }
            }
        }
        .animation(.easeInOut(duration: 0.24), value: hud.isCompilingShaders)
        .animation(.easeInOut(duration: 0.24), value: hud.toast)
    }

    private var vmBadge: some View {
        Text("VM")
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundStyle(Color.black)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(BladesTheme.accent(for: .games)))
            .allowsHitTesting(false)
            .accessibilityLabel("Running on the Zero-JIT VM")
    }

    /// One pill: live FPS and VM headroom (`30→60 FPS · 4.6×`), tinted by headroom (green >=3.5x, yellow 2-3.5x, orange <2x).
    private func fpsPill(_ text: String, headroom x: Double?, upscale: Bool) -> some View {
        let color: Color = x.map { $0 >= 3.5 ? .green : ($0 >= 2.0 ? .yellow : .orange) } ?? .white
        return HStack(spacing: 5) {
            Text(text)
            if upscale { Text("MFX").opacity(0.6) }
        }
        .font(.system(size: 10, weight: .semibold, design: .monospaced))
        .foregroundStyle(color)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.black.opacity(0.55)))
        .allowsHitTesting(false)
        .accessibilityLabel(text.replacingOccurrences(of: "×", with: " times"))
    }

    private var shaderCompilePill: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                    .tint(BladesTheme.accent(for: .games))
                Text(hud.shaderStatusText)
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.white.opacity(0.88))
                    .lineLimit(1)
            }
            if let fraction = hud.shaderWarmingProgress {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(0.18))
                        Capsule()
                            .fill(BladesTheme.accent(for: .games))
                            .frame(width: max(2, geo.size.width * CGFloat(fraction)))
                    }
                }
                .frame(height: 3)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.black.opacity(0.55))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
        )
        .allowsHitTesting(false)
        .accessibilityLabel(hud.shaderStatusText)
    }
}

#if os(iOS)
/// UIView whose backing Core Animation layer is a `CAMetalLayer`, owned on the main thread by
/// SwiftUI and registered with `librexbase` (`rex_ios_set_host_metal_layer`) so the background
/// title thread renders directly into it without calling UIKit or spawning a competing `UIWindow`.
private final class MetalHostUIView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    var bridge: Metal360RuntimeBridge?
    var diagnostics: DiagnosticLogStore?
    /// Gameplay is on the TV layer: never register or resize this phone layer over it.
    var onExternalDisplay = false
    private var hasRegisteredLayer = false
    private var lastPixelWidth: Int32 = 0
    private var lastPixelHeight: Int32 = 0
    private var lastScale: Float = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isOpaque = true
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        publishLayerGeometry(forceRegister: true)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        publishLayerGeometry(forceRegister: false)
    }

    func publishLayerGeometry(forceRegister: Bool) {
        let scaleCG = window?.windowScene?.screen.nativeScale
            ?? window?.screen.nativeScale
            ?? UIScreen.main.nativeScale
        let scale = Float(scaleCG > 0 ? scaleCG : 1.0)
        var widthPts = bounds.width
        var heightPts = bounds.height
        if widthPts <= 0 || heightPts <= 0 {
            let screenBounds = window?.windowScene?.screen.bounds ?? UIScreen.main.bounds
            widthPts = max(screenBounds.width, screenBounds.height)
            heightPts = min(screenBounds.width, screenBounds.height)
        }
        let pixelWidth = max(1, Int32((widthPts * CGFloat(scale)).rounded()))
        let pixelHeight = max(1, Int32((heightPts * CGFloat(scale)).rounded()))

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.contentsScale = CGFloat(scale)
        metalLayer.drawableSize = CGSize(width: Int(pixelWidth), height: Int(pixelHeight))
        CATransaction.commit()

        guard let bridge, !onExternalDisplay else { return }
        if !hasRegisteredLayer || forceRegister {
            let layerPtr = Unmanaged.passUnretained(metalLayer).toOpaque()
            let bound = bridge.setHostMetalLayer(
                layerPtr,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                backingScale: scale
            )
            hasRegisteredLayer = true
            lastPixelWidth = pixelWidth
            lastPixelHeight = pixelHeight
            lastScale = scale
            diagnostics?.log(
                "host CAMetalLayer registered: \(pixelWidth)x\(pixelHeight) px (scale=\(scale)) bound=\(bound)",
                category: "metal"
            )
        } else if pixelWidth != lastPixelWidth || pixelHeight != lastPixelHeight || scale != lastScale {
            _ = bridge.resizeHostMetalLayer(
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                backingScale: scale
            )
            lastPixelWidth = pixelWidth
            lastPixelHeight = pixelHeight
            lastScale = scale
            diagnostics?.log(
                "host CAMetalLayer resized: \(pixelWidth)x\(pixelHeight) px (scale=\(scale))",
                category: "metal"
            )
        }
    }
}

private struct MetalHostLayerView: UIViewRepresentable {
    let bridge: Metal360RuntimeBridge
    let diagnostics: DiagnosticLogStore?
    let display: ExternalDisplayManager

    func makeUIView(context: Context) -> MetalHostUIView {
        let view = MetalHostUIView(frame: .zero)
        view.bridge = bridge
        view.diagnostics = diagnostics
        view.onExternalDisplay = display.state.isPresentingOnExternal
        display.reattachDeviceLayer = { [weak view] in
            view?.onExternalDisplay = false
            view?.publishLayerGeometry(forceRegister: true)
        }
        view.publishLayerGeometry(forceRegister: true)
        return view
    }

    func updateUIView(_ uiView: MetalHostUIView, context: Context) {
        uiView.bridge = bridge
        uiView.diagnostics = diagnostics
        uiView.onExternalDisplay = display.state.isPresentingOnExternal
        uiView.publishLayerGeometry(forceRegister: false)
    }
}

/// Current orientation mask requested by the host: launcher allows portrait + landscape; `GameHostView` locks to landscape.
@MainActor
public enum Metal360OrientationLock {
    public static var mask: UIInterfaceOrientationMask = .allButUpsideDown
}
#endif
