// SPDX-License-Identifier: 0BSD

import CoreGraphics
import Metal360LauncherCore
import XCTest

final class ControllerSlotAssignerTests: XCTestCase {
    private func connected(_ a: ControllerSlotAssigner) -> [String?] {
        a.slots.map { $0.isConnected ? $0.controllerID : nil }
    }

    func testOneToFourControllersFillSlotsInOrder() {
        var a = ControllerSlotAssigner()
        XCTAssertEqual(a.connectedPhysicalCount, 0)
        for (i, id) in ["a", "b", "c", "d"].enumerated() {
            XCTAssertEqual(a.connect(id: id, name: "Pad \(id)", kind: .xbox, batteryLevel: 0.5), i)
            XCTAssertEqual(a.connectedPhysicalCount, i + 1)
        }
        XCTAssertEqual(connected(a), ["a", "b", "c", "d"])
        XCTAssertEqual(a.slots.map(\.label), ["P1", "P2", "P3", "P4"])
        XCTAssertEqual(a.slots[2].batteryLevel, 0.5)
    }

    func testDisconnectKeepsSlotAndReconnectReturnsToIt() {
        var a = ControllerSlotAssigner()
        a.connect(id: "a", name: "Xbox Wireless Controller", kind: .xbox)
        a.connect(id: "b", name: "DualSense Wireless Controller", kind: .dualSense)
        a.disconnect(id: "a")
        XCTAssertEqual(a.slots[0].controllerID, "a")
        XCTAssertFalse(a.slots[0].isConnected)
        XCTAssertEqual(a.connectedPhysicalCount, 1)

        // Same id comes back.
        XCTAssertEqual(a.connect(id: "a", name: "Xbox Wireless Controller", kind: .xbox), 0)
        XCTAssertTrue(a.slots[0].isConnected)

        // Pad wakes as a new object: adopts its old slot by name, not the next free one.
        a.disconnect(id: "b")
        a.connect(id: "c", name: "Joy-Con (L/R)", kind: .joyCon)
        XCTAssertEqual(a.slot(of: "c"), 2)
        XCTAssertEqual(a.connect(id: "b2", name: "DualSense Wireless Controller", kind: .dualSense), 1)
        XCTAssertEqual(connected(a), ["a", "b2", "c", nil])
    }

    func testNewControllerPrefersEmptySlotOverReservation() {
        var a = ControllerSlotAssigner()
        a.connect(id: "a", name: "A", kind: .xbox)
        a.disconnect(id: "a")
        XCTAssertEqual(a.connect(id: "b", name: "B", kind: .xbox), 1)
        XCTAssertEqual(a.slots[0].controllerID, "a")
    }

    func testFifthControllerOverflowsAndIsPromotedWhenSlotFrees() {
        var a = ControllerSlotAssigner()
        ["a", "b", "c", "d"].forEach { a.connect(id: $0, name: $0, kind: .xbox) }
        XCTAssertNil(a.connect(id: "e", name: "e", kind: .backbone))
        XCTAssertEqual(a.overflow.map(\.controllerID), ["e"])
        XCTAssertEqual(a.connectedPhysicalCount, 5)
        XCTAssertNil(a.connect(id: "e", name: "e", kind: .backbone), "repeat connect must not duplicate")
        XCTAssertEqual(a.overflow.count, 1)

        a.disconnect(id: "b")
        XCTAssertEqual(connected(a), ["a", "e", "c", "d"])
        XCTAssertEqual(a.slots[1].kind, .backbone)
        XCTAssertTrue(a.overflow.isEmpty)
        XCTAssertEqual(a.connectedPhysicalCount, 4)

        // Overflow pad leaving never touches slots.
        a.connect(id: "f", name: "f", kind: .xbox)
        a.disconnect(id: "f")
        XCTAssertTrue(a.overflow.isEmpty)
        XCTAssertEqual(connected(a), ["a", "e", "c", "d"])
    }

    func testNewControllerTakesReservedSlotWhenAllFull() {
        var a = ControllerSlotAssigner()
        ["a", "b", "c", "d"].forEach { a.connect(id: $0, name: $0, kind: .xbox) }
        a.disconnect(id: "c")
        XCTAssertEqual(a.connect(id: "z", name: "z", kind: .xbox), 2)
        XCTAssertNil(a.slot(of: "c"))
    }

    func testSwapAndForget() {
        var a = ControllerSlotAssigner()
        a.connect(id: "a", name: "a", kind: .xbox)
        a.connect(id: "b", name: "b", kind: .dualSense)
        a.swap(0, 1)
        XCTAssertEqual(connected(a), ["b", "a", nil, nil])
        XCTAssertEqual(a.slots.map(\.slot), [0, 1, 2, 3])
        a.swap(1, 3)
        XCTAssertEqual(connected(a), ["b", nil, nil, "a"])
        a.swap(0, 9) // out of range ignored
        a.swap(2, 2)
        XCTAssertEqual(connected(a), ["b", nil, nil, "a"])

        a.forget(slot: 3) // connected: kept
        XCTAssertEqual(a.slots[3].controllerID, "a")
        a.disconnect(id: "a")
        a.forget(slot: 3)
        XCTAssertTrue(a.slots[3].isEmpty)
    }

    func testBatteryUpdate() {
        var a = ControllerSlotAssigner()
        a.connect(id: "a", name: "a", kind: .xbox, batteryLevel: 0.9)
        a.updateBattery(id: "a", level: 0.2)
        XCTAssertEqual(a.slots[0].batteryLevel, 0.2)
        a.updateBattery(id: "a", level: nil)
        XCTAssertNil(a.slots[0].batteryLevel)
    }

    func testKindClassification() {
        XCTAssertEqual(ControllerKind.classify(name: "Xbox Wireless Controller", productCategory: "Xbox One"), .xbox)
        XCTAssertEqual(ControllerKind.classify(name: "DualSense Wireless Controller", productCategory: "DualSense"), .dualSense)
        XCTAssertEqual(ControllerKind.classify(name: "Wireless Controller", productCategory: "DualShock 4"), .dualShock)
        XCTAssertEqual(ControllerKind.classify(name: "Backbone One", productCategory: "Xbox One"), .backbone)
        XCTAssertEqual(ControllerKind.classify(name: "Joy-Con (L/R)", productCategory: "Joy-Con (L/R)"), .joyCon)
        XCTAssertEqual(ControllerKind.classify(name: "Pro Controller", productCategory: "Switch Pro Controller"), .switchPro)
        XCTAssertEqual(ControllerKind.classify(name: nil, productCategory: nil), .generic)
    }

    @MainActor
    func testManagerWithoutObservingStartsEmpty() {
        let manager = MultiControllerSlotManager(observe: false)
        XCTAssertEqual(manager.slots.count, 4)
        XCTAssertEqual(manager.connectedPhysicalCount, 0)
        XCTAssertNil(manager.controller(inSlot: 0))
        XCTAssertNil(manager.controller(inSlot: 7))
        manager.moveToP1(2)
        XCTAssertTrue(manager.slots.allSatisfy(\.isEmpty))
    }
}

final class ExternalDisplayStateTests: XCTestCase {
    func testConnectDisconnectAndTouchSuppression() {
        var s = ExternalDisplayState()
        XCTAssertTrue(s.tvModeEnabled)
        XCTAssertFalse(s.isConnected)
        XCTAssertFalse(s.shouldSuppressTouchOverlay)

        s.connect(name: "TV", pixelSize: CGSize(width: 1920, height: 1080), scale: 1)
        XCTAssertTrue(s.isPresentingOnExternal)
        XCTAssertTrue(s.shouldSuppressTouchOverlay)
        XCTAssertEqual(s.displayName, "TV")

        s.tvModeEnabled = false
        XCTAssertTrue(s.isConnected)
        XCTAssertFalse(s.shouldSuppressTouchOverlay)

        s.tvModeEnabled = true
        s.disconnect()
        XCTAssertFalse(s.isConnected)
        XCTAssertNil(s.displayName)
        XCTAssertEqual(s.pixelSize, .zero)
        XCTAssertFalse(s.shouldSuppressTouchOverlay)
        XCTAssertTrue(s.tvModeEnabled, "setting survives unplug")

        s.connect(name: nil, pixelSize: CGSize(width: 1280, height: 720), scale: 0)
        XCTAssertEqual(s.preferredScale, 1, "invalid scale falls back to 1")
        XCTAssertTrue(s.shouldSuppressTouchOverlay)
    }

    func testGameplaySizeFits16x9() {
        var s = ExternalDisplayState()
        XCTAssertEqual(s.gameplayPixelSize, .zero)
        s.connect(name: nil, pixelSize: CGSize(width: 3840, height: 2160), scale: 2)
        XCTAssertEqual(s.gameplayPixelSize, CGSize(width: 3840, height: 2160))
        s.connect(name: nil, pixelSize: CGSize(width: 1920, height: 1200), scale: 1) // 16:10 -> letterbox
        XCTAssertEqual(s.gameplayPixelSize, CGSize(width: 1920, height: 1080))
        s.connect(name: nil, pixelSize: CGSize(width: 1024, height: 768), scale: 1) // 4:3
        XCTAssertEqual(s.gameplayPixelSize, CGSize(width: 1024, height: 576))
        s.connect(name: nil, pixelSize: CGSize(width: 2560, height: 1080), scale: 1) // ultrawide -> pillarbox
        XCTAssertEqual(s.gameplayPixelSize, CGSize(width: 1920, height: 1080))
    }

    @MainActor
    func testManagerToggle() {
        let manager = ExternalDisplayManager(tvModeEnabled: false, observe: false)
        XCTAssertFalse(manager.state.tvModeEnabled)
        manager.setTVModeEnabled(true)
        XCTAssertTrue(manager.state.tvModeEnabled)
        XCTAssertFalse(manager.state.shouldSuppressTouchOverlay)
    }
}
