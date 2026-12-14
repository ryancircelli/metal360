// SPDX-License-Identifier: 0BSD

import Foundation
import Metal360LauncherCore
import XCTest

// C-ABI fakes (no captures so they convert to @convention(c) pointers).
nonisolated(unsafe) private var fakeRumbleCb: Metal360RuntimeBridge.RumbleCallbackFunction?
nonisolated(unsafe) private var fakeRumbleUserdata: UnsafeMutableRawPointer?
nonisolated(unsafe) private var fakeRumbleSetCalls = 0
nonisolated(unsafe) private var fakeRumbleClearDropsCb = false

private let fakeSetRumble: Metal360RuntimeBridge.TouchSetRumbleCallbackFunction = { cb, ud in
    fakeRumbleSetCalls += 1
    fakeRumbleCb = cb
    fakeRumbleUserdata = cb == nil ? nil : ud
}
private let fakeTouchClearDropping: Metal360RuntimeBridge.TouchClearFunction = {
    fakeRumbleCb = nil  // engine reset drops the callback
    fakeRumbleUserdata = nil
}
private let fakeTouchSetNoop: Metal360RuntimeBridge.TouchSetFunction = { _, _, _, _, _, _, _, _ in }

private final class SymbolTable: RuntimeSymbolResolving, @unchecked Sendable {
    var symbols: [String: UnsafeMutableRawPointer]
    init(_ symbols: [String: UnsafeMutableRawPointer]) { self.symbols = symbols }
    func openLibrary(atPath path: String) -> Bool { false }
    func resolve(_ symbol: String) -> UnsafeMutableRawPointer? { symbols[symbol] }
}

private final class RecordingOutput: RumbleHapticOutput, @unchecked Sendable {
    var applied: [RumbleHapticParameters] = []
    var silenced = 0
    func apply(_ parameters: RumbleHapticParameters) { applied.append(parameters) }
    func silence() { silenced += 1 }
}

final class RumbleHapticsTests: XCTestCase {
    override func setUp() {
        fakeRumbleCb = nil
        fakeRumbleUserdata = nil
        fakeRumbleSetCalls = 0
    }

    // MARK: mapping

    func testMappingIdleLeftRightMixedAndMax() {
        XCTAssertEqual(RumbleHapticParameters(left: 0, right: 0), .idle)

        let left = RumbleHapticParameters(left: 65535, right: 0)
        XCTAssertEqual(left.intensity, 1, accuracy: 0.001)
        XCTAssertEqual(left.sharpness, RumbleHapticParameters.leftSharpness, accuracy: 0.001)

        let right = RumbleHapticParameters(left: 0, right: 32768)
        XCTAssertEqual(right.intensity, 0.5, accuracy: 0.01)
        XCTAssertEqual(right.sharpness, RumbleHapticParameters.rightSharpness, accuracy: 0.001)

        let mixed = RumbleHapticParameters(left: 65535, right: 65535)
        XCTAssertEqual(mixed.intensity, 1, accuracy: 0.001)
        XCTAssertGreaterThan(mixed.sharpness, RumbleHapticParameters.leftSharpness)
        XCTAssertLessThan(mixed.sharpness, RumbleHapticParameters.rightSharpness)

        for (l, r) in [(UInt16.max, UInt16.max), (1, 0), (0, 1), (40000, 20000)] {
            let p = RumbleHapticParameters(left: l, right: r)
            XCTAssertTrue((0...1).contains(p.intensity) && (0...1).contains(p.sharpness))
        }
    }

    // MARK: router

    func testRouterGatesOnEnabledAndUserIndex() {
        let out = RecordingOutput()
        let router = RumbleHapticsRouter(output: out)
        router.handle(userIndex: 0, left: 100, right: 100)  // disabled by default
        XCTAssertTrue(out.applied.isEmpty)

        router.isEnabled = true
        router.handle(userIndex: 1, left: 100, right: 100)  // other slots ignored
        XCTAssertTrue(out.applied.isEmpty)
        router.handle(userIndex: 0, left: 65535, right: 0)
        XCTAssertEqual(out.applied.count, 1)

        let silencedBefore = out.silenced
        router.isEnabled = false  // turning off silences immediately
        XCTAssertEqual(out.silenced, silencedBefore + 1)
    }

    // MARK: bridge

    private func bridge(withRumble: Bool) -> Metal360RuntimeBridge {
        var table: [String: UnsafeMutableRawPointer] = [
            Metal360RuntimeSymbol.touchInputSet: unsafeBitCast(fakeTouchSetNoop, to: UnsafeMutableRawPointer.self),
            Metal360RuntimeSymbol.touchInputClear: unsafeBitCast(fakeTouchClearDropping, to: UnsafeMutableRawPointer.self),
        ]
        if withRumble {
            table[Metal360RuntimeSymbol.touchInputSetRumbleCallback] =
                unsafeBitCast(fakeSetRumble, to: UnsafeMutableRawPointer.self)
        }
        let bridge = Metal360RuntimeBridge(resolver: SymbolTable(table))
        bridge.bind(candidateLibraries: [])
        return bridge
    }

    func testBridgeNoOpWhenSymbolAbsent() {
        let bridge = bridge(withRumble: false)
        XCTAssertFalse(bridge.supportsRumbleCallback)
        bridge.setRumbleHandler { _, _, _ in XCTFail("must not fire") }
        bridge.setRumbleHandler(nil)
        XCTAssertEqual(fakeRumbleSetCalls, 0)
    }

    func testBridgeDispatchesOffCallerAndSurvivesEngineClear() {
        let bridge = bridge(withRumble: true)
        let got = expectation(description: "rumble delivered")
        got.expectedFulfillmentCount = 2
        let seen = NSLock()
        nonisolated(unsafe) var values: [(UInt32, UInt16, UInt16)] = []
        bridge.setRumbleHandler { u, l, r in
            seen.lock(); values.append((u, l, r)); seen.unlock()
            got.fulfill()
        }
        XCTAssertNotNil(fakeRumbleCb)
        fakeRumbleCb?(0, 10, 20, fakeRumbleUserdata)

        // Engine clear drops the callback; the bridge must re-arm it.
        bridge.clearTouchState()
        XCTAssertNotNil(fakeRumbleCb)
        fakeRumbleCb?(0, 30, 40, fakeRumbleUserdata)
        wait(for: [got], timeout: 2)
        seen.lock()
        XCTAssertEqual(values.map { $0.1 }, [10, 30])
        seen.unlock()

        bridge.setRumbleHandler(nil)
        XCTAssertNil(fakeRumbleCb)
        bridge.clearTouchState()
        XCTAssertNil(fakeRumbleCb, "cleared handler must stay unregistered")
    }

    // MARK: settings

    func testHapticsSettingBackwardCompatAndOverrideResolution() throws {
        let legacy = try JSONDecoder().decode(LauncherSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(legacy.hapticsEnabled)
        let legacyOverride = try JSONDecoder().decode(PerGameSettingsOverride.self, from: Data("{\"showFPS\":true}".utf8))
        XCTAssertNil(legacyOverride.hapticsEnabled)
        XCTAssertFalse(legacyOverride.isEmpty)
        XCTAssertFalse(PerGameSettingsOverride(hapticsEnabled: false).isEmpty)

        let game = GameEntry(
            gameID: "bo2", titleId: "415608C3", supportName: "bo2-360", displayName: "Black Ops II",
            bundleIdentifier: "io.metal360.bo2", version: "1.0.0",
            source: .macOSBundle(
                bundleURL: URL(fileURLWithPath: "/x/BO2.app"),
                executableURL: URL(fileURLWithPath: "/x/BO2.app/Contents/MacOS/BO2"), iconURL: nil)
        )
        var settings = LauncherSettings(hapticsEnabled: true)
        XCTAssertTrue(settings.effectiveHapticsEnabled(for: game))
        settings.gameOverrides[game.id] = PerGameSettingsOverride(hapticsEnabled: false)
        XCTAssertFalse(settings.effectiveHapticsEnabled(for: game))
        settings.hapticsEnabled = false
        settings.gameOverrides[game.id] = PerGameSettingsOverride(hapticsEnabled: true)
        XCTAssertTrue(settings.effectiveHapticsEnabled(for: game))

        let roundTrip = try JSONDecoder().decode(LauncherSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(roundTrip, settings)
    }
}
