// SPDX-License-Identifier: 0BSD

import XCTest
@testable import Metal360LauncherCore

private let fakeAvailable: Metal360RuntimeBridge.SavepointIsAvailableFunction = { 1 }
private let fakeCaptureOK: Metal360RuntimeBridge.SavepointCaptureFunction = { path, _, _ in
    FileManager.default.createFile(atPath: String(cString: path!), contents: Data("snap".utf8))
    return 0
}
private let fakeCaptureFail: Metal360RuntimeBridge.SavepointCaptureFunction = { _, err, cap in
    _ = strlcpy(err, "no title running", cap)
    return -2
}

private final class Table: RuntimeSymbolResolving, @unchecked Sendable {
    let symbols: [String: UnsafeMutableRawPointer]
    init(_ symbols: [String: UnsafeMutableRawPointer]) { self.symbols = symbols }
    func openLibrary(atPath path: String) -> Bool { false }
    func resolve(_ symbol: String) -> UnsafeMutableRawPointer? { symbols[symbol] }
}

final class SavepointStoreTests: XCTestCase {
    private var root: URL!
    private var store: SavepointStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = SavepointStore(supportRoot: root)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func writer(_ text: String) -> (URL) -> Result<Void, SavepointError> {
        { url in
            do { try Data(text.utf8).write(to: url); return .success(()) } catch { return .failure(.io("\(error)")) }
        }
    }

    private func failure(_ result: Result<Void, SavepointError>) -> SavepointError? {
        if case .failure(let error) = result { return error }
        return nil
    }

    private func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    func testQuickSaveRotatesPreviousAndListsNewestFirst() throws {
        _ = store.quickSave(titleKey: "TESTKEY", capture: writer("one"))
        let quick = store.url(titleKey: "TESTKEY", slot: "quick")
        let prev = store.url(titleKey: "TESTKEY", slot: "quick-prev")
        XCTAssertEqual(text(quick), "one")
        XCTAssertNil(text(prev))

        _ = store.quickSave(titleKey: "TESTKEY", capture: writer("two"))
        XCTAssertEqual(text(quick), "two")
        XCTAssertEqual(text(prev), "one")

        _ = store.quickSave(titleKey: "TESTKEY", capture: writer("three"))
        XCTAssertEqual(text(prev), "two", "only one level of undo is kept")
        XCTAssertEqual(Set(store.list(gameID: "g", titleKey: "TESTKEY").map(\.name)), ["quick", "quick-prev"])
        XCTAssertTrue(store.list(gameID: "g", titleKey: "other").isEmpty)
    }

    func testFailedQuickSaveKeepsPreviousQuickSave() {
        _ = store.quickSave(titleKey: "TESTKEY", capture: writer("good"))
        let result = store.quickSave(titleKey: "TESTKEY") { _ in .failure(.engine("boom")) }
        XCTAssertEqual(result, .failure(.engine("boom")))
        XCTAssertEqual(text(store.url(titleKey: "TESTKEY", slot: "quick")), "good")
        XCTAssertNil(text(store.url(titleKey: "TESTKEY", slot: "quick-prev")))
    }

    func testDelete() throws {
        _ = store.quickSave(titleKey: "TESTKEY", capture: writer("x"))
        let entry = try XCTUnwrap(store.list(gameID: "g", titleKey: "TESTKEY").first)
        XCTAssertEqual(entry.sizeBytes, 1)
        try store.delete(entry)
        XCTAssertTrue(store.list(gameID: "g", titleKey: "TESTKEY").isEmpty)
    }

    func testMacLaunchSpecPassesLoadSavepointArgument() throws {
        let game = GameEntry(
            gameID: "zephyr", displayName: "Zephyr", bundleIdentifier: "io.test.zephyr", version: "1",
            source: .macOSBundle(
                bundleURL: root.appendingPathComponent("Z.app"),
                executableURL: root.appendingPathComponent("Z.app/Contents/MacOS/Z"), iconURL: nil))
        let url = store.url(titleKey: game.titleKey, slot: "quick")
        let spec = try LaunchSpecBuilder().build(
            game: game, mode: .solo(), settings: LauncherSettings(), loadSavepointURL: url)
        XCTAssertTrue(spec.arguments.contains("--kernel.load_savepoint=\(url.path)"))
        let plain = try LaunchSpecBuilder().build(game: game, mode: .solo(), settings: LauncherSettings())
        XCTAssertFalse(plain.arguments.contains { $0.hasPrefix("--kernel.load_savepoint") })
    }

    // MARK: bridge

    private func bridge(capture: Metal360RuntimeBridge.SavepointCaptureFunction?) -> Metal360RuntimeBridge {
        var table: [String: UnsafeMutableRawPointer] = [
            Metal360RuntimeSymbol.touchInputSet: unsafeBitCast(
                { (_: Float, _: Float, _: Float, _: Float, _: Float, _: Float, _: UInt16, _: UInt8) in }
                    as Metal360RuntimeBridge.TouchSetFunction, to: UnsafeMutableRawPointer.self),
            Metal360RuntimeSymbol.touchInputClear: unsafeBitCast(
                {} as Metal360RuntimeBridge.TouchClearFunction, to: UnsafeMutableRawPointer.self),
        ]
        if let capture {
            table[Metal360RuntimeSymbol.savepointIsAvailable] = unsafeBitCast(fakeAvailable, to: UnsafeMutableRawPointer.self)
            table[Metal360RuntimeSymbol.savepointCapture] = unsafeBitCast(capture, to: UnsafeMutableRawPointer.self)
        }
        let bridge = Metal360RuntimeBridge(resolver: Table(table))
        bridge.bind(candidateLibraries: [])
        return bridge
    }

    func testBridgeWithoutSymbolsIsUnavailable() {
        let bridge = bridge(capture: nil)
        XCTAssertFalse(bridge.isSavepointCaptureAvailable)
        XCTAssertEqual(failure(bridge.captureSavepoint(to: root.appendingPathComponent("a.rexsp"))), .unavailable)
    }

    func testBridgeCaptureSuccessCreatesParentAndFile() {
        let bridge = bridge(capture: fakeCaptureOK)
        XCTAssertTrue(bridge.isSavepointCaptureAvailable)
        let url = root.appendingPathComponent("nested/dir/a.rexsp")
        XCTAssertNoThrow(try bridge.captureSavepoint(to: url).get())
        XCTAssertEqual(text(url), "snap")
    }

    func testBridgeCaptureErrorSurfacesEngineMessage() {
        let bridge = bridge(capture: fakeCaptureFail)
        XCTAssertEqual(
            failure(bridge.captureSavepoint(to: root.appendingPathComponent("a.rexsp"))),
            .engine("no title running"))
    }
}
