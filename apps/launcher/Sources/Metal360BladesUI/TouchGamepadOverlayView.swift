// SPDX-License-Identifier: 0BSD

import GameController
import Metal360LauncherCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Interactive Virtual Touch Gamepad preview & layout editor (ready to bind to `rexhid` on iOS).
public struct TouchGamepadOverlayView: View {
    /// `.editor` is the Settings layout editor; `.inGame` renders only the transparent controls
    /// over a running title.
    public enum Presentation: Sendable {
        case editor
        case inGame
    }

    @Binding public var layout: TouchPadLayout
    public let hardwareControllerConnected: Bool
    public let presentation: Presentation
    public let onSnapshotChange: ((VirtualGamepadSnapshot) -> Void)?
    public let onDismiss: (() -> Void)?
    /// Title for per-game layout overrides; `nil` edits the global layout.
    public let titleKey: String?
    public let gameDisplayName: String?
    public let store: TouchLayoutStore

    @State private var isEditMode: Bool = false
    @State private var previewEvenWhenHidden: Bool = true
    @State private var snapshot: VirtualGamepadSnapshot = VirtualGamepadSnapshot()
    @State private var leftStickDrag: CGSize = .zero
    @State private var rightStickDrag: CGSize = .zero
    @State private var profile: TouchLayoutProfile?
    @State private var autoHide = TouchOverlayAutoHideState()
    @State private var isLayoutEditorPresented = false
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    private var isCompactWidth: Bool {
        #if os(iOS)
        return horizontalSizeClass == .compact
        #else
        return false
        #endif
    }

    public init(
        layout: Binding<TouchPadLayout>,
        hardwareControllerConnected: Bool,
        presentation: Presentation = .editor,
        onSnapshotChange: ((VirtualGamepadSnapshot) -> Void)? = nil,
        onDismiss: (() -> Void)? = nil,
        titleKey: String? = nil,
        gameDisplayName: String? = nil,
        store: TouchLayoutStore = TouchLayoutStore()
    ) {
        self.titleKey = titleKey
        self.gameDisplayName = gameDisplayName
        self.store = store
        self._layout = layout
        self.hardwareControllerConnected = hardwareControllerConnected
        self.presentation = presentation
        self.onSnapshotChange = onSnapshotChange
        self.onDismiss = onDismiss
        self._profile = State(
            initialValue: store.load(
                titleKey: titleKey,
                fallback: TouchLayoutProfile(legacy: layout.wrappedValue)
            )
        )
    }

    private var shouldRenderOverlay: Bool {
        previewEvenWhenHidden || layout.shouldDisplayOverlay(hardwareControllerConnected: hardwareControllerConnected)
    }

    public var body: some View {
        switch presentation {
        case .editor:
            editorBody
        case .inGame:
            inGameBody
        }
    }

    private var activeProfile: TouchLayoutProfile {
        profile ?? TouchLayoutProfile(legacy: layout)
    }

    private var profileBinding: Binding<TouchLayoutProfile> {
        Binding(get: { activeProfile }, set: { profile = $0 })
    }

    private var inGameBody: some View {
        let current = activeProfile
        return ZStack(alignment: .top) {
            // Removing the canvas (rather than only fading it) also releases held touches and stops gyro.
            if !autoHide.isHidden {
                #if os(iOS)
                IOSMultiTouchGamepadView(
                    layout: current.applied(to: layout),
                    hiddenControls: current.hiddenControls,
                    placements: current.placements,
                    gyro: isLayoutEditorPresented ? GyroAimProcessor() : GyroAimProcessor(profile: current),
                    onSnapshotChange: { updated in
                        onSnapshotChange?(updated)
                    }
                )
                .allowsHitTesting(!isLayoutEditorPresented)
                .transition(.opacity)
                #else
                GeometryReader { geo in
                    overlayControls(in: geo.size)
                        .opacity(layout.opacity)
                }
                .coordinateSpace(name: "touchPadCanvas")
                .transition(.opacity)
                #endif

                if isLayoutEditorPresented {
                    TouchLayoutEditorView(
                        profile: profileBinding,
                        titleKey: titleKey,
                        gameDisplayName: gameDisplayName,
                        fallback: TouchLayoutProfile(legacy: layout),
                        store: store
                    ) {
                        isLayoutEditorPresented = false
                        loadProfile(for: titleKey)
                        refreshControllers()
                    }
                } else {
                    editLayoutButton
                }
            }
        }
        .animation(.easeInOut(duration: 0.25), value: autoHide.isHidden)
        .onAppear {
            loadProfile(for: titleKey)
            refreshControllers()
        }
        .onChange(of: titleKey) { _, newTitleKey in
            isLayoutEditorPresented = false
            loadProfile(for: newTitleKey)
            refreshControllers()
        }
        .onChange(of: current.autoHideWhenControllerConnected) { _, enabled in
            autoHide.autoHideEnabled = enabled
        }
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidConnect)) { _ in
            refreshControllers()
        }
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidDisconnect)) { _ in
            refreshControllers()
        }
        .onChange(of: autoHide.isHidden) { _, hidden in
            if hidden {
                isLayoutEditorPresented = false
            }
        }
        .onDisappear {
            snapshot = VirtualGamepadSnapshot()
            leftStickDrag = .zero
            rightStickDrag = .zero
            onSnapshotChange?(VirtualGamepadSnapshot())
        }
    }

    private var editLayoutButton: some View {
        Button {
            isLayoutEditorPresented = true
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.85))
                .frame(width: 30, height: 30)
                .background(Circle().fill(Color.black.opacity(0.4)))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.3), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .padding(.top, 8)
        .accessibilityLabel("Edit touch layout")
    }

    private func loadProfile(for key: String?) {
        profile = store.load(titleKey: key, fallback: TouchLayoutProfile(legacy: layout))
    }

    /// Same filter as the launcher: anything exposing a gamepad profile counts as physical.
    private func refreshControllers() {
        autoHide.autoHideEnabled = activeProfile.autoHideWhenControllerConnected
        autoHide.controllersChanged(
            count: GCController.controllers().filter { $0.extendedGamepad != nil || $0.microGamepad != nil }.count
        )
    }

    private var editorBody: some View {
        VStack(spacing: 12) {
            headerBar

            GeometryReader { geo in
                ZStack {
                    // Simulated 16:9 game viewport backdrop
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.08, green: 0.10, blue: 0.15),
                                    Color(red: 0.05, green: 0.06, blue: 0.09),
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                        )

                    VStack(spacing: 6) {
                        Text("METAL360 VIEWPORT PREVIEW")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(0.35))
                        Text(liveTelemetryText)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(0.55))
                    }

                    if shouldRenderOverlay {
                        overlayControls(in: geo.size)
                            .opacity(layout.opacity)
                    } else {
                        Label("Auto-hidden while physical controller is connected", systemImage: "gamecontroller.fill")
                            .font(.system(size: 13, weight: .medium, design: .rounded))
                            .foregroundStyle(BladesTheme.textSecondary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(Color.black.opacity(0.45)))
                    }
                }
                .coordinateSpace(name: "touchPadCanvas")
            }
            .frame(minHeight: 220)

            controlsFooter
        }
        .padding(isCompactWidth ? 12 : 18)
        .background(BladesTheme.canvasBackground.ignoresSafeArea())
    }

    private var headerBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Virtual Touch Gamepad")
                        .font(.system(size: isCompactWidth ? 16 : 18, weight: .bold, design: .rounded))
                        .foregroundStyle(BladesTheme.textPrimary)
                    Text(isEditMode ? "Drag any control cluster to reposition it." : "Test thumbsticks, D-pad, triggers, and ABXY face buttons.")
                        .font(.system(size: 11))
                        .foregroundStyle(BladesTheme.textSecondary)
                        .lineLimit(1)
                }
                Spacer()
                if !isCompactWidth {
                    modePicker
                }
                if let onDismiss {
                    BladeActionButton("Done", systemImage: "checkmark", accent: BladesTheme.accent(for: .settings)) {
                        onDismiss()
                    }
                }
            }
            if isCompactWidth {
                modePicker
            }
        }
    }

    private var modePicker: some View {
        Picker("Mode", selection: $isEditMode) {
            Text("Play Test").tag(false)
            Text("Edit Layout").tag(true)
        }
        .pickerStyle(.segmented)
        .frame(maxWidth: isCompactWidth ? .infinity : 210)
    }

    private func overlayControls(in size: CGSize) -> some View {
        let scale = layout.controlScale
        let ls = MultiTouchGamepadGeometry.baseAnchor(for: .leftShoulders)
        let rs = MultiTouchGamepadGeometry.baseAnchor(for: .rightShoulders)
        let cc = MultiTouchGamepadGeometry.baseAnchor(for: .centerCluster)
        let lStick = MultiTouchGamepadGeometry.baseAnchor(for: .leftStick)
        let dpad = MultiTouchGamepadGeometry.baseAnchor(for: .dpad)
        let rStick = MultiTouchGamepadGeometry.baseAnchor(for: .rightStick)
        let face = MultiTouchGamepadGeometry.baseAnchor(for: .faceButtons)
        return ZStack {
            // Top-left shoulders: LT / LB
            clusterContainer(.leftShoulders, in: size, baseX: ls.x, baseY: ls.y) {
                HStack(spacing: 8) {
                    triggerPill("LT", active: snapshot.leftTrigger > 0.5) { pressed in
                        snapshot.leftTrigger = pressed ? 1.0 : 0.0
                        emitSnapshot()
                    }
                    shoulderPill("LB", button: .leftShoulder)
                }
                .scaleEffect(scale)
            }

            // Top-right shoulders: RB / RT
            clusterContainer(.rightShoulders, in: size, baseX: rs.x, baseY: rs.y) {
                HStack(spacing: 8) {
                    shoulderPill("RB", button: .rightShoulder)
                    triggerPill("RT", active: snapshot.rightTrigger > 0.5) { pressed in
                        snapshot.rightTrigger = pressed ? 1.0 : 0.0
                        emitSnapshot()
                    }
                }
                .scaleEffect(scale)
            }

            // Lower-center utility cluster: Back / Guide / Start
            clusterContainer(.centerCluster, in: size, baseX: cc.x, baseY: cc.y) {
                HStack(spacing: 10) {
                    utilityPill("BACK", button: .back)
                    utilityPill("M360", button: .guide, highlighted: true)
                    utilityPill("START", button: .start)
                }
                .scaleEffect(scale)
            }

            // Left Thumbstick
            clusterContainer(.leftStick, in: size, baseX: lStick.x, baseY: lStick.y) {
                thumbstickView(label: "L", drag: $leftStickDrag) { nx, ny in
                    snapshot.leftX = nx
                    snapshot.leftY = ny
                    emitSnapshot()
                }
                .scaleEffect(scale)
            }

            // D-Pad
            clusterContainer(.dpad, in: size, baseX: dpad.x, baseY: dpad.y) {
                dpadView
                    .scaleEffect(scale)
            }

            // Right Thumbstick
            clusterContainer(.rightStick, in: size, baseX: rStick.x, baseY: rStick.y) {
                thumbstickView(label: "R", drag: $rightStickDrag) { nx, ny in
                    snapshot.rightX = nx
                    snapshot.rightY = ny
                    emitSnapshot()
                }
                .scaleEffect(scale)
            }

            // ABXY Face Cluster
            clusterContainer(.faceButtons, in: size, baseX: face.x, baseY: face.y) {
                faceButtonsView
                    .scaleEffect(scale)
            }
        }
    }

    private func clusterContainer<Content: View>(
        _ cluster: TouchControlCluster,
        in size: CGSize,
        baseX: Double,
        baseY: Double,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let offset = layout.offset(for: cluster)
        let posX = size.width * (baseX + offset.x)
        let posY = size.height * (baseY + offset.y)

        return content()
            .overlay(
                Group {
                    if isEditMode {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(BladesTheme.accent(for: .settings), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                            .padding(-6)
                    }
                }
            )
            .position(x: posX, y: posY)
            .gesture(
                isEditMode
                    ? DragGesture(coordinateSpace: .named("touchPadCanvas"))
                        .onChanged { value in
                            let nx = (value.location.x / max(size.width, 1)) - baseX
                            let ny = (value.location.y / max(size.height, 1)) - baseY
                            layout.setOffset(NormalizedOffset(x: nx, y: ny), for: cluster)
                        }
                    : nil
            )
    }

    private func thumbstickView(
        label: String,
        drag: Binding<CGSize>,
        onChange: @escaping (Float, Float) -> Void
    ) -> some View {
        let radius: CGFloat = 34
        return ZStack {
            Circle()
                .fill(Color.white.opacity(0.08))
                .frame(width: radius * 2.4, height: radius * 2.4)
                .overlay(
                    Circle()
                        .strokeBorder(
                            Color.white.opacity(layout.thumbstickMode == .floating ? 0.25 : 0.42),
                            style: StrokeStyle(lineWidth: 1.5, dash: layout.thumbstickMode == .floating ? [5, 4] : [])
                        )
                )

            Circle()
                .fill(Color.white.opacity(0.28))
                .frame(width: 34, height: 34)
                .overlay(
                    Text(label)
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.white)
                )
                .offset(drag.wrappedValue)
        }
        .contentShape(Circle())
        .gesture(
            isEditMode ? nil : DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let dx = value.translation.width
                    let dy = value.translation.height
                    let dist = hypot(dx, dy)
                    let clamped = min(dist, radius)
                    let angle = atan2(dy, dx)
                    let cx = cos(angle) * clamped
                    let cy = sin(angle) * clamped
                    drag.wrappedValue = CGSize(width: cx, height: cy)
                    onChange(Float(cx / radius), Float(-cy / radius))
                }
                .onEnded { _ in
                    drag.wrappedValue = .zero
                    onChange(0, 0)
                }
        )
    }

    private var dpadView: some View {
        VStack(spacing: 2) {
            dpadButton("chevron.up", button: .dpadUp)
            HStack(spacing: 24) {
                dpadButton("chevron.left", button: .dpadLeft)
                dpadButton("chevron.right", button: .dpadRight)
            }
            dpadButton("chevron.down", button: .dpadDown)
        }
    }

    private func dpadButton(_ icon: String, button: VirtualGamepadSnapshot.Buttons) -> some View {
        let active = snapshot.buttons.contains(button)
        return Image(systemName: icon)
            .font(.system(size: 12, weight: .bold))
            .foregroundStyle(Color.white)
            .frame(width: 28, height: 28)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(active ? BladesTheme.accent(for: .games) : Color.white.opacity(0.18))
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .gesture(
                isEditMode ? nil : DragGesture(minimumDistance: 0)
                    .onChanged { _ in setButton(button, pressed: true) }
                    .onEnded { _ in setButton(button, pressed: false) }
            )
    }

    private var faceButtonsView: some View {
        VStack(spacing: 4) {
            faceButton("Y", tint: Color.yellow, button: .y)
            HStack(spacing: 30) {
                faceButton("X", tint: Color.blue, button: .x)
                faceButton("B", tint: Color.red, button: .b)
            }
            faceButton("A", tint: Color.green, button: .a)
        }
    }

    private func faceButton(_ title: String, tint: Color, button: VirtualGamepadSnapshot.Buttons) -> some View {
        let active = snapshot.buttons.contains(button)
        return Text(title)
            .font(.system(size: 13, weight: .heavy, design: .rounded))
            .foregroundStyle(Color.white)
            .frame(width: 34, height: 34)
            .background(
                Circle()
                    .fill(active ? tint : tint.opacity(0.32))
            )
            .overlay(Circle().strokeBorder(Color.white.opacity(0.45), lineWidth: 1))
            .contentShape(Circle())
            .gesture(
                isEditMode ? nil : DragGesture(minimumDistance: 0)
                    .onChanged { _ in setButton(button, pressed: true) }
                    .onEnded { _ in setButton(button, pressed: false) }
            )
    }

    private func shoulderPill(_ title: String, button: VirtualGamepadSnapshot.Buttons) -> some View {
        let active = snapshot.buttons.contains(button)
        return Text(title)
            .font(.system(size: 11, weight: .bold, design: .rounded))
            .foregroundStyle(Color.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Capsule().fill(active ? BladesTheme.accent(for: .saveStates) : Color.white.opacity(0.18)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.35), lineWidth: 1))
            .contentShape(Capsule())
            .gesture(
                isEditMode ? nil : DragGesture(minimumDistance: 0)
                    .onChanged { _ in setButton(button, pressed: true) }
                    .onEnded { _ in setButton(button, pressed: false) }
            )
    }

    private func triggerPill(_ title: String, active: Bool, onPress: @escaping (Bool) -> Void) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .bold, design: .rounded))
            .foregroundStyle(Color.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Capsule().fill(active ? BladesTheme.accent(for: .splitScreen) : Color.white.opacity(0.15)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.35), lineWidth: 1))
            .contentShape(Capsule())
            .gesture(
                isEditMode ? nil : DragGesture(minimumDistance: 0)
                    .onChanged { _ in onPress(true) }
                    .onEnded { _ in onPress(false) }
            )
    }

    private func utilityPill(_ title: String, button: VirtualGamepadSnapshot.Buttons, highlighted: Bool = false) -> some View {
        let active = snapshot.buttons.contains(button)
        return Text(title)
            .font(.system(size: 10, weight: .bold, design: .rounded))
            .foregroundStyle(Color.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule().fill(
                    active
                        ? BladesTheme.accent(for: .games)
                        : (highlighted ? BladesTheme.accent(for: .games).opacity(0.32) : Color.white.opacity(0.15))
                )
            )
            .gesture(
                isEditMode ? nil : DragGesture(minimumDistance: 0)
                    .onChanged { _ in setButton(button, pressed: true) }
                    .onEnded { _ in setButton(button, pressed: false) }
            )
    }

    private var controlsFooter: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                HStack(spacing: 6) {
                    Text("Opacity")
                        .font(.caption)
                        .foregroundStyle(BladesTheme.textSecondary)
                    Slider(value: $layout.opacity, in: TouchPadLayout.opacityRange)
                        .frame(width: 96)
                }
                HStack(spacing: 6) {
                    Text("Scale")
                        .font(.caption)
                        .foregroundStyle(BladesTheme.textSecondary)
                    Slider(value: $layout.controlScale, in: TouchPadLayout.scaleRange)
                        .frame(width: 96)
                }
                Picker("Sticks", selection: $layout.thumbstickMode) {
                    ForEach(TouchStickMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 150)

                Toggle("Preview", isOn: $previewEvenWhenHidden)
                    .font(.caption)
                    .foregroundStyle(BladesTheme.textSecondary)
                    .toggleStyle(.switch)

                Button("Reset") {
                    layout.resetToDefaults()
                }
                .buttonStyle(.bordered)
            }
            .padding(.vertical, 2)
        }
    }

    private var liveTelemetryText: String {
        String(
            format: "L(%.2f, %.2f) R(%.2f, %.2f) LT:%.1f RT:%.1f MASK:0x%04X",
            snapshot.leftX, snapshot.leftY,
            snapshot.rightX, snapshot.rightY,
            snapshot.leftTrigger, snapshot.rightTrigger,
            snapshot.buttons.rawValue
        )
    }

    private func setButton(_ button: VirtualGamepadSnapshot.Buttons, pressed: Bool) {
        let wasPressed = snapshot.buttons.contains(button)
        if pressed {
            snapshot.buttons.insert(button)
            #if os(iOS)
            if !wasPressed && layout.hapticFeedbackEnabled {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
            #endif
        } else {
            snapshot.buttons.remove(button)
        }
        emitSnapshot()
    }

    private func emitSnapshot() {
        onSnapshotChange?(snapshot)
    }
}
