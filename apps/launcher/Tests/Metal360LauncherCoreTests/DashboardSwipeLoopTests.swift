// SPDX-License-Identifier: 0BSD

import SwiftUI
import XCTest
@testable import Metal360BladesUI
@testable import Metal360LauncherCore

final class DashboardSwipeLoopTests: XCTestCase {
    private let count = BladeTab.dashboardBlades.count

    func testSwipingForwardFromTheLastHubLoopsToTheFirst() {
        XCTAssertEqual(BladeTab.wrappedIndex(count - 1, by: 1, count: count), 0)
        XCTAssertEqual(BladeTab.dashboardBlades[BladeTab.wrappedIndex(3, by: 1, count: count)], .games)
    }

    func testSwipingBackFromTheFirstHubLoopsToTheLast() {
        XCTAssertEqual(BladeTab.wrappedIndex(0, by: -1, count: count), count - 1)
        XCTAssertEqual(BladeTab.dashboardBlades[BladeTab.wrappedIndex(0, by: -1, count: count)], .settings)
    }

    func testMiddleStepsAndLongJumpsStayInRange() {
        XCTAssertEqual(BladeTab.wrappedIndex(1, by: 1, count: count), 2)
        XCTAssertEqual(BladeTab.wrappedIndex(2, by: -1, count: count), 1)
        XCTAssertEqual(BladeTab.wrappedIndex(1, by: -9, count: count), 0)
        XCTAssertEqual(BladeTab.wrappedIndex(2, by: 9, count: count), 3)
        XCTAssertEqual(BladeTab.wrappedIndex(0, by: 1, count: 0), 0)
    }

    func testFullLoopReturnsHomeBothWays() {
        var forward = 0, back = 0
        for _ in 0..<count {
            forward = BladeTab.wrappedIndex(forward, by: 1, count: count)
            back = BladeTab.wrappedIndex(back, by: -1, count: count)
        }
        XCTAssertEqual(forward, 0)
        XCTAssertEqual(back, 0)
    }

    /// The blade shading bands must tile the screen with no gap or overlap, and stay coarse away from the tab shoulders.
    func testChromeShadingBandsTileTheScreen() {
        let rig = BladeRig(size: CGSize(width: 1180, height: 820), safe: EdgeInsets(), leftCount: 1, rightCount: 2,
                           roomy: true, hasFooter: false)
        for depth in 1...2 {
            let bands = rig.bands { rig.span(.right, depth: depth, y: $0) }
            XCTAssertEqual(bands.first?.y, 0)
            for (a, b) in zip(bands, bands.dropFirst()) { XCTAssertEqual(a.y + a.height, b.y) }
            XCTAssertGreaterThan(bands.last.map { $0.y + $0.height } ?? 0, rig.size.height)
            XCTAssertLessThan(bands.count, Int(rig.size.height) / 2, "bands should mostly be 4 pt tall")
        }
    }
}
