// SPDX-License-Identifier: 0BSD

#if os(iOS)
import Metal360LauncherCore
import SwiftUI
import UIKit

/// Native UIKit multi-touch virtual gamepad overlay for in-game iOS play.
///
/// Uses a single `UIView` with `isMultipleTouchEnabled = true` and CoreGraphics rendering so
/// simultaneous thumbstick steering, triggers, face buttons, and D-pad rolling never contend
/// or trigger SwiftUI layout passes at 120 Hz.
public struct IOSMultiTouchGamepadView: UIViewRepresentable {
    public let layout: TouchPadLayout
    public let hiddenControls: Set<String>
    public let placements: [String: TouchControlPlacement]
    public let gyro: GyroAimProcessor
    public let onSnapshotChange: (VirtualGamepadSnapshot) -> Void

    public init(
        layout: TouchPadLayout,
        hiddenControls: Set<String> = [],
        placements: [String: TouchControlPlacement] = [:],
        gyro: GyroAimProcessor = GyroAimProcessor(),
        onSnapshotChange: @escaping (VirtualGamepadSnapshot) -> Void
    ) {
        self.layout = layout
        self.hiddenControls = hiddenControls
        self.placements = placements
        self.gyro = gyro
        self.onSnapshotChange = onSnapshotChange
    }

    public func makeUIView(context: Context) -> MultiTouchGamepadCanvasView {
        let view = MultiTouchGamepadCanvasView(frame: .zero)
        view.layout = layout
        view.hiddenControls = hiddenControls
        view.placements = placements
        view.gyro = gyro
        view.onSnapshotChange = onSnapshotChange
        return view
    }

    public func updateUIView(_ uiView: MultiTouchGamepadCanvasView, context: Context) {
        uiView.onSnapshotChange = onSnapshotChange
        if uiView.layout != layout {
            uiView.layout = layout
        }
        if uiView.hiddenControls != hiddenControls {
            uiView.hiddenControls = hiddenControls
        }
        if uiView.placements != placements {
            uiView.placements = placements
        }
        if uiView.gyro != gyro {
            uiView.gyro = gyro
        }
    }
}

/// Full-screen transparent UIKit canvas tracking every simultaneous `UITouch` independently.
public final class MultiTouchGamepadCanvasView: UIView {
    public var layout: TouchPadLayout = TouchPadLayout() {
        didSet {
            if layout != oldValue {
                invalidateGeometry()
                setNeedsDisplay()
            }
        }
    }

    public var hiddenControls: Set<String> = [] {
        didSet {
            if hiddenControls != oldValue {
                invalidateGeometry()
                setNeedsDisplay()
            }
        }
    }

    public var placements: [String: TouchControlPlacement] = [:] {
        didSet {
            if placements != oldValue {
                invalidateGeometry()
                setNeedsDisplay()
            }
        }
    }

    /// Motion aiming config; CoreMotion only runs while the mode is not `.off` and the view is on screen.
    public var gyro = GyroAimProcessor() {
        didSet { updateGyroDriver() }
    }

    public var onSnapshotChange: ((VirtualGamepadSnapshot) -> Void)?

    private let gyroDriver = GyroAimMotionDriver()
    private var reducer = MultiTouchGamepadReducer()
    private var cachedGeometry: MultiTouchGamepadGeometry?
    private let impactGenerator = UIImpactFeedbackGenerator(style: .light)
    private var resignActiveObserver: NSObjectProtocol?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let observer = resignActiveObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func commonInit() {
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        impactGenerator.prepare()

        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.resetAllTouches()
            }
        }
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        updateGyroDriver()
        if window == nil {
            resetAllTouches()
        } else {
            invalidateGeometry()
            impactGenerator.prepare()
            setNeedsDisplay()
        }
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        invalidateGeometry()
        setNeedsDisplay()
    }

    public override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        invalidateGeometry()
        setNeedsDisplay()
    }

    /// Pass-through hit testing: only claim touches that land on an actual control zone.
    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard !isHidden, alpha > 0.01, bounds.contains(point) else { return false }
        let geometry = currentGeometry()
        return reducer.containsControl(at: point, geometry: geometry)
    }

    // MARK: - Multi-Touch Handling

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let geometry = currentGeometry()
        var snapshotChanged = false
        var visualChanged = false
        var triggerHaptic = false

        for touch in touches {
            let id = Self.touchID(for: touch)
            let pt = touch.location(in: self)
            let update = reducer.touchBegan(id: id, at: pt, timestamp: touch.timestamp, geometry: geometry)
            snapshotChanged = snapshotChanged || update.snapshotChanged
            visualChanged = visualChanged || update.visualChanged
            triggerHaptic = triggerHaptic || update.shouldTriggerHaptic
        }

        finishTouchBatch(
            snapshotChanged: snapshotChanged,
            visualChanged: visualChanged,
            triggerHaptic: triggerHaptic
        )
    }

    public override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let geometry = currentGeometry()
        var snapshotChanged = false
        var visualChanged = false
        var triggerHaptic = false

        for touch in touches {
            let id = Self.touchID(for: touch)
            let pt = touch.location(in: self)
            let update = reducer.touchMoved(id: id, to: pt, geometry: geometry)
            snapshotChanged = snapshotChanged || update.snapshotChanged
            visualChanged = visualChanged || update.visualChanged
            triggerHaptic = triggerHaptic || update.shouldTriggerHaptic
        }

        finishTouchBatch(
            snapshotChanged: snapshotChanged,
            visualChanged: visualChanged,
            triggerHaptic: triggerHaptic
        )
    }

    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        let geometry = currentGeometry()
        var snapshotChanged = false
        var visualChanged = false

        for touch in touches {
            let id = Self.touchID(for: touch)
            let update = reducer.touchEnded(id: id, geometry: geometry)
            snapshotChanged = snapshotChanged || update.snapshotChanged
            visualChanged = visualChanged || update.visualChanged
        }

        finishTouchBatch(
            snapshotChanged: snapshotChanged,
            visualChanged: visualChanged,
            triggerHaptic: false
        )
    }

    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        let geometry = currentGeometry()
        var snapshotChanged = false
        var visualChanged = false

        for touch in touches {
            let id = Self.touchID(for: touch)
            let update = reducer.touchCancelled(id: id, geometry: geometry)
            snapshotChanged = snapshotChanged || update.snapshotChanged
            visualChanged = visualChanged || update.visualChanged
        }

        finishTouchBatch(
            snapshotChanged: snapshotChanged,
            visualChanged: visualChanged,
            triggerHaptic: false
        )
    }

    public func resetAllTouches() {
        let geometry = currentGeometry()
        let update = reducer.cancelAll(geometry: geometry)
        if update.snapshotChanged {
            onSnapshotChange?(update.snapshot)
        }
        if update.visualChanged {
            setNeedsDisplay()
        }
    }

    private func finishTouchBatch(
        snapshotChanged: Bool,
        visualChanged: Bool,
        triggerHaptic: Bool
    ) {
        if snapshotChanged {
            onSnapshotChange?(reducer.snapshot)
        }
        if triggerHaptic && layout.hapticFeedbackEnabled {
            impactGenerator.impactOccurred()
            impactGenerator.prepare()
        }
        if visualChanged {
            setNeedsDisplay()
        }
    }

    private func updateGyroDriver() {
        let wantsGyro = gyro.mode != .off && window != nil
        if wantsGyro && !gyroDriver.isRunning {
            gyroDriver.start { [weak self] pitchRate, yawRate, dt in
                self?.applyGyroSample(pitchRate: pitchRate, yawRate: yawRate, dt: dt)
            }
        } else if !wantsGyro && gyroDriver.isRunning {
            gyroDriver.stop()
            let update = reducer.setGyroDelta(rx: 0, ry: 0, geometry: currentGeometry())
            if update.snapshotChanged {
                onSnapshotChange?(update.snapshot)
            }
        }
    }

    private func applyGyroSample(pitchRate: Double, yawRate: Double, dt: Double) {
        let delta = gyro.stickDelta(
            pitchRate: pitchRate,
            yawRate: yawRate,
            dt: dt,
            leftTrigger: reducer.snapshot.leftTrigger
        )
        let update = reducer.setGyroDelta(rx: delta.rx, ry: delta.ry, geometry: currentGeometry())
        // Gyro never changes what is drawn, so skip the redraw and only forward input.
        if update.snapshotChanged {
            onSnapshotChange?(update.snapshot)
        }
    }

    private static func touchID(for touch: UITouch) -> TouchID {
        TouchID(UInt(bitPattern: ObjectIdentifier(touch)))
    }

    // MARK: - Geometry

    private func invalidateGeometry() {
        cachedGeometry = nil
    }

    private func currentGeometry() -> MultiTouchGamepadGeometry {
        if let cachedGeometry, cachedGeometry.canvasSize == bounds.size {
            return cachedGeometry
        }
        let geom = MultiTouchGamepadGeometry(
            canvasSize: bounds.size,
            safeInsets: effectiveSafeInsets(),
            layout: layout,
            hiddenControls: hiddenControls,
            placements: placements
        )
        cachedGeometry = geom
        return geom
    }

    /// Returns minimal wing-mounted edge clearance (~10–14 pt) so left/right control clusters sit
    /// cleanly in the pillarbox wings outside the 16:9 game viewport instead of being pushed 60 pt inward.
    private func effectiveSafeInsets() -> TouchEdgeInsets {
        var top = safeAreaInsets.top
        var left = safeAreaInsets.left
        var bottom = safeAreaInsets.bottom
        var right = safeAreaInsets.right

        if let window {
            let winInsets = window.safeAreaInsets
            let frameInWindow = convert(bounds, to: window)
            let winBounds = window.bounds
            top = max(top, max(0, winInsets.top - frameInWindow.minY))
            left = max(left, max(0, winInsets.left - frameInWindow.minX))
            bottom = max(bottom, max(0, winInsets.bottom - (winBounds.maxY - frameInWindow.maxY)))
            right = max(right, max(0, winInsets.right - (winBounds.maxX - frameInWindow.maxX)))
        }

        // Clamp horizontal safe insets to minimal edge clearance (~12 pt) so the full screen wings are used.
        return TouchEdgeInsets(
            top: min(top, 12),
            left: left > 0 ? min(left, 12) : 0,
            bottom: bottom > 0 ? min(bottom, 8) : 0,
            right: right > 0 ? min(right, 12) : 0
        )
    }

    // MARK: - CoreGraphics Rendering

    public override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext(), bounds.width > 1, bounds.height > 1 else {
            return
        }
        let geom = currentGeometry()
        let snap = reducer.snapshot

        ctx.saveGState()
        ctx.setAlpha(CGFloat(layout.opacity))
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)

        // Thumbsticks
        if geom.isVisible(TouchControlID.leftStick) {
            drawThumbstick(
                in: ctx,
                geometry: geom,
                restCenter: geom.leftStickCenter,
                activeOrigin: reducer.leftStickVisualOrigin,
                knobOffset: reducer.leftStickKnobOffset,
                label: "L",
                clickHeld: snap.buttons.contains(.leftThumb)
            )
        }
        if geom.isVisible(TouchControlID.rightStick) {
            drawThumbstick(
                in: ctx,
                geometry: geom,
                restCenter: geom.rightStickCenter,
                activeOrigin: reducer.rightStickVisualOrigin,
                knobOffset: reducer.rightStickKnobOffset,
                label: "R",
                clickHeld: snap.buttons.contains(.rightThumb)
            )
        }

        // D-Pad
        if geom.isVisible(TouchControlID.dpad) {
            drawDPad(in: ctx, geometry: geom, buttons: snap.buttons)
        }

        // ABXY Face Buttons
        for face in geom.faceButtons {
            drawFaceButton(
                in: ctx,
                control: face,
                pressed: snap.buttons.contains(face.button),
                scale: geom.scale
            )
        }

        // Shoulders, Triggers, and Lower-Center Utility Pills
        for capsule in geom.allCapsules {
            let pressed: Bool
            let accent: UIColor
            switch capsule.kind {
            case .leftTrigger:
                pressed = snap.leftTrigger > 0.5
                accent = Self.triggerAccent
            case .rightTrigger:
                pressed = snap.rightTrigger > 0.5
                accent = Self.triggerAccent
            case .button(let btn):
                pressed = snap.buttons.contains(btn)
                accent = btn == .leftShoulder || btn == .rightShoulder ? Self.bumperAccent : Self.xboxGreen
            }
            drawCapsule(in: ctx, control: capsule, pressed: pressed, accent: accent, scale: geom.scale)
        }

        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }

    private func drawThumbstick(
        in ctx: CGContext,
        geometry: MultiTouchGamepadGeometry,
        restCenter: CGPoint,
        activeOrigin: CGPoint?,
        knobOffset: CGVector,
        label: String,
        clickHeld: Bool
    ) {
        let isActive = activeOrigin != nil
        let ringCenter = activeOrigin ?? restCenter
        let outerR = geometry.stickOuterRadius
        let knobR = geometry.stickKnobRadius
        let knobCenter = CGPoint(x: ringCenter.x + knobOffset.dx, y: ringCenter.y + knobOffset.dy)

        let outerRect = CGRect(x: ringCenter.x - outerR, y: ringCenter.y - outerR, width: outerR * 2, height: outerR * 2)

        // Outer translucent well
        ctx.saveGState()
        ctx.setFillColor(UIColor(white: 0.05, alpha: isActive ? 0.34 : 0.24).cgColor)
        ctx.fillEllipse(in: outerRect)

        // Outer ring stroke (dashed in floating mode when idle, solid when active or fixed)
        let ringColor: UIColor = clickHeld
            ? Self.xboxGreen
            : (isActive ? UIColor(white: 1.0, alpha: 0.72) : UIColor(white: 1.0, alpha: 0.36))
        ctx.setStrokeColor(ringColor.cgColor)
        ctx.setLineWidth(isActive ? 2.2 : 1.6)
        if geometry.thumbstickMode == .floating && !isActive {
            ctx.setLineDash(phase: 0, lengths: [6 * geometry.scale, 5 * geometry.scale])
        }
        ctx.strokeEllipse(in: outerRect.insetBy(dx: 1, dy: 1))
        ctx.setLineDash(phase: 0, lengths: [])

        // Subtle cardinal ticks inside ring
        ctx.setStrokeColor(UIColor(white: 1.0, alpha: 0.20).cgColor)
        ctx.setLineWidth(1.2)
        let tickInner = outerR - 8 * geometry.scale
        let tickOuter = outerR - 2.5 * geometry.scale
        for angle in [0.0, .pi * 0.5, .pi, .pi * 1.5] {
            let ca = CGFloat(cos(angle))
            let sa = CGFloat(sin(angle))
            ctx.move(to: CGPoint(x: ringCenter.x + ca * tickInner, y: ringCenter.y + sa * tickInner))
            ctx.addLine(to: CGPoint(x: ringCenter.x + ca * tickOuter, y: ringCenter.y + sa * tickOuter))
        }
        ctx.strokePath()

        // Moving thumb nub
        let knobRect = CGRect(x: knobCenter.x - knobR, y: knobCenter.y - knobR, width: knobR * 2, height: knobR * 2)
        let knobFill: UIColor = clickHeld
            ? Self.xboxGreen.withAlphaComponent(0.85)
            : (isActive ? UIColor(white: 1.0, alpha: 0.44) : UIColor(white: 1.0, alpha: 0.24))
        ctx.setFillColor(knobFill.cgColor)
        ctx.fillEllipse(in: knobRect)
        ctx.setStrokeColor(UIColor(white: 1.0, alpha: isActive ? 0.90 : 0.52).cgColor)
        ctx.setLineWidth(1.6)
        ctx.strokeEllipse(in: knobRect.insetBy(dx: 0.8, dy: 0.8))

        drawCenteredText(
            clickHeld ? "\(label)3" : label,
            in: knobRect,
            fontSize: 13 * geometry.scale,
            weight: .bold,
            color: .white
        )
        ctx.restoreGState()
    }

    private func drawDPad(
        in ctx: CGContext,
        geometry: MultiTouchGamepadGeometry,
        buttons: VirtualGamepadSnapshot.Buttons
    ) {
        let c = geometry.dpadCenter
        let arm = geometry.dpadArmSize
        let off = geometry.dpadArmOffset
        let corner = 8 * geometry.scale

        // Subtle circular backdrop behind D-pad cross
        let wellR = off + arm * 0.62
        let wellRect = CGRect(x: c.x - wellR, y: c.y - wellR, width: wellR * 2, height: wellR * 2)
        ctx.saveGState()
        ctx.setFillColor(UIColor(white: 0.05, alpha: 0.22).cgColor)
        ctx.fillEllipse(in: wellRect)
        ctx.setStrokeColor(UIColor(white: 1.0, alpha: 0.20).cgColor)
        ctx.setLineWidth(1.2)
        ctx.strokeEllipse(in: wellRect.insetBy(dx: 0.6, dy: 0.6))

        // Center hub
        let hubRect = CGRect(x: c.x - arm * 0.48, y: c.y - arm * 0.48, width: arm * 0.96, height: arm * 0.96)
        ctx.setFillColor(UIColor(white: 0.16, alpha: 0.55).cgColor)
        ctx.fill(hubRect)

        let arms: [(button: VirtualGamepadSnapshot.Buttons, rect: CGRect, glyph: String)] = [
            (.dpadUp, CGRect(x: c.x - arm * 0.5, y: c.y - off - arm * 0.5, width: arm, height: arm), "▲"),
            (.dpadDown, CGRect(x: c.x - arm * 0.5, y: c.y + off - arm * 0.5, width: arm, height: arm), "▼"),
            (.dpadLeft, CGRect(x: c.x - off - arm * 0.5, y: c.y - arm * 0.5, width: arm, height: arm), "◀"),
            (.dpadRight, CGRect(x: c.x + off - arm * 0.5, y: c.y - arm * 0.5, width: arm, height: arm), "▶"),
        ]

        for item in arms {
            let active = buttons.contains(item.button)
            let path = UIBezierPath(roundedRect: item.rect, cornerRadius: corner)
            ctx.addPath(path.cgPath)
            ctx.setFillColor((active ? Self.xboxGreen.withAlphaComponent(0.88) : UIColor(white: 0.18, alpha: 0.58)).cgColor)
            ctx.fillPath()

            ctx.addPath(path.cgPath)
            ctx.setStrokeColor(UIColor(white: 1.0, alpha: active ? 0.92 : 0.40).cgColor)
            ctx.setLineWidth(active ? 1.8 : 1.2)
            ctx.strokePath()

            drawCenteredText(
                item.glyph,
                in: item.rect,
                fontSize: 13 * geometry.scale,
                weight: .bold,
                color: .white
            )
        }
        ctx.restoreGState()
    }

    private func drawFaceButton(
        in ctx: CGContext,
        control: TouchCircleControl,
        pressed: Bool,
        scale: CGFloat
    ) {
        let tint = Self.faceColor(for: control.button)
        let r = control.visualRadius
        let rect = CGRect(x: control.center.x - r, y: control.center.y - r, width: r * 2, height: r * 2)

        ctx.saveGState()
        if pressed {
            let halo = rect.insetBy(dx: -4 * scale, dy: -4 * scale)
            ctx.setFillColor(tint.withAlphaComponent(0.32).cgColor)
            ctx.fillEllipse(in: halo)
        }

        // Dark backing for readability over bright sky/headlights
        ctx.setFillColor(UIColor(white: 0.04, alpha: 0.42).cgColor)
        ctx.fillEllipse(in: rect)

        // Colored face fill
        ctx.setFillColor(tint.withAlphaComponent(pressed ? 0.92 : 0.38).cgColor)
        ctx.fillEllipse(in: rect)

        // Rim
        ctx.setStrokeColor((pressed ? UIColor.white : tint.withAlphaComponent(0.88)).cgColor)
        ctx.setLineWidth(pressed ? 2.4 : 1.6)
        ctx.strokeEllipse(in: rect.insetBy(dx: 1, dy: 1))

        drawCenteredText(
            control.label,
            in: rect,
            fontSize: 17 * scale,
            weight: .heavy,
            color: .white
        )
        ctx.restoreGState()
    }

    private func drawCapsule(
        in ctx: CGContext,
        control: TouchCapsuleControl,
        pressed: Bool,
        accent: UIColor,
        scale: CGFloat
    ) {
        let rect = control.visualRect
        let corner = rect.height * 0.5
        let path = UIBezierPath(roundedRect: rect, cornerRadius: corner)

        ctx.saveGState()
        if pressed {
            let haloPath = UIBezierPath(roundedRect: rect.insetBy(dx: -3 * scale, dy: -3 * scale), cornerRadius: corner + 3 * scale)
            ctx.addPath(haloPath.cgPath)
            ctx.setFillColor(accent.withAlphaComponent(0.30).cgColor)
            ctx.fillPath()
        }

        let fill: UIColor
        if pressed {
            fill = accent.withAlphaComponent(0.88)
        } else if control.highlighted {
            fill = Self.xboxGreen.withAlphaComponent(0.34)
        } else {
            fill = UIColor(white: 0.08, alpha: 0.48)
        }

        ctx.addPath(path.cgPath)
        ctx.setFillColor(fill.cgColor)
        ctx.fillPath()

        ctx.addPath(path.cgPath)
        ctx.setStrokeColor(UIColor(white: 1.0, alpha: pressed ? 0.95 : 0.42).cgColor)
        ctx.setLineWidth(pressed ? 2.0 : 1.3)
        ctx.strokePath()

        let fontSize: CGFloat = rect.height >= 34 * scale ? 13 * scale : 10.5 * scale
        drawCenteredText(control.label, in: rect, fontSize: fontSize, weight: .bold, color: .white)
        ctx.restoreGState()
    }

    private func drawCenteredText(
        _ text: String,
        in rect: CGRect,
        fontSize: CGFloat,
        weight: UIFont.Weight,
        color: UIColor
    ) {
        let font = UIFont.systemFont(ofSize: max(8, fontSize), weight: weight)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
        ]
        let ns = text as NSString
        let size = ns.size(withAttributes: attrs)
        let drawPoint = CGPoint(
            x: rect.midX - size.width * 0.5,
            y: rect.midY - size.height * 0.5
        )
        ns.draw(at: drawPoint, withAttributes: attrs)
    }

    private static let xboxGreen = UIColor(red: 0.22, green: 0.80, blue: 0.36, alpha: 1.0)
    private static let triggerAccent = UIColor(red: 0.96, green: 0.58, blue: 0.16, alpha: 1.0)
    private static let bumperAccent = UIColor(red: 0.28, green: 0.66, blue: 0.98, alpha: 1.0)

    private static func faceColor(for button: VirtualGamepadSnapshot.Buttons) -> UIColor {
        switch button {
        case .a: return UIColor(red: 0.18, green: 0.80, blue: 0.44, alpha: 1.0) // Green
        case .b: return UIColor(red: 0.90, green: 0.29, blue: 0.24, alpha: 1.0) // Red
        case .x: return UIColor(red: 0.20, green: 0.58, blue: 0.94, alpha: 1.0) // Blue
        case .y: return UIColor(red: 0.95, green: 0.77, blue: 0.06, alpha: 1.0) // Yellow
        default: return xboxGreen
        }
    }
}
#endif
