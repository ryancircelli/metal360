// SPDX-License-Identifier: 0BSD

import CryptoKit
import Foundation
import XCTest
@testable import Metal360LauncherCore

final class LANPushTests: XCTestCase {
    private var tempDir: URL!
    private var assets: URL!
    private var server: LocalDiagnosticsServer!
    private var session: URLSession!
    private var port: UInt16 = 0
    private var token = ""

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("metal360-push-\(UUID().uuidString)", isDirectory: true)
        assets = tempDir.appendingPathComponent("Assets", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let dir = assets!
        server = LocalDiagnosticsServer(
            diagnosticsProvider: { nil }, sampleProvider: { nil }, fpsProvider: { nil },
            assetsDirectoryProvider: { dir }
        )
        let status = try server.start(preferredPort: 0, loopbackOnly: true)
        port = status.port
        token = status.token
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        session = URLSession(configuration: config)
    }

    override func tearDownWithError() throws {
        server.stop()
        session.invalidateAndCancel()
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func put(_ path: String, body: Data, method: String = "PUT", token: String? = nil) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = method
        request.setValue(token ?? self.token, forHTTPHeaderField: LocalDiagnosticsServer.tokenHeaderName)
        let file = tempDir.appendingPathComponent("body-\(UUID().uuidString)")
        try body.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let (data, response) = try await session.upload(for: request, fromFile: file)
        return (data, try XCTUnwrap(response as? HTTPURLResponse))
    }

    private func m360Payload(extraBytes: Int) -> Data {
        var d = Data("M360".utf8)
        d.append(Data((0..<extraBytes).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }))
        return d
    }

    private func assetNames() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: assets.path))?.sorted() ?? []
    }

    func testRejectsBadFilenames() async throws {
        let payload = m360Payload(extraBytes: 64)
        for path in ["/assets/evil.txt", "/assets/%2e%2e%2fevil.m360", "/assets/a%2Fb.m360", "/assets/.hidden.m360",
                     "/assets/nul%00.m360", "/assets/..m360", "/assets/.m360"] {
            let (_, resp) = try await put(path, body: payload)
            XCTAssertEqual(resp.statusCode, 400, path)
        }
        let (_, post) = try await put("/assets/upload?name=..%2Fx.m360", body: payload, method: "POST")
        XCTAssertEqual(post.statusCode, 400)
        XCTAssertEqual(assetNames(), [])
    }

    func testRequiresToken() async throws {
        let (_, resp) = try await put("/assets/game.m360", body: m360Payload(extraBytes: 8), token: "bad")
        XCTAssertEqual(resp.statusCode, 401)
        XCTAssertEqual(assetNames(), [])
    }

    func testBadMagicRejectedAndPartDeleted() async throws {
        let (data, resp) = try await put("/assets/fake.m360", body: Data("NOPE and some more bytes".utf8))
        XCTAssertEqual(resp.statusCode, 400)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("invalid_m360"))
        XCTAssertEqual(assetNames(), [])
    }

    func testStreamingUploadWritesAtomicFileWithSHA256() async throws {
        let payload = m360Payload(extraBytes: 3 * 1024 * 1024 + 17)
        let (data, resp) = try await put("/assets/bo2.m360", body: payload)
        XCTAssertEqual(resp.statusCode, 200)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["ok"] as? Bool, true)
        XCTAssertEqual(json["filename"] as? String, "bo2.m360")
        XCTAssertEqual(json["bytes"] as? Int, payload.count)
        let expected = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(json["sha256"] as? String, expected)
        XCTAssertEqual(assetNames(), ["bo2.m360"]) // no .part left behind
        XCTAssertEqual(try Data(contentsOf: assets.appendingPathComponent("bo2.m360")), payload)

        var listRequest = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/assets/list")!)
        listRequest.setValue(token, forHTTPHeaderField: LocalDiagnosticsServer.tokenHeaderName)
        let (listData, _) = try await session.data(for: listRequest)
        let list = try JSONDecoder().decode(LocalDiagnosticsServer.AssetListResponse.self, from: listData)
        XCTAssertEqual(list.files, [.init(name: "bo2.m360", bytes: UInt64(payload.count))])
    }

    func testPostUploadEndpointAndReplace() async throws {
        _ = try await put("/assets/upload?name=g.m360", body: m360Payload(extraBytes: 10), method: "POST")
        let second = m360Payload(extraBytes: 99)
        let (_, resp) = try await put("/assets/upload?name=g.m360", body: second, method: "POST")
        XCTAssertEqual(resp.statusCode, 200)
        XCTAssertEqual(try Data(contentsOf: assets.appendingPathComponent("g.m360")), second)
    }

    func testWriterRejectsTruncatedUploadAndCleansUp() throws {
        let w = try AssetUploadWriter(directory: assets, filename: "short.m360")
        try w.append(Data("M3".utf8))
        XCTAssertThrowsError(try w.finish()) { XCTAssertEqual($0 as? AssetUploadWriter.UploadError, .tooShort) }
        XCTAssertEqual(assetNames(), [])
    }

    func testFilenameValidation() {
        XCTAssertTrue(AssetUploadWriter.isValidFilename("nfsmw-2005.m360"))
        for bad in ["", ".m360", "a.M360", "a/b.m360", "a\\b.m360", "a..b.m360", ".a.m360", "a\u{0}.m360", "a.m360.part"] {
            XCTAssertFalse(AssetUploadWriter.isValidFilename(bad), bad)
        }
    }
}

final class AchievementChimeTests: XCTestCase {
    func testSynthesizedChimeIsAudibleAndBounded() {
        let samples = AchievementChimePlayer.synthesize(sampleRate: 44_100)
        XCTAssertEqual(samples.count, Int(44_100 * 0.45))
        let peak = samples.map(abs).max() ?? 0
        XCTAssertGreaterThan(peak, 0.1)
        XCTAssertLessThanOrEqual(peak, 1.0)
        XCTAssertTrue(samples.allSatisfy { $0.isFinite })
        XCTAssertEqual(samples.last ?? 1, 0, accuracy: 0.01) // faded out, no click
    }

    func testWavHeaderAndPCM16() throws {
        let samples: [Float] = [0, 1, -1, 2, 0.5]
        let wav = AchievementChimePlayer.wavData(samples: samples, sampleRate: 44_100)
        XCTAssertEqual(wav.count, 44 + samples.count * 2)
        XCTAssertEqual(String(decoding: wav[0..<4], as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: wav[8..<16], as: UTF8.self), "WAVEfmt ")
        XCTAssertEqual(String(decoding: wav[36..<40], as: UTF8.self), "data")
        func u32(_ o: Int) -> UInt32 { wav[o..<o + 4].reversed().reduce(0) { $0 << 8 | UInt32($1) } }
        XCTAssertEqual(u32(4), UInt32(wav.count - 8))
        XCTAssertEqual(u32(24), 44_100)
        XCTAssertEqual(u32(40), UInt32(samples.count * 2))
        let pcm = wav.suffix(from: 44).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        XCTAssertEqual(pcm.map { Int16(littleEndian: $0) }, [0, 32767, -32767, 32767, 16384])
    }

    func testEngineSymbolPreferredAndMuteSuppressesEverything() {
        let engine: AchievementChimePlayer.EngineRender = { out, max, _ in
            for i in 0..<min(max, 100) { out?[i] = 0.25 }
            return min(max, 100)
        }
        XCTAssertEqual(AchievementChimePlayer.renderSamples(engine: engine, environment: [:]).count, 100)
        let silent: AchievementChimePlayer.EngineRender = { _, _, _ in 0 } // engine says muted
        XCTAssertTrue(AchievementChimePlayer.renderSamples(engine: silent, environment: [:]).isEmpty)
        XCTAssertTrue(AchievementChimePlayer.renderSamples(engine: engine, environment: ["REX_AUDIO_MUTE": "true"]).isEmpty)
        XCTAssertTrue(AchievementChimePlayer.renderSamples(engine: nil, environment: ["REX_APU_MUTE": "1"]).isEmpty)
        XCTAssertFalse(AchievementChimePlayer.renderSamples(engine: nil, environment: ["REX_AUDIO_MUTE": "0"]).isEmpty)
        XCTAssertFalse(AchievementChimePlayer().play(environment: ["REX_AUDIO_MUTE": "1"]))
    }
}
