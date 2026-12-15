// SPDX-License-Identifier: 0BSD

import Foundation
import Network

/// Advertises this device and browses for other Metal360 devices on the same Wi-Fi via Bonjour (`_metal360link._udp`).
public final class BonjourPeerDiscovery: ObservableObject {
    public static let serviceType = "_metal360link._udp"

    public struct Peer: Identifiable, Equatable {
        public let id: String   // Bonjour service name
        public let ip: String   // IPv4 dotted quad
    }

    @Published public private(set) var peers: [Peer] = []
    @Published public private(set) var isRunning = false

    private let queue = DispatchQueue(label: "metal360.multiplayer.bonjour")
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var resolvers: [String: NWConnection] = [:]
    private var found: [String: Peer] = [:]
    private var ownName = ""

    public init() {}

    /// Strips an interface scope (`192.168.1.5%en0`) and rejects anything that is not IPv4.
    public static func ipv4(from hostDescription: String) -> String? {
        let ip = String(hostDescription.split(separator: "%").first ?? "")
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ UInt8($0) != nil }) else { return nil }
        return ip
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        let name = "Metal360-" + UUID().uuidString.prefix(6)
        ownName = name
        let params = NWParameters.udp
        if let l = try? NWListener(using: params) {
            l.service = NWListener.Service(name: name, type: Self.serviceType)
            l.newConnectionHandler = { $0.cancel() }
            l.start(queue: queue)
            listener = l
        }
        let b = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in self?.update(results) }
        b.start(queue: queue)
        browser = b
    }

    public func stop() {
        listener?.cancel(); listener = nil
        browser?.cancel(); browser = nil
        resolvers.values.forEach { $0.cancel() }
        resolvers = [:]; found = [:]
        isRunning = false
        peers = []
    }

    private func update(_ results: Set<NWBrowser.Result>) {
        let names = Set(results.compactMap { r -> String? in
            if case let .service(name, _, _, _) = r.endpoint, name != ownName { return name }
            return nil
        })
        found = found.filter { names.contains($0.key) }
        publish()
        for r in results {
            guard case let .service(name, _, _, _) = r.endpoint, names.contains(name), found[name] == nil, resolvers[name] == nil else { continue }
            resolve(name: name, endpoint: r.endpoint)
        }
    }

    /// Opening a UDP connection to the service endpoint makes the OS resolve it to an address.
    private func resolve(name: String, endpoint: NWEndpoint) {
        let params = NWParameters.udp
        (params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        let conn = NWConnection(to: endpoint, using: params)
        resolvers[name] = conn
        conn.stateUpdateHandler = { [weak self, weak conn] st in
            guard let self, let conn else { return }
            if case .ready = st {
                if case let .hostPort(host, _)? = conn.currentPath?.remoteEndpoint, let ip = Self.ipv4(from: "\(host)") {
                    self.found[name] = Peer(id: name, ip: ip)
                    self.publish()
                }
                conn.cancel()
                self.resolvers[name] = nil
            } else if case .failed = st {
                conn.cancel()
                self.resolvers[name] = nil
            }
        }
        conn.start(queue: queue)
    }

    private func publish() {
        let list = found.values.sorted { $0.id < $1.id }
        DispatchQueue.main.async { self.peers = list }
    }
}
