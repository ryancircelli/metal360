// SPDX-License-Identifier: 0BSD

import CoreGraphics
import Foundation

/// Safe-area insets independent of UIKit/AppKit so geometry can be tested on macOS.
public struct TouchEdgeInsets: Equatable, Sendable {
    public var top: CGFloat
    public var left: CGFloat
    public var bottom: CGFloat
    public var right: CGFloat

    public init(top: CGFloat = 0, left: CGFloat = 0, bottom: CGFloat = 0, right: CGFloat = 0) {
        self.top = max(0, top)
        self.left = max(0, left)
        self.bottom = max(0, bottom)
        self.right = max(0, right)
    }

    public static let zero = TouchEdgeInsets()
}

/// Platform-agnostic identifier for an active finger (`UITouch` identity on iOS).
public struct TouchID: Hashable, Sendable {
    public let rawValue: UInt

    public init(_ rawValue: UInt) {
        self.rawValue = rawValue
    }
}

/// Logical control assigned to a single active touch.
public enum ActiveTouchRole: Equatable, Sendable {
    case leftStick(origin: CGPoint, current: CGPoint, clickHeld: Bool)
    case rightStick(origin: CGPoint, current: CGPoint, clickHeld: Bool)
    case dpad(current: CGPoint)
    case button(VirtualGamepadSnapshot.Buttons)
    case leftTrigger
    case rightTrigger
}

/// Visual & hit-test descriptor for a circular face button.
public struct TouchCircleControl: Equatable, Sendable {
    public let label: String
    public let button: VirtualGamepadSnapshot.Buttons
    public let center: CGPoint
    public let visualRadius: CGFloat
    public let hitRadius: CGFloat

    public init(
        label: String,
        button: VirtualGamepadSnapshot.Buttons,
        center: CGPoint,
        visualRadius: CGFloat,
        hitRadius: CGFloat
    ) {
        self.label = label
        self.button = button
        self.center = center
        self.visualRadius = visualRadius
        self.hitRadius = hitRadius
    }
}

/// Visual & hit-test descriptor for a capsule/pill trigger, shoulder, or utility button.
public struct TouchCapsuleControl: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case leftTrigger
        case rightTrigger
        case button(VirtualGamepadSnapshot.Buttons)
    }

    public let label: String
    public let kind: Kind
    public let visualRect: CGRect
    public let hitRect: CGRect
    public let highlighted: Bool

    public init(
        label: String,
        kind: Kind,
        visualRect: CGRect,
        hitRect: CGRect,
        highlighted: Bool = false
    ) {
        self.label = label
        self.kind = kind
        self.visualRect = visualRect
        self.hitRect = hitRect
        self.highlighted = highlighted
    }
}

/// Computed landscape virtual gamepad geometry for a given canvas size, safe area, and layout.
public struct MultiTouchGamepadGeometry: Equatable, Sendable {
    public static let defaultDeadzone: CGFloat = 0.08
    public static let doubleTapWindow: TimeInterval = 0.28

    /// Shared normalized base anchors used by both the iOS in-game overlay and the layout editor.
    ///
    /// Anchors Left Wing (`LT/LB`, `Left Stick`, `D-Pad`) out along the far-left margin (`0.08–0.13`)
    /// and Right Wing (`RB/RT`, `ABXY`, `Right Stick`) out along the far-right margin (`0.87–0.92`)
    /// so the 16:9 Xbox 360 center viewport remains unobstructed like Joy-Cons / Backbone.
    public static func baseAnchor(for cluster: TouchControlCluster) -> (x: Double, y: Double) {
        switch cluster {
        case .leftShoulders: return (0.095, 0.16)
        case .rightShoulders: return (0.905, 0.16)
        case .centerCluster: return (0.50, 0.92)
        case .leftStick: return (0.085, 0.45)
        case .dpad: return (0.13, 0.80)
        case .rightStick: return (0.87, 0.80)
        case .faceButtons: return (0.915, 0.45)
        }
    }

    public let canvasSize: CGSize
    public let safeRect: CGRect
    public let scale: CGFloat
    public let thumbstickMode: TouchStickMode
    public let deadzone: CGFloat

    public let leftStickCenter: CGPoint
    public let rightStickCenter: CGPoint
    public let stickOuterRadius: CGFloat
    public let stickThrowRadius: CGFloat
    public let stickKnobRadius: CGFloat
    public let stickCaptureRadius: CGFloat

    public let dpadCenter: CGPoint
    public let dpadArmSize: CGFloat
    public let dpadArmOffset: CGFloat
    public let dpadCaptureRadius: CGFloat

    public let faceClusterCenter: CGPoint
    public let faceButtons: [TouchCircleControl]

    public let leftTrigger: TouchCapsuleControl
    public let leftShoulder: TouchCapsuleControl
    public let rightShoulder: TouchCapsuleControl
    public let rightTrigger: TouchCapsuleControl
    public let centerButtons: [TouchCapsuleControl]
    /// Control labels / `TouchControlID`s that are neither drawn nor hit-tested.
    public let hiddenControls: Set<String>

    /// Visible triggers, shoulders, and utility pills.
    public var allCapsules: [TouchCapsuleControl] {
        ([leftTrigger, leftShoulder, rightShoulder, rightTrigger] + centerButtons).filter { !hiddenControls.contains($0.label) }
    }

    public func isVisible(_ id: String) -> Bool {
        !hiddenControls.contains(id)
    }

    public init(
        canvasSize: CGSize,
        safeInsets: TouchEdgeInsets = .zero,
        layout: TouchPadLayout = TouchPadLayout(),
        deadzone: CGFloat = MultiTouchGamepadGeometry.defaultDeadzone,
        hiddenControls: Set<String> = [],
        placements: [String: TouchControlPlacement] = [:]
    ) {
        self.hiddenControls = hiddenControls
        let clampedW = max(canvasSize.width, 1)
        let clampedH = max(canvasSize.height, 1)
        self.canvasSize = CGSize(width: clampedW, height: clampedH)
        self.thumbstickMode = layout.thumbstickMode
        self.deadzone = min(max(deadzone, 0), 0.5)

        // Wing-mounted full-screen canvas: keep only minimal edge clearance (~10–14 pt) rather than
        // over-insetting the entire left/right control columns 60 pt inward into the 16:9 game viewport.
        let minimalEdgeX: CGFloat = 12.0
        let minimalBottom: CGFloat = 8.0
        let leftInset = min(max(safeInsets.left > 0 ? minimalEdgeX : 0, min(safeInsets.left, minimalEdgeX)), clampedW * 0.10)
        let rightInset = min(max(safeInsets.right > 0 ? minimalEdgeX : 0, min(safeInsets.right, minimalEdgeX)), clampedW * 0.10)
        let topInset = min(safeInsets.top, clampedH * 0.12)
        let bottomInset = min(max(safeInsets.bottom > 0 ? minimalBottom : 0, min(safeInsets.bottom, minimalBottom)), clampedH * 0.10)
        let playable = CGRect(
            x: leftInset,
            y: topInset,
            width: max(1, clampedW - leftInset - rightInset),
            height: max(1, clampedH - topInset - bottomInset)
        )
        self.safeRect = playable

        let compactFactor = min(1.0, max(0.75, min(playable.width / 700.0, playable.height / 350.0)))
        let s = CGFloat(layout.controlScale) * compactFactor
        self.scale = s

        func clusterCenter(
            _ cluster: TouchControlCluster,
            marginX: CGFloat,
            marginTop: CGFloat,
            marginBottom: CGFloat
        ) -> CGPoint {
            // Absolute placements (custom layouts/presets) win over the legacy ±0.25 anchor offsets.
            let base = Self.baseAnchor(for: cluster)
            let offset = layout.offset(for: cluster)
            let placement = placements[cluster.rawValue]
            let rawX = playable.minX + playable.width * CGFloat(placement?.x ?? base.x + offset.x)
            let rawY = playable.minY + playable.height * CGFloat(placement?.y ?? base.y + offset.y)
            let minX = playable.minX + min(marginX, playable.width * 0.45)
            let maxX = playable.maxX - min(marginX, playable.width * 0.45)
            let minY = playable.minY + min(marginTop, playable.height * 0.45)
            let maxY = playable.maxY - min(marginBottom, playable.height * 0.45)
            return CGPoint(
                x: min(max(rawX, minX), max(minX, maxX)),
                y: min(max(rawY, minY), max(minY, maxY))
            )
        }

        // Thumbsticks: compact wing-mounted 52pt outer ring, 46pt throw radius, 70pt capture radius.
        self.stickOuterRadius = 52 * s
        self.stickThrowRadius = 46 * s
        self.stickKnobRadius = 22 * s
        self.stickCaptureRadius = 70 * s

        self.leftStickCenter = clusterCenter(
            .leftStick,
            marginX: 54 * s,
            marginTop: 54 * s,
            marginBottom: 54 * s
        )
        self.rightStickCenter = clusterCenter(
            .rightStick,
            marginX: 54 * s,
            marginTop: 54 * s,
            marginBottom: 54 * s
        )

        // D-pad: 36pt arms with thumb-roll capture zone tucked into lower-left wing.
        self.dpadArmSize = 36 * s
        self.dpadArmOffset = 32 * s
        self.dpadCaptureRadius = 56 * s
        self.dpadCenter = clusterCenter(
            .dpad,
            marginX: 52 * s,
            marginTop: 52 * s,
            marginBottom: 52 * s
        )

        // Face buttons: 44pt visual circles (22pt radius), generous hit circles with nearest-button tie breaking.
        let faceVisualRadius: CGFloat = 22 * s
        let faceHitRadius: CGFloat = 32 * s
        let faceOffset: CGFloat = 42 * s
        let faceCenter = clusterCenter(
            .faceButtons,
            marginX: faceOffset + faceVisualRadius + 2,
            marginTop: faceOffset + faceVisualRadius + 2,
            marginBottom: faceOffset + faceVisualRadius + 2
        )
        self.faceClusterCenter = faceCenter
        self.faceButtons = [
            TouchCircleControl(
                label: "Y",
                button: .y,
                center: CGPoint(x: faceCenter.x, y: faceCenter.y - faceOffset),
                visualRadius: faceVisualRadius,
                hitRadius: faceHitRadius
            ),
            TouchCircleControl(
                label: "X",
                button: .x,
                center: CGPoint(x: faceCenter.x - faceOffset, y: faceCenter.y),
                visualRadius: faceVisualRadius,
                hitRadius: faceHitRadius
            ),
            TouchCircleControl(
                label: "B",
                button: .b,
                center: CGPoint(x: faceCenter.x + faceOffset, y: faceCenter.y),
                visualRadius: faceVisualRadius,
                hitRadius: faceHitRadius
            ),
            TouchCircleControl(
                label: "A",
                button: .a,
                center: CGPoint(x: faceCenter.x, y: faceCenter.y + faceOffset),
                visualRadius: faceVisualRadius,
                hitRadius: faceHitRadius
            ),
        ].filter { !hiddenControls.contains($0.label) }

        // Wing-mounted top shoulders & triggers. Keep right shoulders clearly below the top-right HUD handle (~44pt).
        let triggerW: CGFloat = 64 * s
        let bumperW: CGFloat = 58 * s
        let shoulderH: CGFloat = 38 * s
        let shoulderGap: CGFloat = 8 * s
        let shoulderTotalW = triggerW + shoulderGap + bumperW
        let shoulderHitPadX: CGFloat = 6 * s
        let shoulderHitPadY: CGFloat = 8 * s
        let topHudClearance: CGFloat = max(46.0, topInset) + (shoulderH * 0.5) + shoulderHitPadY

        let leftShouldersCenter = clusterCenter(
            .leftShoulders,
            marginX: shoulderTotalW * 0.5 + 2,
            marginTop: max(topHudClearance - topInset, shoulderH * 0.5 + shoulderHitPadY + 4),
            marginBottom: shoulderH * 0.5 + 8
        )
        let ltRect = CGRect(
            x: leftShouldersCenter.x - shoulderTotalW * 0.5,
            y: leftShouldersCenter.y - shoulderH * 0.5,
            width: triggerW,
            height: shoulderH
        )
        let lbRect = CGRect(
            x: ltRect.maxX + shoulderGap,
            y: leftShouldersCenter.y - shoulderH * 0.5,
            width: bumperW,
            height: shoulderH
        )
        self.leftTrigger = TouchCapsuleControl(
            label: "LT",
            kind: .leftTrigger,
            visualRect: ltRect,
            hitRect: ltRect.insetBy(dx: -shoulderHitPadX, dy: -shoulderHitPadY)
        )
        self.leftShoulder = TouchCapsuleControl(
            label: "LB",
            kind: .button(.leftShoulder),
            visualRect: lbRect,
            hitRect: lbRect.insetBy(dx: -shoulderHitPadX, dy: -shoulderHitPadY)
        )

        let rightShouldersCenter = clusterCenter(
            .rightShoulders,
            marginX: shoulderTotalW * 0.5 + 2,
            marginTop: max(topHudClearance - topInset, shoulderH * 0.5 + shoulderHitPadY + 4),
            marginBottom: shoulderH * 0.5 + 8
        )
        let rbRect = CGRect(
            x: rightShouldersCenter.x - shoulderTotalW * 0.5,
            y: rightShouldersCenter.y - shoulderH * 0.5,
            width: bumperW,
            height: shoulderH
        )
        let rtRect = CGRect(
            x: rbRect.maxX + shoulderGap,
            y: rightShouldersCenter.y - shoulderH * 0.5,
            width: triggerW,
            height: shoulderH
        )
        self.rightShoulder = TouchCapsuleControl(
            label: "RB",
            kind: .button(.rightShoulder),
            visualRect: rbRect,
            hitRect: rbRect.insetBy(dx: -shoulderHitPadX, dy: -shoulderHitPadY)
        )
        self.rightTrigger = TouchCapsuleControl(
            label: "RT",
            kind: .rightTrigger,
            visualRect: rtRect,
            hitRect: rtRect.insetBy(dx: -shoulderHitPadX, dy: -shoulderHitPadY)
        )

        // Compact bottom-edge utility pills: BACK / M360 / START along baseY ≈ 0.92.
        let utilW: CGFloat = 50 * s
        let guideW: CGFloat = 46 * s
        let utilH: CGFloat = 26 * s
        let utilGap: CGFloat = 8 * s
        let utilTotalW = utilW + utilGap + guideW + utilGap + utilW
        let utilHitPadX: CGFloat = 4 * s
        let utilHitPadY: CGFloat = 6 * s

        let centerClusterPos = clusterCenter(
            .centerCluster,
            marginX: utilTotalW * 0.5 + 4,
            marginTop: utilH * 0.5 + 6,
            marginBottom: utilH * 0.5 + 4
        )
        let backRect = CGRect(
            x: centerClusterPos.x - utilTotalW * 0.5,
            y: centerClusterPos.y - utilH * 0.5,
            width: utilW,
            height: utilH
        )
        let guideRect = CGRect(
            x: backRect.maxX + utilGap,
            y: centerClusterPos.y - utilH * 0.5,
            width: guideW,
            height: utilH
        )
        let startRect = CGRect(
            x: guideRect.maxX + utilGap,
            y: centerClusterPos.y - utilH * 0.5,
            width: utilW,
            height: utilH
        )
        self.centerButtons = [
            TouchCapsuleControl(
                label: "BACK",
                kind: .button(.back),
                visualRect: backRect,
                hitRect: backRect.insetBy(dx: -utilHitPadX, dy: -utilHitPadY)
            ),
            TouchCapsuleControl(
                label: "M360",
                kind: .button(.guide),
                visualRect: guideRect,
                hitRect: guideRect.insetBy(dx: -utilHitPadX, dy: -utilHitPadY),
                highlighted: true
            ),
            TouchCapsuleControl(
                label: "START",
                kind: .button(.start),
                visualRect: startRect,
                hitRect: startRect.insetBy(dx: -utilHitPadX, dy: -utilHitPadY)
            ),
        ]
    }

    /// Evaluates 8-way D-pad directions (with smooth diagonal thumb-roll) for a touch point.
    public func dpadButtons(for point: CGPoint) -> VirtualGamepadSnapshot.Buttons {
        let dx = point.x - dpadCenter.x
        let dy = point.y - dpadCenter.y
        let dist = hypot(dx, dy)
        let deadRadius = max(8 * scale, 6)
        guard dist >= deadRadius else { return [] }

        // sin(22.5°) ~= 0.3827 gives balanced 45-degree cardinal and diagonal sectors.
        let threshold = dist * 0.3827
        var buttons: VirtualGamepadSnapshot.Buttons = []
        if dx <= -threshold { buttons.insert(.dpadLeft) }
        if dx >= threshold { buttons.insert(.dpadRight) }
        if dy <= -threshold { buttons.insert(.dpadUp) }
        if dy >= threshold { buttons.insert(.dpadDown) }
        return buttons
    }

    public static func isPressed(_ kind: TouchCapsuleControl.Kind, in snap: VirtualGamepadSnapshot) -> Bool {
        switch kind {
        case .leftTrigger: return snap.leftTrigger > 0.5
        case .rightTrigger: return snap.rightTrigger > 0.5
        case .button(let btn): return snap.buttons.contains(btn)
        }
    }

    /// Bounding rects (padded 6 pt) of face buttons, capsules and the D-pad whose pressed state differs.
    /// Stick moves never change these, so they need no CoreGraphics redraw.
    public func changedStaticControlRects(
        from old: VirtualGamepadSnapshot,
        to new: VirtualGamepadSnapshot
    ) -> [CGRect] {
        let pad = 6 * scale
        var rects: [CGRect] = []
        for face in faceButtons where old.buttons.contains(face.button) != new.buttons.contains(face.button) {
            let r = face.visualRadius
            rects.append(CGRect(x: face.center.x - r, y: face.center.y - r, width: r * 2, height: r * 2).insetBy(dx: -pad, dy: -pad))
        }
        for capsule in allCapsules
        where Self.isPressed(capsule.kind, in: old) != Self.isPressed(capsule.kind, in: new) {
            rects.append(capsule.visualRect.insetBy(dx: -pad, dy: -pad))
        }
        let dpad: VirtualGamepadSnapshot.Buttons = [.dpadUp, .dpadDown, .dpadLeft, .dpadRight]
        if isVisible(TouchControlID.dpad), old.buttons.intersection(dpad) != new.buttons.intersection(dpad) {
            let wellR = dpadArmOffset + dpadArmSize * 0.62 + pad
            rects.append(CGRect(x: dpadCenter.x - wellR, y: dpadCenter.y - wellR, width: wellR * 2, height: wellR * 2))
        }
        return rects
    }

    /// Computes normalized stick output (+X right, +Y up) and clamped visual knob offset.
    public func evaluateStick(
        origin: CGPoint,
        current: CGPoint
    ) -> (x: Float, y: Float, knobOffset: CGVector) {
        let dx = current.x - origin.x
        let dy = current.y - origin.y
        let dist = hypot(dx, dy)
        let radius = max(stickThrowRadius, 1)

        guard dist > 0.0001 else {
            return (0, 0, .zero)
        }

        let clampedDist = min(dist, radius)
        let ux = dx / dist
        let uy = dy / dist
        let knobOffset = CGVector(dx: ux * clampedDist, dy: uy * clampedDist)

        let normMag = min(dist / radius, 1.0)
        guard normMag > deadzone else {
            return (0, 0, knobOffset)
        }
        let rescaled = (normMag - deadzone) / max(1.0 - deadzone, 0.0001)
        // Quadratic blend: ~35% finer aim near center; 0 -> 0, 1 -> 1, monotonic.
        let curved = 0.65 * rescaled + 0.35 * rescaled * rescaled
        let axisX = Float(min(max(ux * curved, -1.0), 1.0))
        // UIKit +Y is downward; Xbox 360 / rex_touch_input_set expects +Y upward.
        let axisY = Float(min(max(-uy * curved, -1.0), 1.0))
        return (axisX, axisY, knobOffset)
    }
}

/// Output of a single reducer event.
public struct TouchReducerUpdate: Equatable, Sendable {
    public let snapshot: VirtualGamepadSnapshot
    public let snapshotChanged: Bool
    public let visualChanged: Bool
    public let shouldTriggerHaptic: Bool

    public init(
        snapshot: VirtualGamepadSnapshot,
        snapshotChanged: Bool,
        visualChanged: Bool,
        shouldTriggerHaptic: Bool
    ) {
        self.snapshot = snapshot
        self.snapshotChanged = snapshotChanged
        self.visualChanged = visualChanged
        self.shouldTriggerHaptic = shouldTriggerHaptic
    }
}

/// Pure multi-touch state reducer tracking every simultaneous finger independently.
///
/// Recomputes `VirtualGamepadSnapshot` atomically from `activeTouches` on every begin, move,
/// end, and cancel event so interrupted touches can never leave buttons or axes stuck.
public struct MultiTouchGamepadReducer: Equatable, Sendable {
    public private(set) var activeTouches: [TouchID: ActiveTouchRole] = [:]
    public private(set) var snapshot: VirtualGamepadSnapshot = VirtualGamepadSnapshot()
    public private(set) var leftStickVisualOrigin: CGPoint?
    public private(set) var leftStickKnobOffset: CGVector = .zero
    public private(set) var rightStickVisualOrigin: CGPoint?
    public private(set) var rightStickKnobOffset: CGVector = .zero

    /// Motion-aim deflection added on top of the touch right stick (see `GyroAimProcessor`).
    public private(set) var gyroDeltaX: Float = 0
    public private(set) var gyroDeltaY: Float = 0

    private var lastLeftStickTapTime: TimeInterval?
    private var lastRightStickTapTime: TimeInterval?

    public init() {}

    /// Returns `true` when `point` lands on any interactive control hit zone (pass-through otherwise).
    public func containsControl(at point: CGPoint, geometry: MultiTouchGamepadGeometry) -> Bool {
        resolveHitRole(
            at: point,
            geometry: geometry,
            allowLeftStick: true,
            allowRightStick: true
        ) != nil
    }

    @discardableResult
    public mutating func touchBegan(
        id: TouchID,
        at point: CGPoint,
        timestamp: TimeInterval = 0,
        geometry: MultiTouchGamepadGeometry
    ) -> TouchReducerUpdate {
        let hasLeftStick = activeTouches.values.contains {
            if case .leftStick = $0 { return true }
            return false
        }
        let hasRightStick = activeTouches.values.contains {
            if case .rightStick = $0 { return true }
            return false
        }

        guard var role = resolveHitRole(
            at: point,
            geometry: geometry,
            allowLeftStick: !hasLeftStick,
            allowRightStick: !hasRightStick
        ) else {
            return TouchReducerUpdate(
                snapshot: snapshot,
                snapshotChanged: false,
                visualChanged: false,
                shouldTriggerHaptic: false
            )
        }

        if timestamp > 0 {
            switch role {
            case .leftStick(let origin, let current, _):
                if let prev = lastLeftStickTapTime, timestamp - prev <= MultiTouchGamepadGeometry.doubleTapWindow {
                    role = .leftStick(origin: origin, current: current, clickHeld: true)
                    lastLeftStickTapTime = nil
                } else {
                    lastLeftStickTapTime = timestamp
                }
            case .rightStick(let origin, let current, _):
                if let prev = lastRightStickTapTime, timestamp - prev <= MultiTouchGamepadGeometry.doubleTapWindow {
                    role = .rightStick(origin: origin, current: current, clickHeld: true)
                    lastRightStickTapTime = nil
                } else {
                    lastRightStickTapTime = timestamp
                }
            default:
                break
            }
        }

        activeTouches[id] = role
        return recompute(geometry: geometry, forceVisualChanged: true)
    }

    @discardableResult
    public mutating func touchMoved(
        id: TouchID,
        to point: CGPoint,
        geometry: MultiTouchGamepadGeometry
    ) -> TouchReducerUpdate {
        guard let existing = activeTouches[id] else {
            return TouchReducerUpdate(
                snapshot: snapshot,
                snapshotChanged: false,
                visualChanged: false,
                shouldTriggerHaptic: false
            )
        }

        switch existing {
        case .leftStick(let origin, _, let clickHeld):
            activeTouches[id] = .leftStick(origin: origin, current: point, clickHeld: clickHeld)
            return recompute(geometry: geometry, forceVisualChanged: true)
        case .rightStick(let origin, _, let clickHeld):
            activeTouches[id] = .rightStick(origin: origin, current: point, clickHeld: clickHeld)
            return recompute(geometry: geometry, forceVisualChanged: true)
        case .dpad:
            activeTouches[id] = .dpad(current: point)
            return recompute(geometry: geometry, forceVisualChanged: false)
        case .button, .leftTrigger, .rightTrigger:
            return TouchReducerUpdate(
                snapshot: snapshot,
                snapshotChanged: false,
                visualChanged: false,
                shouldTriggerHaptic: false
            )
        }
    }

    @discardableResult
    public mutating func touchEnded(
        id: TouchID,
        geometry: MultiTouchGamepadGeometry
    ) -> TouchReducerUpdate {
        guard activeTouches.removeValue(forKey: id) != nil else {
            return TouchReducerUpdate(
                snapshot: snapshot,
                snapshotChanged: false,
                visualChanged: false,
                shouldTriggerHaptic: false
            )
        }
        return recompute(geometry: geometry, forceVisualChanged: true)
    }

    @discardableResult
    public mutating func touchCancelled(
        id: TouchID,
        geometry: MultiTouchGamepadGeometry
    ) -> TouchReducerUpdate {
        touchEnded(id: id, geometry: geometry)
    }

    /// Sets the gyro right-stick delta; the snapshot adds it to any touch stick input and clamps.
    @discardableResult
    public mutating func setGyroDelta(
        rx: Float,
        ry: Float,
        geometry: MultiTouchGamepadGeometry
    ) -> TouchReducerUpdate {
        gyroDeltaX = rx.isFinite ? rx : 0
        gyroDeltaY = ry.isFinite ? ry : 0
        return recompute(geometry: geometry, forceVisualChanged: false)
    }

    @discardableResult
    public mutating func cancelAll(geometry: MultiTouchGamepadGeometry) -> TouchReducerUpdate {
        let hadTouches = !activeTouches.isEmpty
        activeTouches.removeAll()
        gyroDeltaX = 0
        gyroDeltaY = 0
        lastLeftStickTapTime = nil
        lastRightStickTapTime = nil
        return recompute(geometry: geometry, forceVisualChanged: hadTouches)
    }

    private func resolveHitRole(
        at point: CGPoint,
        geometry: MultiTouchGamepadGeometry,
        allowLeftStick: Bool,
        allowRightStick: Bool
    ) -> ActiveTouchRole? {
        // 1. Face buttons: pick nearest button whose hit circle contains the point.
        var bestFace: (button: VirtualGamepadSnapshot.Buttons, dist: CGFloat)?
        for face in geometry.faceButtons {
            let d = hypot(point.x - face.center.x, point.y - face.center.y)
            if d <= face.hitRadius {
                if let current = bestFace {
                    if d < current.dist {
                        bestFace = (face.button, d)
                    }
                } else {
                    bestFace = (face.button, d)
                }
            }
        }
        if let bestFace {
            return .button(bestFace.button)
        }

        // 2. Triggers, shoulders, and lower-center utility pills.
        for capsule in geometry.allCapsules where capsule.hitRect.contains(point) {
            switch capsule.kind {
            case .leftTrigger: return .leftTrigger
            case .rightTrigger: return .rightTrigger
            case .button(let btn): return .button(btn)
            }
        }

        // 3. D-pad capture zone (supports thumb-roll & diagonals).
        if geometry.isVisible(TouchControlID.dpad),
           hypot(point.x - geometry.dpadCenter.x, point.y - geometry.dpadCenter.y) <= geometry.dpadCaptureRadius {
            return .dpad(current: point)
        }

        // 4. Left thumbstick capture zone.
        if allowLeftStick, geometry.isVisible(TouchControlID.leftStick),
           hypot(point.x - geometry.leftStickCenter.x, point.y - geometry.leftStickCenter.y) <= geometry.stickCaptureRadius {
            let origin = geometry.thumbstickMode == .floating ? point : geometry.leftStickCenter
            return .leftStick(origin: origin, current: point, clickHeld: false)
        }

        // 5. Right thumbstick capture zone.
        if allowRightStick, geometry.isVisible(TouchControlID.rightStick),
           hypot(point.x - geometry.rightStickCenter.x, point.y - geometry.rightStickCenter.y) <= geometry.stickCaptureRadius {
            let origin = geometry.thumbstickMode == .floating ? point : geometry.rightStickCenter
            return .rightStick(origin: origin, current: point, clickHeld: false)
        }

        return nil
    }

    private mutating func recompute(
        geometry: MultiTouchGamepadGeometry,
        forceVisualChanged: Bool
    ) -> TouchReducerUpdate {
        let previousSnapshot = snapshot
        let prevLeftOrigin = leftStickVisualOrigin
        let prevLeftKnob = leftStickKnobOffset
        let prevRightOrigin = rightStickVisualOrigin
        let prevRightKnob = rightStickKnobOffset

        var next = VirtualGamepadSnapshot()
        var nextLeftOrigin: CGPoint?
        var nextLeftKnob: CGVector = .zero
        var nextRightOrigin: CGPoint?
        var nextRightKnob: CGVector = .zero

        for role in activeTouches.values {
            switch role {
            case .leftStick(let origin, let current, let clickHeld):
                let evaluated = geometry.evaluateStick(origin: origin, current: current)
                next.leftX = evaluated.x
                next.leftY = evaluated.y
                nextLeftOrigin = origin
                nextLeftKnob = evaluated.knobOffset
                if clickHeld {
                    next.buttons.insert(.leftThumb)
                }
            case .rightStick(let origin, let current, let clickHeld):
                let evaluated = geometry.evaluateStick(origin: origin, current: current)
                next.rightX = evaluated.x
                next.rightY = evaluated.y
                nextRightOrigin = origin
                nextRightKnob = evaluated.knobOffset
                if clickHeld {
                    next.buttons.insert(.rightThumb)
                }
            case .dpad(let current):
                next.buttons.formUnion(geometry.dpadButtons(for: current))
            case .button(let btn):
                next.buttons.insert(btn)
            case .leftTrigger:
                next.leftTrigger = 1.0
            case .rightTrigger:
                next.rightTrigger = 1.0
            }
        }

        next.rightX = min(max(next.rightX + gyroDeltaX, -1), 1)
        next.rightY = min(max(next.rightY + gyroDeltaY, -1), 1)

        snapshot = next
        leftStickVisualOrigin = nextLeftOrigin
        leftStickKnobOffset = nextLeftKnob
        rightStickVisualOrigin = nextRightOrigin
        rightStickKnobOffset = nextRightKnob

        let snapshotChanged = next != previousSnapshot
        let newlyPressedButtons = next.buttons.subtracting(previousSnapshot.buttons)
        let freshLeftTrigger = next.leftTrigger > 0.5 && previousSnapshot.leftTrigger <= 0.5
        let freshRightTrigger = next.rightTrigger > 0.5 && previousSnapshot.rightTrigger <= 0.5
        let shouldTriggerHaptic = !newlyPressedButtons.isEmpty || freshLeftTrigger || freshRightTrigger

        let visualChanged = forceVisualChanged
            || snapshotChanged
            || nextLeftOrigin != prevLeftOrigin
            || nextLeftKnob != prevLeftKnob
            || nextRightOrigin != prevRightOrigin
            || nextRightKnob != prevRightKnob

        return TouchReducerUpdate(
            snapshot: next,
            snapshotChanged: snapshotChanged,
            visualChanged: visualChanged,
            shouldTriggerHaptic: shouldTriggerHaptic
        )
    }
}
