// SPDX-License-Identifier: 0BSD

import Foundation
import XCTest
@testable import Metal360LauncherCore

final class LocalDiagnosticsServerTests: XCTestCase {
    private var tempDir: URL!
    private var logStore: DiagnosticLogStore!
    private var server: LocalDiagnosticsServer!
    private var session: URLSession!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("metal360-local-diag-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        logStore = DiagnosticLogStore(logsDirectory: tempDir)
        _ = try logStore.startSession(header: "LocalDiagnosticsServerTests")
        let sample = HeadroomSample(
            totalCpuPct: 42.5,
            hottestThreadCpuPct: 25.0,
            memoryFootprintMB: 512.0,
            availableMemoryMB: 2048.0,
            thermalState: 0
        )
        logStore.log(DeviceHeadroomMonitor.sampleLine(titleID: "415608C3", sample: sample), category: "headroom")
        logStore.log("precompiled 12/12 shaders in 1.4s", category: "shader-prebuild")

        let store = logStore!
        server = LocalDiagnosticsServer(
            diagnosticsProvider: { store },
            sampleProvider: { sample },
            versionProvider: { "1.2.3-test" }
        )

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config)
    }

    override func tearDownWithError() throws {
        server?.stop()
        server = nil
        session?.invalidateAndCancel()
        session = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    func testDefaultsToOff() {
        XCTAssertFalse(server.isRunning)
        XCTAssertNil(server.status.urlString)
        XCTAssertEqual(server.status.port, 0)
        XCTAssertEqual(server.status.token, "")
    }

    func testConstantTimeEquals() {
        XCTAssertTrue(LocalDiagnosticsServer.constantTimeEquals("123456", "123456"))
        XCTAssertFalse(LocalDiagnosticsServer.constantTimeEquals("123456", "123457"))
        XCTAssertFalse(LocalDiagnosticsServer.constantTimeEquals("123456", "12345"))
        XCTAssertFalse(LocalDiagnosticsServer.constantTimeEquals("", ""))
        XCTAssertFalse(LocalDiagnosticsServer.constantTimeEquals("", "123456"))
    }

    func testMissingAndWrongTokenReturn401() async throws {
        let status = try server.start(preferredPort: 0, loopbackOnly: true)
        XCTAssertTrue(status.isRunning)
        XCTAssertGreaterThan(status.port, 0)
        XCTAssertEqual(status.token.count, 6)

        // Missing token on / and /api/health
        let (_, missingRootResp) = try await fetch(path: "/", port: status.port)
        XCTAssertEqual(missingRootResp.statusCode, 401)

        let (_, missingHealthResp) = try await fetch(path: "/api/health", port: status.port)
        XCTAssertEqual(missingHealthResp.statusCode, 401)

        // Wrong token via query parameter
        let wrongToken = status.token == "000000" ? "999999" : "000000"
        let (_, wrongQueryResp) = try await fetch(path: "/api/headroom?token=\(wrongToken)", port: status.port)
        XCTAssertEqual(wrongQueryResp.statusCode, 401)

        // Wrong token via header
        let (_, wrongHeaderResp) = try await fetch(
            path: "/api/diagnostics",
            port: status.port,
            headers: [LocalDiagnosticsServer.tokenHeaderName: wrongToken]
        )
        XCTAssertEqual(wrongHeaderResp.statusCode, 401)
    }

    func testValidTokenEndpointsReturn200WithExpectedPayloads() async throws {
        let status = try server.start(preferredPort: 0, loopbackOnly: true)
        let token = status.token

        // 1. GET /?token=... (HTML dashboard)
        let (htmlData, htmlResp) = try await fetch(path: "/?token=\(token)", port: status.port)
        XCTAssertEqual(htmlResp.statusCode, 200)
        let htmlType = htmlResp.value(forHTTPHeaderField: "Content-Type") ?? ""
        XCTAssertTrue(htmlType.contains("text/html"))
        let html = try XCTUnwrap(String(data: htmlData, encoding: .utf8))
        XCTAssertTrue(html.contains("Metal360 Live Diagnostics"))
        XCTAssertTrue(html.contains("Download metal360-diagnostics.txt"))
        XCTAssertTrue(html.contains("415608C3"))

        // 2. GET /api/health?token=...
        let (healthData, healthResp) = try await fetch(path: "/api/health?token=\(token)", port: status.port)
        XCTAssertEqual(healthResp.statusCode, 200)
        let health = try JSONDecoder().decode(DiagnosticsHealthResponse.self, from: healthData)
        XCTAssertEqual(health.status, "ok")
        XCTAssertEqual(health.version, "1.2.3-test")

        // Also test X-Metal360-Token header authentication
        let (headerHealthData, headerHealthResp) = try await fetch(
            path: "/api/health",
            port: status.port,
            headers: [LocalDiagnosticsServer.tokenHeaderName: token]
        )
        XCTAssertEqual(headerHealthResp.statusCode, 200)
        let headerHealth = try JSONDecoder().decode(DiagnosticsHealthResponse.self, from: headerHealthData)
        XCTAssertEqual(headerHealth.status, "ok")

        // 3. GET /api/headroom?token=...
        let (headroomData, headroomResp) = try await fetch(path: "/api/headroom?token=\(token)", port: status.port)
        XCTAssertEqual(headroomResp.statusCode, 200)
        let headroom = try JSONDecoder().decode(HeadroomAPIResponse.self, from: headroomData)
        XCTAssertEqual(headroom.live?.totalCpuPct, 42.5)
        XCTAssertEqual(headroom.live?.hottestThreadCpuPct, 25.0)
        XCTAssertEqual(headroom.live?.vmHeadroomMultiplier, 4.0)
        XCTAssertEqual(headroom.titles.count, 1)
        XCTAssertEqual(headroom.titles.first?.titleID, "415608C3")
        XCTAssertNotNil(headroom.summaryTableText)
        XCTAssertFalse(headroom.recentShaderPrebuildLines.isEmpty)

        // 4. GET /api/diagnostics?token=...
        let (diagData, diagResp) = try await fetch(path: "/api/diagnostics?token=\(token)", port: status.port)
        XCTAssertEqual(diagResp.statusCode, 200)
        let diagType = diagResp.value(forHTTPHeaderField: "Content-Type") ?? ""
        XCTAssertTrue(diagType.contains("text/plain"))
        let disposition = diagResp.value(forHTTPHeaderField: "Content-Disposition") ?? ""
        XCTAssertTrue(disposition.contains("attachment"))
        let diagText = try XCTUnwrap(String(data: diagData, encoding: .utf8))
        XCTAssertTrue(diagText.contains("Metal360 Diagnostics Export"))
        XCTAssertTrue(diagText.contains("415608C3"))
        XCTAssertTrue(diagText.contains("precompiled 12/12 shaders"))

        // 5. Read-only enforcement: POST rejected with 405
        let (_, postResp) = try await fetch(path: "/api/health?token=\(token)", port: status.port, method: "POST")
        XCTAssertEqual(postResp.statusCode, 405)

        // 6. Unknown path returns 404
        let (_, notFoundResp) = try await fetch(path: "/api/does-not-exist?token=\(token)", port: status.port)
        XCTAssertEqual(notFoundResp.statusCode, 404)
    }

    func testCleanStopReleasesPortWithoutHang() async throws {
        let first = try server.start(preferredPort: 0, loopbackOnly: true)
        let (_, okResp) = try await fetch(path: "/api/health?token=\(first.token)", port: first.port)
        XCTAssertEqual(okResp.statusCode, 200)

        server.stop()
        XCTAssertFalse(server.isRunning)
        XCTAssertEqual(server.status.port, 0)
        XCTAssertEqual(server.status.token, "")

        // Calling stop() again is idempotent and must not hang.
        server.stop()

        // Subsequent request to the stopped port should fail to connect.
        do {
            _ = try await fetch(path: "/api/health?token=\(first.token)", port: first.port)
            XCTFail("Expected connection failure after server.stop()")
        } catch {
            // Expected: connection refused.
        }

        // Re-binding the exact same port should succeed cleanly after stop().
        let second = try server.start(preferredPort: first.port, loopbackOnly: true)
        XCTAssertTrue(second.isRunning)
        let (_, okResp2) = try await fetch(path: "/api/health?token=\(second.token)", port: second.port)
        XCTAssertEqual(okResp2.statusCode, 200)
        server.stop()
    }

    // MARK: - Helper

    private func fetch(
        path: String,
        port: UInt16,
        method: String = "GET",
        headers: [String: String] = [:]
    ) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)"))
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (k, v) in headers {
            request.setValue(v, forHTTPHeaderField: k)
        }
        let (data, response) = try await session.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        return (data, http)
    }
}
