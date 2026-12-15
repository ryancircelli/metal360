// SPDX-License-Identifier: 0BSD

import Foundation
import Network

// MARK: - Wire protocol

/// FNV-1a / room-code helpers. Codes look like `XXXX-XXXX` using Crockford base32 (no I, L, O, U).
public enum RoomCode {
    public static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    public static func generate() -> String {
        var rng = SystemRandomNumberGenerator()
        let chars = (0..<8).map { _ in alphabet.randomElement(using: &rng)! }
        return format(String(chars))
    }

    /// Returns canonical `XXXX-XXXX`, or nil when the input is not a valid code.
    /// Crockford folding: O→0, I/L→1; dashes and spaces are ignored.
    public static func normalize(_ input: String) -> String? {
        let folded = input.uppercased()
            .filter { $0 != "-" && !$0.isWhitespace }
            .map { c -> Character in
                switch c {
                case "O": return "0"
                case "I", "L": return "1"
                default: return c
                }
            }
        guard folded.count == 8, folded.allSatisfy({ alphabet.contains($0) }) else { return nil }
        return format(String(folded))
    }

    private static func format(_ raw: String) -> String {
        "\(raw.prefix(4))-\(raw.suffix(4))"
    }

    /// FNV-1a 32-bit over the UTF-8 of the canonical (uppercase, dashed) code.
    public static func fnv1a32(_ text: String) -> UInt32 {
        var hash: UInt32 = 0x811C_9DC5
        for byte in text.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 0x0100_0193
        }
        return hash
    }

    public static func roomHash(_ code: String) -> UInt32 {
        fnv1a32((normalize(code) ?? code).uppercased())
    }
}

/// 16-byte big-endian `M360` header + raw UDP payload.
public struct M360Frame: Equatable {
    public static let headerSize = 16
    public static let magic: [UInt8] = [0x4D, 0x33, 0x36, 0x30]
    public static let flagBroadcast: UInt8 = 0x01

    public var version: UInt8 = 1
    public var peerSlot: UInt8
    public var srcPort: UInt16
    public var dstPort: UInt16
    public var flags: UInt8
    public var roomHash: UInt32
    public var payload: Data

    public init(peerSlot: UInt8 = 0, srcPort: UInt16, dstPort: UInt16, flags: UInt8 = 0, roomHash: UInt32, payload: Data) {
        self.peerSlot = peerSlot
        self.srcPort = srcPort
        self.dstPort = dstPort
        self.flags = flags
        self.roomHash = roomHash
        self.payload = payload
    }

    public var isBroadcast: Bool { flags & Self.flagBroadcast != 0 }

    public func encode() -> Data {
        var out = Data(Self.magic)
        out.append(version)
        out.append(peerSlot)
        out.append(contentsOf: [UInt8(srcPort >> 8), UInt8(srcPort & 0xFF), UInt8(dstPort >> 8), UInt8(dstPort & 0xFF)])
        out.append(flags)
        out.append(0)
        out.append(contentsOf: [UInt8(roomHash >> 24), UInt8((roomHash >> 16) & 0xFF), UInt8((roomHash >> 8) & 0xFF), UInt8(roomHash & 0xFF)])
        out.append(payload)
        return out
    }

    /// Nil when too short, wrong magic, or unsupported version.
    public static func decode(_ data: Data) -> M360Frame? {
        let b = [UInt8](data)
        guard b.count >= headerSize, Array(b[0..<4]) == magic, b[4] == 1 else { return nil }
        return M360Frame(
            peerSlot: b[5],
            srcPort: UInt16(b[6]) << 8 | UInt16(b[7]),
            dstPort: UInt16(b[8]) << 8 | UInt16(b[9]),
            flags: b[10],
            roomHash: UInt32(b[12]) << 24 | UInt32(b[13]) << 16 | UInt32(b[14]) << 8 | UInt32(b[15]),
            payload: Data(b[headerSize...])
        )
    }
}

// MARK: - Session state (what the launcher injects into the engine)

/// Shared multiplayer selection. Mutate on the main thread; `launchEnvironmentOverrides()` is a cheap snapshot
/// that a `LaunchSpec` / `IOSGameLayout` builder can merge into the engine environment in one line.
public final class MultiplayerSessionState: ObservableObject {
    public static let shared = MultiplayerSessionState()
    /// Every key `launchEnvironmentOverrides()` can set.
    public static let environmentKeys = [
        "REX_SYSTEM_LINK_PEERS", "REX_SYSTEM_LINK_RELAY", "REX_SYSTEM_LINK_ROOM", "REX_LIVE_API_URL", "REX_LIVE_ROOM", "REX_GAMERTAG",
    ]

    @Published public var nearbyPeers: [String] = []
    @Published public var directPeersText: String = ""
    /// `127.0.0.1:<port>` of the local bridge while an internet room is connected.
    @Published public var relayEndpoint: String?
    @Published public var roomCode: String?
    /// Broker `https://host` while Metal360 Live is enabled; set by `MultiplayerRoomClient`.
    @Published public var liveAPIURL: String?
    @Published public var gamertag: String = ""

    public init() {}

    /// Splits on commas/whitespace, drops empties and duplicates, keeps order.
    public static func parsePeers(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isWhitespace })
            .map(String.init)
            .filter { seen.insert($0).inserted }
    }

    public var allPeers: [String] {
        var seen = Set<String>()
        return (nearbyPeers + Self.parsePeers(directPeersText)).filter { seen.insert($0).inserted }
    }

    public static func environment(peers: [String], relay: String?, room: String?) -> [String: String] {
        var env: [String: String] = [:]
        if !peers.isEmpty { env["REX_SYSTEM_LINK_PEERS"] = peers.joined(separator: ",") }
        if let relay, let room {
            env["REX_SYSTEM_LINK_RELAY"] = relay
            env["REX_SYSTEM_LINK_ROOM"] = room
        }
        return env
    }

    public func launchEnvironmentOverrides() -> [String: String] {
        var env = Self.environment(peers: allPeers, relay: relayEndpoint, room: roomCode)
        if let liveAPIURL {
            env["REX_LIVE_API_URL"] = liveAPIURL
            if let roomCode { env["REX_LIVE_ROOM"] = roomCode }
            if !gamertag.isEmpty { env["REX_GAMERTAG"] = gamertag }
        }
        return env
    }
}

// MARK: - Room client

public enum RoomConnectionState: Equatable {
    case idle, connecting, connected
    case failed(String)
}

/// Bridges the engine's local UDP relay socket (loopback) to a `wss://<relay>/room/<CODE>` WebSocket.
public final class MultiplayerRoomClient: ObservableObject {
    public static let shared = MultiplayerRoomClient()
    public static let relayDefaultsKey = "metal360.multiplayer.relayURL"
    public static let liveEnabledDefaultsKey = "metal360.multiplayer.liveEnabled"
    public static let gamertagDefaultsKey = "metal360.multiplayer.gamertag"

    @Published public private(set) var state: RoomConnectionState = .idle
    @Published public private(set) var peerCount = 0
    @Published public private(set) var pingMs: Int?
    @Published public private(set) var roomCode: String?
    @Published public var relayURL: String {
        didSet { defaults.set(relayURL, forKey: Self.relayDefaultsKey); syncLive() }
    }
    @Published public var liveEnabled: Bool {
        didSet { defaults.set(liveEnabled, forKey: Self.liveEnabledDefaultsKey); syncLive() }
    }
    @Published public var gamertag: String {
        didSet { defaults.set(gamertag, forKey: Self.gamertagDefaultsKey); syncLive() }
    }

    private let defaults: UserDefaults
    private let session: MultiplayerSessionState
    private let queue = DispatchQueue(label: "metal360.multiplayer.bridge")
    private var task: URLSessionWebSocketTask?
    private var listener: NWListener?
    private var engineConnection: NWConnection?
    private var pingTimer: DispatchSourceTimer?
    private var generation = 0

    public init(defaults: UserDefaults = .standard, session: MultiplayerSessionState = .shared) {
        self.defaults = defaults
        self.session = session
        self.relayURL = defaults.string(forKey: Self.relayDefaultsKey) ?? ""
        self.liveEnabled = defaults.bool(forKey: Self.liveEnabledDefaultsKey)
        self.gamertag = defaults.string(forKey: Self.gamertagDefaultsKey) ?? ""
        syncLive()
    }

    private func syncLive() {
        session.liveAPIURL = liveEnabled ? Self.brokerURL(from: relayURL) : nil
        session.gamertag = Self.sanitizeGamertag(gamertag)
    }

    /// `wss://host/...` -> `https://host`; bare host -> `https://host`; `ws://`/`http://` only for loopback dev.
    public static func brokerURL(from text: String) -> String? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return nil }
        if !t.contains("://") { t = "wss://" + t }
        guard let c = URLComponents(string: t), let host = c.host, !host.isEmpty else { return nil }
        let loopback = host == "localhost" || host == "127.0.0.1"
        let scheme: String
        switch c.scheme {
        case "wss", "https": scheme = "https"
        case "ws" where loopback, "http" where loopback: scheme = "http"
        default: return nil
        }
        var out = URLComponents()
        out.scheme = scheme; out.host = host; out.port = c.port
        return out.string
    }

    /// ASCII letters, digits and spaces, trimmed, at most 15 characters.
    public static func sanitizeGamertag(_ text: String) -> String {
        let kept = text.unicodeScalars.filter { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == " ") }
        return String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces).prefix(15).trimmingCharacters(in: .whitespaces)
    }

    /// Accepts `host`, `wss://host[/]`, or `ws://` only for loopback dev. Returns nil if unusable.
    public static func roomURL(relay: String, code: String) -> URL? {
        guard let canon = RoomCode.normalize(code) else { return nil }
        var text = relay.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        if !text.contains("://") { text = "wss://" + text }
        guard var comps = URLComponents(string: text), let host = comps.host, !host.isEmpty else { return nil }
        let loopback = host == "localhost" || host == "127.0.0.1"
        guard comps.scheme == "wss" || (comps.scheme == "ws" && loopback) else { return nil }
        comps.path = "/room/" + canon
        comps.query = nil
        return comps.url
    }

    public func connect(code: String) {
        disconnect()
        guard let canon = RoomCode.normalize(code) else { state = .failed("Invalid room code"); return }
        guard let url = Self.roomURL(relay: relayURL, code: canon) else { state = .failed("Set a valid wss:// relay URL"); return }
        generation += 1
        let gen = generation
        state = .connecting
        roomCode = canon
        startBridge(gen: gen, code: canon)
        let task = URLSession.shared.webSocketTask(with: url)
        self.task = task
        task.resume()
        receiveLoop(task: task, gen: gen)
        startPing(task: task, gen: gen)
    }

    public func disconnect() {
        generation += 1
        pingTimer?.cancel(); pingTimer = nil
        task?.cancel(with: .goingAway, reason: nil); task = nil
        engineConnection?.cancel(); engineConnection = nil
        listener?.cancel(); listener = nil
        state = .idle; peerCount = 0; pingMs = nil; roomCode = nil
        session.relayEndpoint = nil; session.roomCode = nil
    }

    // MARK: Local UDP bridge

    private func startBridge(gen: Int, code: String) {
        let params = NWParameters.udp
        params.requiredInterfaceType = .loopback
        guard let listener = try? NWListener(using: params, on: .any) else { fail(gen, "Cannot open local UDP bridge"); return }
        self.listener = listener
        listener.newConnectionHandler = { [weak self] conn in
            guard let self, self.generation == gen else { conn.cancel(); return }
            self.engineConnection?.cancel()
            self.engineConnection = conn
            conn.start(queue: self.queue)
            self.readEngine(conn, gen: gen)
        }
        listener.stateUpdateHandler = { [weak self] st in
            guard let self, self.generation == gen else { return }
            switch st {
            case .ready:
                if let port = listener.port?.rawValue {
                    DispatchQueue.main.async {
                        guard self.generation == gen else { return }
                        self.session.relayEndpoint = "127.0.0.1:\(port)"
                        self.session.roomCode = code
                    }
                }
            case .failed(let err): self.fail(gen, "Bridge failed: \(err.localizedDescription)")
            default: break
            }
        }
        listener.start(queue: queue)
    }

    private func readEngine(_ conn: NWConnection, gen: Int) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self, self.generation == gen else { return }
            if let data, M360Frame.decode(data) != nil {
                self.task?.send(.data(data)) { _ in }
            }
            if error == nil { self.readEngine(conn, gen: gen) }
        }
    }

    // MARK: WebSocket

    private func receiveLoop(task: URLSessionWebSocketTask, gen: Int) {
        task.receive { [weak self] result in
            guard let self, self.generation == gen else { return }
            switch result {
            case .failure(let err):
                self.fail(gen, "Disconnected: \(err.localizedDescription)")
            case .success(let msg):
                switch msg {
                case .data(let data):
                    if M360Frame.decode(data) != nil { self.engineConnection?.send(content: data, completion: .idempotent) }
                case .string(let text):
                    self.handleControl(text, gen: gen)
                @unknown default: break
                }
                self.receiveLoop(task: task, gen: gen)
            }
        }
    }

    private func handleControl(_ text: String, gen: Int) {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let type = obj["type"] as? String, let peers = obj["peers"] as? Int else { return }
        DispatchQueue.main.async {
            guard self.generation == gen else { return }
            self.peerCount = peers
            if type == "welcome" { self.state = .connected }
        }
    }

    private func startPing(task: URLSessionWebSocketTask, gen: Int) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 5)
        timer.setEventHandler { [weak self] in
            let start = Date()
            task.sendPing { error in
                guard error == nil else { return }
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                DispatchQueue.main.async { if self?.generation == gen { self?.pingMs = ms } }
            }
        }
        timer.resume()
        pingTimer = timer
    }

    private func fail(_ gen: Int, _ message: String) {
        DispatchQueue.main.async {
            guard self.generation == gen else { return }
            self.disconnect()
            self.state = .failed(message)
        }
    }
}
