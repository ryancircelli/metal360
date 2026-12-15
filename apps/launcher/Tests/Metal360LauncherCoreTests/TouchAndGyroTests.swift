// SPDX-License-Identifier: 0BSD

import CoreGraphics
import Foundation
import Metal360LauncherCore
import XCTest

final class TouchAndGyroTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "TouchAndGyroTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private let canvas = CGSize(width: 874, height: 402)

    // MARK: - Layout profile & presets

    func testProfileClampsScaleOpacityAndSensitivity() {
        var p = TouchLayoutProfile(scale: 9, opacity: 0, gyroSensitivity: 0)
        XCTAssertEqual(p.scale, 1.5)
        XCTAssertEqual(p.opacity, 0.15)
        XCTAssertEqual(p.gyroSensitivity, 0.2)
        p.scale = 0.1
        p.opacity = 2
        p.gyroSensitivity = 10
        XCTAssertEqual(p.scale, 0.6)
        XCTAssertEqual(p.opacity, 1.0)
        XCTAssertEqual(p.gyroSensitivity, 3.0)
        XCTAssertEqual(TouchControlPlacement(x: -1, y: 4), TouchControlPlacement(x: 0, y: 1))
    }

    func testPresetsHideExpectedControls() {
        let standard = TouchLayoutProfile.preset(.standardXbox)
        XCTAssertTrue(standard.hiddenControls.isEmpty)
        XCTAssertTrue(TouchControlCluster.allCases.allSatisfy { standard.isClusterVisible($0) })

        let arcade = TouchLayoutProfile.preset(.arcadeOneHanded)
        XCTAssertEqual(arcade.preset, .arcadeOneHanded)
        XCTAssertFalse(arcade.isClusterVisible(.dpad))
        XCTAssertFalse(arcade.isClusterVisible(.rightStick))
        XCTAssertTrue(arcade.isClusterVisible(.leftStick))
        XCTAssertGreaterThan(arcade.scale, 1.0)
        let arcadeGeom = arcade.geometry(canvasSize: canvas)
        XCTAssertEqual(Set(arcadeGeom.faceButtons.map(\.label)), ["A", "B"])
        // One-handed: the left stick moves to the right half of the screen (beyond the ±0.25 legacy offset range).
        XCTAssertGreaterThan(arcadeGeom.leftStickCenter.x, canvas.width * 0.7)
        XCTAssertEqual(Set(arcadeGeom.allCapsules.map(\.label)), ["LB", "RB", "M360", "START"])

        let minimal = TouchLayoutProfile.preset(.minimal)
        let minimalGeom = MultiTouchGamepadGeometry(canvasSize: canvas, hiddenControls: minimal.hiddenControls)
        XCTAssertEqual(Set(minimalGeom.faceButtons.map(\.label)), ["A", "B"])
        XCTAssertEqual(Set(minimalGeom.allCapsules.map(\.label)), ["LB", "RB"])
        XCTAssertFalse(minimal.isClusterVisible(.centerCluster))
        XCTAssertTrue(minimal.isClusterVisible(.leftStick) && minimal.isClusterVisible(.rightStick))
    }

    func testApplyPresetKeepsGyroAndAutoHide() {
        var p = TouchLayoutProfile(autoHideWhenControllerConnected: false, gyroMode: .whileAiming, gyroSensitivity: 2, gyroInvertY: true)
        p.apply(preset: .minimal)
        XCTAssertEqual(p.preset, .minimal)
        XCTAssertFalse(p.autoHideWhenControllerConnected)
        XCTAssertEqual(p.gyroMode, .whileAiming)
        XCTAssertEqual(p.gyroSensitivity, 2)
        XCTAssertTrue(p.gyroInvertY)
        p.apply(preset: .standardXbox)
        XCTAssertTrue(p.hiddenControls.isEmpty)
        XCTAssertTrue(p.placements.isEmpty)
    }

    func testPlacementDrivesGeometryAndLegacySeed() {
        var p = TouchLayoutProfile()
        p.setPlacement(TouchControlPlacement(x: 0.5, y: 0.5), for: .faceButtons)
        p.scale = 1.4
        let layout = p.applied(to: TouchPadLayout(thumbstickMode: .fixed))
        XCTAssertEqual(layout.thumbstickMode, .fixed)
        XCTAssertEqual(layout.controlScale, 1.4)
        let geom = p.geometry(canvasSize: canvas)
        XCTAssertEqual(geom.faceClusterCenter.x, canvas.width * 0.5, accuracy: 0.5)
        XCTAssertEqual(geom.faceClusterCenter.y, canvas.height * 0.5, accuracy: 0.5)

        var legacy = TouchPadLayout(controlScale: 1.2)
        legacy.setOffset(NormalizedOffset(x: -0.1, y: 0.05), for: .dpad)
        let seeded = TouchLayoutProfile(legacy: legacy)
        XCTAssertEqual(seeded.placement(for: .dpad).x, 0.13 - 0.1, accuracy: 1e-9)
        XCTAssertEqual(seeded.placement(for: .dpad).y, 0.80 + 0.05, accuracy: 1e-9)
        XCTAssertEqual(seeded.placement(for: .leftStick).x, 0.085, accuracy: 1e-9)
        XCTAssertEqual(seeded.scale, 1.2)
    }

    // MARK: - Persistence

    func testStorePerTitleOverrideFallsBackToGlobalThenFallback() {
        let store = TouchLayoutStore(defaults: defaults)
        let fallback = TouchLayoutProfile(opacity: 0.3)
        XCTAssertEqual(store.load(titleKey: "415608C3", fallback: fallback), fallback)

        let global = TouchLayoutProfile.preset(.minimal)
        store.save(global)
        XCTAssertEqual(store.load(titleKey: "415608C3", fallback: fallback), global)
        XCTAssertEqual(store.load(fallback: fallback), global)

        var peggle = TouchLayoutProfile.preset(.arcadeOneHanded)
        peggle.gyroMode = .alwaysOn
        store.save(peggle, titleKey: "58410954")
        XCTAssertTrue(store.hasOverride(titleKey: "58410954"))
        XCTAssertEqual(store.load(titleKey: "58410954"), peggle)
        XCTAssertEqual(store.load(titleKey: "415608C3"), global)

        store.removeOverride(titleKey: "58410954")
        XCTAssertFalse(store.hasOverride(titleKey: "58410954"))
        XCTAssertEqual(store.load(titleKey: "58410954"), global)

        store.removeGlobal()
        XCTAssertEqual(store.load(fallback: fallback), fallback)
    }

    // MARK: - Auto-hide

    func testAutoHideStateMachine() {
        var state = TouchOverlayAutoHideState()
        XCTAssertFalse(state.isHidden)
        XCTAssertEqual(state.overlayOpacity(base: 0.62), 0.62)

        state.controllersChanged(count: 1)
        XCTAssertTrue(state.isHidden)
        XCTAssertFalse(state.allowsHitTesting)
        XCTAssertEqual(state.overlayOpacity(base: 0.62), 0)

        state.controllersChanged(count: 2)
        state.controllersChanged(count: 1)
        XCTAssertTrue(state.isHidden)

        state.autoHideEnabled = false
        XCTAssertFalse(state.isHidden)
        XCTAssertTrue(state.allowsHitTesting)

        state.autoHideEnabled = true
        state.controllersChanged(count: 0)
        XCTAssertFalse(state.isHidden)
        state.controllersChanged(count: -3)
        XCTAssertEqual(state.physicalControllerCount, 0)
    }

    // MARK: - Hidden controls in the reducer

    func testHiddenDpadAndRightStickDoNotCaptureTouches() {
        let hidden: Set<String> = [TouchControlID.dpad, TouchControlID.rightStick, "X"]
        let geom = MultiTouchGamepadGeometry(canvasSize: canvas, hiddenControls: hidden)
        var reducer = MultiTouchGamepadReducer()
        XCTAssertFalse(reducer.containsControl(at: geom.dpadCenter, geometry: geom))
        XCTAssertFalse(reducer.containsControl(at: geom.rightStickCenter, geometry: geom))
        XCTAssertTrue(reducer.containsControl(at: geom.leftStickCenter, geometry: geom))
        reducer.touchBegan(id: TouchID(1), at: geom.dpadCenter, geometry: geom)
        XCTAssertTrue(reducer.activeTouches.isEmpty)
    }

    // MARK: - Gyro math

    func testGyroOffModeAndDeadzone() {
        let off = GyroAimProcessor(mode: .off)
        XCTAssertTrue(off.stickDelta(pitchRate: 3, yawRate: 3, dt: 1 / 60, leftTrigger: 1) == (0, 0))

        let on = GyroAimProcessor(mode: .alwaysOn, deadzone: 0.05)
        XCTAssertTrue(on.stickDelta(pitchRate: 0.04, yawRate: -0.049, dt: 1 / 60, leftTrigger: 0) == (0, 0))
        let d = on.stickDelta(pitchRate: 0, yawRate: 0.45, dt: 1 / 60, leftTrigger: 0)
        XCTAssertEqual(d.rx, Float((0.45 - 0.05) / GyroAimProcessor.fullDeflectionRate), accuracy: 1e-6)
        XCTAssertEqual(d.ry, 0)
    }

    func testGyroWhileAimingRequiresLeftTrigger() {
        let p = GyroAimProcessor(mode: .whileAiming)
        XCTAssertTrue(p.stickDelta(pitchRate: 1, yawRate: 1, dt: 1 / 60, leftTrigger: 0) == (0, 0))
        XCTAssertTrue(p.stickDelta(pitchRate: 1, yawRate: 1, dt: 1 / 60, leftTrigger: 0.4) == (0, 0))
        let held = p.stickDelta(pitchRate: 1, yawRate: 1, dt: 1 / 60, leftTrigger: 1)
        XCTAssertGreaterThan(held.rx, 0)
        XCTAssertGreaterThan(held.ry, 0)
    }

    func testGyroSensitivityScalingAndInvertY() {
        let base = GyroAimProcessor(mode: .alwaysOn, sensitivity: 1, deadzone: 0)
        let fast = GyroAimProcessor(mode: .alwaysOn, sensitivity: 2, deadzone: 0)
        let a = base.stickDelta(pitchRate: 0.3, yawRate: -0.2, dt: 1 / 60, leftTrigger: 0)
        let b = fast.stickDelta(pitchRate: 0.3, yawRate: -0.2, dt: 1 / 60, leftTrigger: 0)
        XCTAssertEqual(b.rx, a.rx * 2, accuracy: 1e-6)
        XCTAssertEqual(b.ry, a.ry * 2, accuracy: 1e-6)
        XCTAssertLessThan(a.rx, 0)

        let inverted = GyroAimProcessor(mode: .alwaysOn, sensitivity: 1, invertY: true, deadzone: 0)
        let c = inverted.stickDelta(pitchRate: 0.3, yawRate: -0.2, dt: 1 / 60, leftTrigger: 0)
        XCTAssertEqual(c.ry, -a.ry, accuracy: 1e-6)
        XCTAssertEqual(c.rx, a.rx, accuracy: 1e-6)

        XCTAssertEqual(GyroAimProcessor(sensitivity: 99).sensitivity, 3.0)
        XCTAssertEqual(GyroAimProcessor(sensitivity: 0).sensitivity, 0.2)
    }

    func testGyroClampsAndRejectsBadSamples() {
        let p = GyroAimProcessor(mode: .alwaysOn, sensitivity: 3)
        let big = p.stickDelta(pitchRate: -50, yawRate: 50, dt: 1 / 60, leftTrigger: 0)
        XCTAssertEqual(big.rx, 1)
        XCTAssertEqual(big.ry, -1)
        XCTAssertTrue(p.stickDelta(pitchRate: 1, yawRate: 1, dt: 0, leftTrigger: 0) == (0, 0))
        XCTAssertTrue(p.stickDelta(pitchRate: 1, yawRate: 1, dt: 2, leftTrigger: 0) == (0, 0))
        XCTAssertTrue(p.stickDelta(pitchRate: .nan, yawRate: .infinity, dt: 1 / 60, leftTrigger: 0) == (0, 0))
    }

    func testReducerAddsGyroToRightStickAndClamps() {
        let geom = MultiTouchGamepadGeometry(canvasSize: canvas, layout: TouchPadLayout(thumbstickMode: .fixed))
        var reducer = MultiTouchGamepadReducer()

        let update = reducer.setGyroDelta(rx: 0.25, ry: -0.5, geometry: geom)
        XCTAssertTrue(update.snapshotChanged)
        XCTAssertEqual(reducer.snapshot.rightX, 0.25)
        XCTAssertEqual(reducer.snapshot.rightY, -0.5)

        // Full-right touch deflection plus positive gyro clamps to 1.
        let c = geom.rightStickCenter
        reducer.touchBegan(id: TouchID(7), at: c, geometry: geom)
        reducer.touchMoved(id: TouchID(7), to: CGPoint(x: c.x + geom.stickThrowRadius * 2, y: c.y), geometry: geom)
        XCTAssertEqual(reducer.snapshot.rightX, 1)
        XCTAssertEqual(reducer.snapshot.rightY, -0.5, accuracy: 1e-6)

        reducer.touchEnded(id: TouchID(7), geometry: geom)
        XCTAssertEqual(reducer.snapshot.rightX, 0.25)

        reducer.cancelAll(geometry: geom)
        XCTAssertEqual(reducer.snapshot, VirtualGamepadSnapshot())
        XCTAssertEqual(reducer.gyroDeltaX, 0)
    }

    // MARK: - Smooth stick curve

    private func stickGeometry() -> MultiTouchGamepadGeometry {
        MultiTouchGamepadGeometry(
            canvasSize: CGSize(width: 874, height: 402),
            safeInsets: TouchEdgeInsets(top: 0, left: 59, bottom: 21, right: 59),
            layout: TouchPadLayout(thumbstickMode: .fixed)
        )
    }

    func testStickCurveEndpointsMonotonicAndFinerNearCenter() {
        let g = stickGeometry()
        let origin = g.leftStickCenter
        func mag(_ frac: CGFloat) -> Float {
            g.evaluateStick(origin: origin, current: CGPoint(x: origin.x + g.stickThrowRadius * frac, y: origin.y)).x
        }
        XCTAssertEqual(mag(g.deadzone * 0.5), 0)
        XCTAssertEqual(mag(1), 1, accuracy: 0.0001)
        XCTAssertEqual(mag(3), 1, accuracy: 0.0001)
        var prev: Float = 0
        for i in 1...100 {
            let v = mag(CGFloat(i) / 100)
            XCTAssertGreaterThanOrEqual(v, prev)
            prev = v
        }
        let r = (0.5 - g.deadzone) / (1 - g.deadzone)
        XCTAssertEqual(CGFloat(mag(0.5)), 0.65 * r + 0.35 * r * r, accuracy: 0.0001)
        XCTAssertLessThan(mag(0.5), Float(r))
    }

    func testStickDirectionStaysRadial() {
        let g = stickGeometry()
        let o = g.leftStickCenter
        let e = g.evaluateStick(origin: o, current: CGPoint(x: o.x + 20, y: o.y - 20))
        XCTAssertEqual(e.x, e.y, accuracy: 0.0001)
        XCTAssertGreaterThan(e.x, 0)
    }

    func testStickDragNeedsNoStaticControlRedrawAndHapticsOnlyOnPress() {
        let g = stickGeometry()
        var reducer = MultiTouchGamepadReducer()
        let id = TouchID(1)
        _ = reducer.touchBegan(id: id, at: g.leftStickCenter, timestamp: 1, geometry: g)
        var prev = reducer.snapshot
        for i in 1...20 {
            let u = reducer.touchMoved(
                id: id, to: CGPoint(x: g.leftStickCenter.x + CGFloat(i), y: g.leftStickCenter.y), geometry: g)
            XCTAssertFalse(u.shouldTriggerHaptic)
            XCTAssertTrue(g.changedStaticControlRects(from: prev, to: u.snapshot).isEmpty)
            prev = u.snapshot
        }
        var pressed = prev
        pressed.buttons.insert(.a)
        XCTAssertEqual(g.changedStaticControlRects(from: prev, to: pressed).count, 1)
    }
}
