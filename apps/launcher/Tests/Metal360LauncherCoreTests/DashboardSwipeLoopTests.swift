// SPDX-License-Identifier: 0BSD

import SwiftUI
import XCTest
@testable import Metal360BladesUI
@testable import Metal360LauncherCore

final class DashboardSwipeLoopTests: XCTestCase {
    private let count = BladeTab.dashboardBlades.count

    func testHubsRunGamesToSystemInOneLine() {
        XCTAssertEqual(BladeTab.dashboardBlades, [.games, .saveStates, .splitScreen, .settings])
    }

    func testStepsStopAtBothEndsInsteadOfLooping() {
        XCTAssertEqual(BladeTab.clampedIndex(count - 1, by: 1, count: count), count - 1)
        XCTAssertEqual(BladeTab.clampedIndex(0, by: -1, count: count), 0)
        XCTAssertEqual(BladeTab.clampedIndex(1, by: 1, count: count), 2)
        XCTAssertEqual(BladeTab.clampedIndex(2, by: -1, count: count), 1)
        XCTAssertEqual(BladeTab.clampedIndex(1, by: -9, count: count), 0)
        XCTAssertEqual(BladeTab.clampedIndex(2, by: 9, count: count), 3)
        XCTAssertEqual(BladeTab.clampedIndex(0, by: 1, count: 0), 0)
    }

    @MainActor
    func testControllerBumpersStopAtGamesAndSystem() {
        let vm = BladesLauncherViewModel()
        vm.selectedBlade = .settings
        vm.nextBlade()
        XCTAssertEqual(vm.selectedBlade, .settings)
        for _ in 0..<6 { vm.previousBlade() }
        XCTAssertEqual(vm.selectedBlade, .games)
        vm.previousBlade()
        XCTAssertEqual(vm.selectedBlade, .games)
        vm.nextBlade()
        XCTAssertEqual(vm.selectedBlade, .saveStates)
    }

    /// At each hub its title sits at the leading edge, and the passed titles lie off to the left.
    func testPivotTitlesSitOnTheirHubAtRest() {
        let widths: [CGFloat] = [140, 130, 170, 160]
        for hub in 0..<4 {
            let xs = PivotLayout.positions(widths: widths, progress: CGFloat(hub), spacing: 18)
            XCTAssertEqual(xs[hub], 0, accuracy: 0.001)
            for passed in 0..<hub { XCTAssertLessThanOrEqual(xs[passed] + widths[passed], -18 + 0.001) }
            for next in (hub + 1)..<4 { XCTAssertGreaterThan(xs[next], 0) }
        }
        // On system nothing follows: the last title is the rightmost.
        let last = PivotLayout.positions(widths: widths, progress: 3, spacing: 18)
        XCTAssertEqual(last.max(), last[3])
    }

    /// Mid-swipe the line moves smoothly between hubs and keeps sliding past the ends with the rubber-band.
    func testPivotLineSlidesContinuouslyWithProgress() {
        let widths: [CGFloat] = [140, 130, 170, 160]
        var previous = PivotLayout.positions(widths: widths, progress: -0.3, spacing: 18)[0]
        XCTAssertGreaterThan(previous, 0, "rubber-banding past games pulls the line right")
        for step in 1...66 {
            let p = -0.3 + CGFloat(step) * 0.05
            let x = PivotLayout.positions(widths: widths, progress: p, spacing: 18)[0]
            XCTAssertLessThan(x, previous)
            XCTAssertLessThan(previous - x, 20, "no jump at p = \(p)")
            previous = x
        }
    }

    func testPivotTitlesGrowAndBrightenAsTheyArrive() {
        XCTAssertEqual(PivotLayout.scale(0), 1)
        XCTAssertEqual(PivotLayout.scale(-1), 1)
        XCTAssertEqual(PivotLayout.scale(1) * 48, 43, accuracy: 0.001)
        XCTAssertEqual(PivotLayout.scale(2) * 48, 38, accuracy: 0.001)
        XCTAssertEqual(PivotLayout.scale(0.5) * 48, 45.5, accuracy: 0.001)
        XCTAssertEqual(PivotLayout.opacity(0), 1)
        XCTAssertEqual(PivotLayout.opacity(1), 0.62, accuracy: 0.001)
        XCTAssertEqual(PivotLayout.opacity(2), 0.5, accuracy: 0.001)
        XCTAssertEqual(PivotLayout.opacity(3), 0.38, accuracy: 0.001)
        XCTAssertEqual(PivotLayout.opacity(-1), 0)
        XCTAssertEqual(PivotLayout.opacity(-0.25), 0.75, accuracy: 0.001)
        XCTAssertEqual(PivotLayout.underline(0), 1)
        XCTAssertEqual(PivotLayout.underline(0.5), 0.5)
        XCTAssertEqual(PivotLayout.underline(-1), 0)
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
