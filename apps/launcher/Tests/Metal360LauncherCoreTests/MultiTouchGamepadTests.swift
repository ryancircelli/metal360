// SPDX-License-Identifier: 0BSD

import CoreGraphics
import Foundation
import Metal360LauncherCore
import XCTest

final class MultiTouchGamepadTests: XCTestCase {
    private let iPhone16ProLandscape = CGSize(width: 874, height: 402)
    private let iPhone16ProSafeInsets = TouchEdgeInsets(top: 0, left: 59, bottom: 21, right: 59)

    private func makeGeometry(
        mode: TouchStickMode = .floating,
        scale: Double = 1.0
    ) -> MultiTouchGamepadGeometry {
        let layout = TouchPadLayout(controlScale: scale, thumbstickMode: mode)
        return MultiTouchGamepadGeometry(
            canvasSize: iPhone16ProLandscape,
            safeInsets: iPhone16ProSafeInsets,
            layout: layout
        )
    }

    func testSimultaneousLeftStickRightTriggerAndXButton() {
        let geom = makeGeometry(mode: .floating)
        var reducer = MultiTouchGamepadReducer()

        let stickTouch = TouchID(1)
        let rtTouch = TouchID(2)
        let xTouch = TouchID(3)

        // Finger 1 anchors Left Stick and steers full right + slight up
        let stickOrigin = geom.leftStickCenter
        let u1 = reducer.touchBegan(id: stickTouch, at: stickOrigin, timestamp: 1.0, geometry: geom)
        XCTAssertFalse(u1.shouldTriggerHaptic)

        let steerPoint = CGPoint(x: stickOrigin.x + geom.stickThrowRadius, y: stickOrigin.y)
        let u2 = reducer.touchMoved(id: stickTouch, to: steerPoint, geometry: geom)
        XCTAssertTrue(u2.snapshotChanged)
        XCTAssertEqual(reducer.snapshot.leftX, 1.0, accuracy: 0.001)
        XCTAssertEqual(reducer.snapshot.leftY, 0.0, accuracy: 0.001)

        // Finger 2 presses RT (gas) while Finger 1 stays held
        let rtPoint = CGPoint(x: geom.rightTrigger.visualRect.midX, y: geom.rightTrigger.visualRect.midY)
        let u3 = reducer.touchBegan(id: rtTouch, at: rtPoint, timestamp: 1.1, geometry: geom)
        XCTAssertTrue(u3.snapshotChanged)
        XCTAssertTrue(u3.shouldTriggerHaptic)
        XCTAssertEqual(reducer.snapshot.leftX, 1.0, accuracy: 0.001)
        XCTAssertEqual(reducer.snapshot.rightTrigger, 1.0, accuracy: 0.001)

        // Finger 3 presses X (NOS) while Finger 1 & Finger 2 stay held
        let xButton = geom.faceButtons.first { $0.button == .x }!
        let u4 = reducer.touchBegan(id: xTouch, at: xButton.center, timestamp: 1.2, geometry: geom)
        XCTAssertTrue(u4.snapshotChanged)
        XCTAssertTrue(u4.shouldTriggerHaptic)
        XCTAssertEqual(reducer.snapshot.leftX, 1.0, accuracy: 0.001)
        XCTAssertEqual(reducer.snapshot.rightTrigger, 1.0, accuracy: 0.001)
        XCTAssertTrue(reducer.snapshot.buttons.contains(.x))

        // Releasing X keeps Left Stick and RT active
        _ = reducer.touchEnded(id: xTouch, geometry: geom)
        XCTAssertFalse(reducer.snapshot.buttons.contains(.x))
        XCTAssertEqual(reducer.snapshot.rightTrigger, 1.0, accuracy: 0.001)
        XCTAssertEqual(reducer.snapshot.leftX, 1.0, accuracy: 0.001)

        // Releasing RT keeps Left Stick active
        _ = reducer.touchEnded(id: rtTouch, geometry: geom)
        XCTAssertEqual(reducer.snapshot.rightTrigger, 0.0, accuracy: 0.001)
        XCTAssertEqual(reducer.snapshot.leftX, 1.0, accuracy: 0.001)

        // Releasing Left Stick returns completely neutral
        _ = reducer.touchEnded(id: stickTouch, geometry: geom)
        XCTAssertEqual(reducer.snapshot, VirtualGamepadSnapshot())
    }

    func testThumbstickPolarityDeadzoneAndFixedMode() {
        let geom = makeGeometry(mode: .fixed)
        var reducer = MultiTouchGamepadReducer()
        let stick = TouchID(10)

        // Inside deadzone (0.04 < 0.08) -> outputs (0, 0)
        let tinyPoint = CGPoint(
            x: geom.leftStickCenter.x + geom.stickThrowRadius * 0.04,
            y: geom.leftStickCenter.y
        )
        _ = reducer.touchBegan(id: stick, at: tinyPoint, timestamp: 2.0, geometry: geom)
        XCTAssertEqual(reducer.snapshot.leftX, 0.0, accuracy: 0.0001)
        XCTAssertEqual(reducer.snapshot.leftY, 0.0, accuracy: 0.0001)

        // Dragging UP on screen (negative UIKit Y) -> +1.0 Y (Xbox 360 +Y up)
        let upPoint = CGPoint(x: geom.leftStickCenter.x, y: geom.leftStickCenter.y - geom.stickThrowRadius * 1.5)
        _ = reducer.touchMoved(id: stick, to: upPoint, geometry: geom)
        XCTAssertEqual(reducer.snapshot.leftX, 0.0, accuracy: 0.001)
        XCTAssertEqual(reducer.snapshot.leftY, 1.0, accuracy: 0.001)

        // Dragging DOWN on screen (positive UIKit Y) -> -1.0 Y
        let downPoint = CGPoint(x: geom.leftStickCenter.x, y: geom.leftStickCenter.y + geom.stickThrowRadius * 2.0)
        _ = reducer.touchMoved(id: stick, to: downPoint, geometry: geom)
        XCTAssertEqual(reducer.snapshot.leftX, 0.0, accuracy: 0.001)
        XCTAssertEqual(reducer.snapshot.leftY, -1.0, accuracy: 0.001)
    }

    func testDoubleTapStickEngagesL3AndReleasesCleanly() {
        let geom = makeGeometry(mode: .floating)
        var reducer = MultiTouchGamepadReducer()

        let firstTap = TouchID(20)
        let secondTap = TouchID(21)

        _ = reducer.touchBegan(id: firstTap, at: geom.leftStickCenter, timestamp: 10.0, geometry: geom)
        XCTAssertFalse(reducer.snapshot.buttons.contains(.leftThumb))
        _ = reducer.touchEnded(id: firstTap, geometry: geom)

        // Second tap within doubleTapWindow (0.15s <= 0.28s) holds L3
        let u2 = reducer.touchBegan(id: secondTap, at: geom.leftStickCenter, timestamp: 10.15, geometry: geom)
        XCTAssertTrue(u2.shouldTriggerHaptic)
        XCTAssertTrue(reducer.snapshot.buttons.contains(.leftThumb))

        _ = reducer.touchEnded(id: secondTap, geometry: geom)
        XCTAssertFalse(reducer.snapshot.buttons.contains(.leftThumb))
    }

    func testDPadEightWayThumbRoll() {
        let geom = makeGeometry()
        var reducer = MultiTouchGamepadReducer()
        let dpadTouch = TouchID(30)
        let c = geom.dpadCenter
        let r = geom.dpadArmOffset

        // Start on Up
        let u1 = reducer.touchBegan(id: dpadTouch, at: CGPoint(x: c.x, y: c.y - r), timestamp: 3.0, geometry: geom)
        XCTAssertTrue(u1.shouldTriggerHaptic)
        XCTAssertEqual(reducer.snapshot.buttons, [.dpadUp])

        // Roll to Up-Right diagonal
        let u2 = reducer.touchMoved(id: dpadTouch, to: CGPoint(x: c.x + r, y: c.y - r), geometry: geom)
        XCTAssertTrue(u2.shouldTriggerHaptic)
        XCTAssertEqual(reducer.snapshot.buttons, [.dpadUp, .dpadRight])

        // Roll to pure Right
        let u3 = reducer.touchMoved(id: dpadTouch, to: CGPoint(x: c.x + r, y: c.y), geometry: geom)
        XCTAssertFalse(u3.shouldTriggerHaptic)
        XCTAssertEqual(reducer.snapshot.buttons, [.dpadRight])

        // Roll to Down-Left diagonal
        _ = reducer.touchMoved(id: dpadTouch, to: CGPoint(x: c.x - r, y: c.y + r), geometry: geom)
        XCTAssertEqual(reducer.snapshot.buttons, [.dpadDown, .dpadLeft])

        // Release clears all D-pad directions
        _ = reducer.touchEnded(id: dpadTouch, geometry: geom)
        XCTAssertTrue(reducer.snapshot.buttons.isEmpty)
    }

    func testTouchesCancelledAndCancelAllLeaveZeroStuckInputs() {
        let geom = makeGeometry()
        var reducer = MultiTouchGamepadReducer()

        let tStick = TouchID(100)
        let tRT = TouchID(101)
        let tA = TouchID(102)

        _ = reducer.touchBegan(id: tStick, at: geom.leftStickCenter, timestamp: 1.0, geometry: geom)
        _ = reducer.touchMoved(id: tStick, to: CGPoint(x: geom.leftStickCenter.x - 40, y: geom.leftStickCenter.y - 40), geometry: geom)
        _ = reducer.touchBegan(id: tRT, at: CGPoint(x: geom.rightTrigger.visualRect.midX, y: geom.rightTrigger.visualRect.midY), timestamp: 1.0, geometry: geom)
        let aBtn = geom.faceButtons.first { $0.button == .a }!
        _ = reducer.touchBegan(id: tA, at: aBtn.center, timestamp: 1.0, geometry: geom)

        XCTAssertNotEqual(reducer.snapshot, VirtualGamepadSnapshot())

        // Cancel individual touch (e.g. edge gesture interrupted RT)
        _ = reducer.touchCancelled(id: tRT, geometry: geom)
        XCTAssertEqual(reducer.snapshot.rightTrigger, 0.0)
        XCTAssertTrue(reducer.snapshot.buttons.contains(.a))

        // Cancel remaining via cancelAll (e.g. Control Center / app resign active)
        _ = reducer.cancelAll(geometry: geom)
        XCTAssertEqual(reducer.snapshot, VirtualGamepadSnapshot())
        XCTAssertTrue(reducer.activeTouches.isEmpty)
        XCTAssertNil(reducer.leftStickVisualOrigin)
        XCTAssertEqual(reducer.leftStickKnobOffset, .zero)
    }

    func testHitTestPassThroughAndHudClearance() {
        let geom = makeGeometry()
        let reducer = MultiTouchGamepadReducer()

        // Empty center of gameplay screen passes through
        let screenCenter = CGPoint(x: iPhone16ProLandscape.width * 0.5, y: iPhone16ProLandscape.height * 0.45)
        XCTAssertFalse(reducer.containsControl(at: screenCenter, geometry: geom))

        // Top-right HUD corner handle (trailing 10pt, top 6pt, 28x28) MUST pass through!
        let hudCornerHandle = CGPoint(x: iPhone16ProLandscape.width - 24, y: 20)
        XCTAssertFalse(reducer.containsControl(at: hudCornerHandle, geometry: geom))

        // RB/RT must sit cleanly below top HUD bar (y >= 44pt)
        XCTAssertGreaterThanOrEqual(geom.rightTrigger.hitRect.minY, 44.0)
        XCTAssertGreaterThanOrEqual(geom.rightShoulder.hitRect.minY, 44.0)

        // BACK / M360 / START sit compactly along the very bottom edge (baseY ≈ 0.92), clear of top HUD & rearview mirror
        for util in geom.centerButtons {
            XCTAssertGreaterThan(util.visualRect.midY, iPhone16ProLandscape.height * 0.85)
            XCTAssertLessThanOrEqual(util.visualRect.maxY, geom.safeRect.maxY)
        }

        // Wing-mounted edge clearance: left wing sits near far-left edge (~12pt), right wing near far-right edge
        XCTAssertGreaterThanOrEqual(geom.leftTrigger.visualRect.minX, 10.0)
        XCTAssertLessThanOrEqual(geom.leftTrigger.visualRect.minX, 40.0)
        XCTAssertGreaterThanOrEqual(geom.rightTrigger.visualRect.maxX, iPhone16ProLandscape.width - 40.0)
        XCTAssertLessThanOrEqual(geom.rightTrigger.visualRect.maxX, iPhone16ProLandscape.width - 10.0)

        // Face buttons meet Apple's >= 44pt visual target size
        for face in geom.faceButtons {
            XCTAssertGreaterThanOrEqual(face.visualRadius * 2, 44.0)
            XCTAssertTrue(reducer.containsControl(at: face.center, geometry: geom))
        }
    }

    func testWingMountedGeometryKeepsCenter16x9ViewportUnobstructed() {
        let geom = makeGeometry()
        let reducer = MultiTouchGamepadReducer()

        // Left wing (LT/LB, Left Stick, D-Pad) anchored at far left (baseX ≈ 0.08–0.13)
        XCTAssertLessThan(geom.leftStickCenter.x, 120.0)
        XCTAssertLessThan(geom.dpadCenter.x, 145.0)
        XCTAssertLessThan(geom.leftShoulder.visualRect.maxX, 170.0)

        // Right wing (RB/RT, ABXY, Right Stick) anchored at far right (baseX ≈ 0.87–0.92)
        XCTAssertGreaterThan(geom.faceClusterCenter.x, 750.0)
        XCTAssertGreaterThan(geom.rightStickCenter.x, 725.0)
        XCTAssertGreaterThan(geom.rightShoulder.visualRect.minX, 704.0)

        // Wide unobstructed 16:9 center gameplay band passes through completely
        for x in stride(from: 220.0, through: 650.0, by: 40.0) {
            for y in stride(from: 60.0, through: 300.0, by: 60.0) {
                XCTAssertFalse(
                    reducer.containsControl(at: CGPoint(x: x, y: y), geometry: geom),
                    "Center viewport point (\(x), \(y)) should remain unobstructed"
                )
            }
        }
    }
}
