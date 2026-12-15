// SPDX-License-Identifier: 0BSD

import XCTest
@testable import Metal360LauncherCore

final class MultiplayerTests: XCTestCase {
    func testFrameRoundTripAndLayout() throws {
        let frame = M360Frame(peerSlot: 7, srcPort: 3074, dstPort: 0x1234, flags: 1, roomHash: 0xDEADBEEF, payload: Data([1, 2, 3]))
        let bytes = [UInt8](frame.encode())
        XCTAssertEqual(Array(bytes[0..<5]), [0x4D, 0x33, 0x36, 0x30, 1])
        XCTAssertEqual(Array(bytes[5..<16]), [7, 0x0C, 0x02, 0x12, 0x34, 1, 0, 0xDE, 0xAD, 0xBE, 0xEF])
        XCTAssertEqual(Array(bytes[16...]), [1, 2, 3])
        XCTAssertEqual(M360Frame.decode(frame.encode()), frame)
        XCTAssertTrue(frame.isBroadcast)
    }

    func testDecodeRejectsBadFrames() {
        XCTAssertNil(M360Frame.decode(Data([0x4D, 0x33])))
        var bad = M360Frame(srcPort: 1, dstPort: 2, roomHash: 0, payload: Data()).encode()
        bad[0] = 0x58
        XCTAssertNil(M360Frame.decode(bad))
        var v2 = M360Frame(srcPort: 1, dstPort: 2, roomHash: 0, payload: Data()).encode()
        v2[4] = 2
        XCTAssertNil(M360Frame.decode(v2))
    }

    func testFNV1a32KnownVectors() {
        XCTAssertEqual(RoomCode.fnv1a32(""), 0x811C9DC5)
        XCTAssertEqual(RoomCode.fnv1a32("a"), 0xE40C292C)
        XCTAssertEqual(RoomCode.fnv1a32("foobar"), 0xBF9CF968)
        XCTAssertEqual(RoomCode.roomHash("abcd-2345"), RoomCode.fnv1a32("ABCD-2345"))
        // Engine room_hash vectors (upper-cased before hashing); the relay Worker uses the same ones.
        XCTAssertEqual(RoomCode.roomHash("a"), 0xC40BF6CC)
        XCTAssertEqual(RoomCode.roomHash("ABCD-1234"), 0x634BC95C)
        XCTAssertEqual(RoomCode.roomHash("abcd1234"), 0x634BC95C)
    }

    func testRoomCodeFormatting() {
        for _ in 0..<50 {
            let code = RoomCode.generate()
            XCTAssertEqual(RoomCode.normalize(code), code)
            XCTAssertEqual(code.count, 9)
        }
        XCTAssertEqual(RoomCode.normalize("abcd2345"), "ABCD-2345")
        XCTAssertEqual(RoomCode.normalize("OIl0-1234"), "0110-1234")
        XCTAssertNil(RoomCode.normalize("ABC-123"))
        XCTAssertNil(RoomCode.normalize("ABCD-234U"))
    }

    func testRoomURL() {
        XCTAssertEqual(MultiplayerRoomClient.roomURL(relay: "relay.example.com", code: "abcd2345")?.absoluteString, "wss://relay.example.com/room/ABCD-2345")
        XCTAssertNil(MultiplayerRoomClient.roomURL(relay: "ws://relay.example.com", code: "ABCD-2345"))
        XCTAssertNotNil(MultiplayerRoomClient.roomURL(relay: "ws://127.0.0.1:8787", code: "ABCD-2345"))
        XCTAssertNil(MultiplayerRoomClient.roomURL(relay: "", code: "ABCD-2345"))
        XCTAssertNil(MultiplayerRoomClient.roomURL(relay: "relay.example.com", code: "nope"))
    }

    func testLaunchEnvironmentOverrides() {
        let state = MultiplayerSessionState()
        XCTAssertTrue(state.launchEnvironmentOverrides().isEmpty)
        state.nearbyPeers = ["192.168.1.5"]
        state.directPeersText = "100.64.0.7, 192.168.1.5\n10.0.0.2"
        XCTAssertEqual(state.launchEnvironmentOverrides(), ["REX_SYSTEM_LINK_PEERS": "192.168.1.5,100.64.0.7,10.0.0.2"])
        state.relayEndpoint = "127.0.0.1:5555"
        state.roomCode = "ABCD-2345"
        let env = state.launchEnvironmentOverrides()
        XCTAssertEqual(env["REX_SYSTEM_LINK_RELAY"], "127.0.0.1:5555")
        XCTAssertEqual(env["REX_SYSTEM_LINK_ROOM"], "ABCD-2345")
    }

    func testBrokerURLDerivation() {
        XCTAssertEqual(MultiplayerRoomClient.brokerURL(from: "wss://relay.example.com/room/x"), "https://relay.example.com")
        XCTAssertEqual(MultiplayerRoomClient.brokerURL(from: "relay.example.com"), "https://relay.example.com")
        XCTAssertEqual(MultiplayerRoomClient.brokerURL(from: "https://relay.example.com:8443/"), "https://relay.example.com:8443")
        XCTAssertEqual(MultiplayerRoomClient.brokerURL(from: "ws://127.0.0.1:8787"), "http://127.0.0.1:8787")
        XCTAssertNil(MultiplayerRoomClient.brokerURL(from: "ws://relay.example.com"))
        XCTAssertNil(MultiplayerRoomClient.brokerURL(from: " "))
    }

    func testGamertagSanitizing() {
        XCTAssertEqual(MultiplayerRoomClient.sanitizeGamertag("  Ryan_C!é 99  "), "RyanC 99")
        XCTAssertEqual(MultiplayerRoomClient.sanitizeGamertag("ABCDEFGHIJKLMNOPQRST"), "ABCDEFGHIJKLMNO")
        XCTAssertEqual(MultiplayerRoomClient.sanitizeGamertag("🎮"), "")
    }

    func testLiveEnvironment() {
        let defaults = UserDefaults(suiteName: "l79-\(UUID().uuidString)")!
        let state = MultiplayerSessionState()
        let client = MultiplayerRoomClient(defaults: defaults, session: state)
        client.relayURL = "wss://relay.example.com"
        client.gamertag = "Player One!"
        XCTAssertTrue(state.launchEnvironmentOverrides().isEmpty)
        client.liveEnabled = true
        XCTAssertEqual(state.launchEnvironmentOverrides(), ["REX_LIVE_API_URL": "https://relay.example.com", "REX_GAMERTAG": "Player One"])
        state.roomCode = "ABCD-2345"
        XCTAssertEqual(state.launchEnvironmentOverrides()["REX_LIVE_ROOM"], "ABCD-2345")
        let reloaded = MultiplayerRoomClient(defaults: defaults, session: MultiplayerSessionState())
        XCTAssertTrue(reloaded.liveEnabled)
        XCTAssertEqual(reloaded.gamertag, "Player One!")
    }

    func testBonjourIPv4Parsing() {
        XCTAssertEqual(BonjourPeerDiscovery.ipv4(from: "192.168.1.5%en0"), "192.168.1.5")
        XCTAssertNil(BonjourPeerDiscovery.ipv4(from: "fe80::1%en0"))
        XCTAssertNil(BonjourPeerDiscovery.ipv4(from: "300.1.1.1"))
    }
}
