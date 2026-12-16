// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// "Play With Friends": internet room code, nearby Wi-Fi (Bonjour), or direct / Tailscale IPs.
public struct MultiplayerView: View {
    private enum Tab: String, CaseIterable, Identifiable {
        case internet = "Internet Room", nearby = "Nearby Wi-Fi", direct = "Direct / Tailscale"
        var id: String { rawValue }
    }

    @StateObject private var discovery = BonjourPeerDiscovery()
    @ObservedObject private var client = MultiplayerRoomClient.shared
    @ObservedObject private var session = MultiplayerSessionState.shared
    @State private var tab: Tab = .internet
    @State private var joinCode = ""
    @Environment(\.dismiss) private var dismiss
    private let accent = BladesTheme.accent(for: .splitScreen)

    public init() {}

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label("Play With Friends", systemImage: "person.2.wave.2.fill")
                        .font(BladesTheme.font(17, .bold))
                        .foregroundStyle(BladesTheme.textPrimary)
                        .aeroText()
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    BladeActionButton("Done", systemImage: "checkmark", accent: accent, isPrimary: false) { dismiss() }
                }
                Text("Start the game, then open its local network play menu. Settings apply the next time a game launches.")
                    .font(BladesTheme.font(12))
                    .foregroundStyle(BladesTheme.textSecondary)
                Picker("Mode", selection: $tab) {
                    ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                switch tab {
                case .internet: internetCard
                case .nearby: nearbyCard
                case .direct: directCard
                }
                liveCard
                envCard
            }
            .padding(16)
        }
        .aeroBackdrop(.splitScreen)
        .onChange(of: tab) { _, new in
            if new == .nearby { discovery.start() } else { discovery.stop() }
        }
        .onDisappear { discovery.stop() }
    }

    private var internetCard: some View {
        BladeCard(accent: accent) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Relay URL (your own Cloudflare Worker, see tools/relay)")
                    .font(BladesTheme.font(12)).foregroundStyle(BladesTheme.textSecondary)
                TextField("wss://your-relay.example.workers.dev", text: $client.relayURL)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                #endif
                if let room = client.roomCode {
                    Text(room)
                        .font(.system(size: 28, weight: .bold, design: .monospaced))
                        .foregroundStyle(BladesTheme.accentInk(accent))
                        .textSelection(.enabled)
                    Text(statusLine).font(.system(size: 12, design: .monospaced)).foregroundStyle(BladesTheme.textSecondary)
                    BladeActionButton("Leave Room", systemImage: "xmark.circle", accent: accent, isPrimary: false) { client.disconnect() }
                } else {
                    BladeActionButton("Create Room", systemImage: "plus.circle.fill", accent: accent) {
                        client.connect(code: RoomCode.generate())
                    }
                    HStack {
                        TextField("XXXX-XXXX", text: $joinCode).textFieldStyle(.roundedBorder).autocorrectionDisabled()
                        BladeActionButton("Join Room", systemImage: "arrow.right.circle", accent: accent, isDisabled: RoomCode.normalize(joinCode) == nil) {
                            client.connect(code: joinCode)
                        }
                    }
                    if case .failed(let message) = client.state {
                        Text(message).font(BladesTheme.font(12)).foregroundStyle(Color.orange)
                    }
                }
                Text("Share the code; friends enter it on their device. Works over cellular and behind CGNAT.")
                    .font(BladesTheme.font(11)).foregroundStyle(BladesTheme.textSecondary)
            }
        }
    }

    private var liveCard: some View {
        BladeCard(accent: accent) {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Metal360 Live (\(AppStoreCompliance.DisplayString.onlineRelay.text) Matchmaking)", isOn: $client.liveEnabled)
                    .foregroundStyle(BladesTheme.textPrimary)
                TextField("Online name (letters and digits, 15 max)", text: $client.gamertag)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                #endif
                Text("Unlocks online menus in supported games, using the same relay URL as the Internet Room.")
                    .font(BladesTheme.font(11)).foregroundStyle(BladesTheme.textSecondary)
                if client.liveEnabled && session.liveAPIURL == nil {
                    Text("Enter your Worker URL on the Internet Room tab first.").font(BladesTheme.font(11)).foregroundStyle(Color.orange)
                }
            }
        }
    }

    private var statusLine: String {
        switch client.state {
        case .idle: return "Idle"
        case .connecting: return "Connecting…"
        case .connected: return "Connected • \(client.peerCount) player\(client.peerCount == 1 ? "" : "s")" + (client.pingMs.map { " • \($0) ms" } ?? "")
        case .failed(let m): return m
        }
    }

    private var nearbyCard: some View {
        BladeCard(accent: accent) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Devices on this Wi-Fi running Metal360").font(BladesTheme.font(12)).foregroundStyle(BladesTheme.textSecondary)
                if discovery.peers.isEmpty {
                    Text("Searching… (allow Local Network access if prompted)")
                        .font(BladesTheme.font(12)).foregroundStyle(BladesTheme.textSecondary)
                }
                ForEach(discovery.peers) { peer in
                    Toggle(isOn: Binding(
                        get: { session.nearbyPeers.contains(peer.ip) },
                        set: { on in
                            session.nearbyPeers.removeAll { $0 == peer.ip }
                            if on { session.nearbyPeers.append(peer.ip) }
                        }
                    )) {
                        Text("\(peer.id)  \(peer.ip)").font(.system(size: 13, design: .monospaced))
                    }
                    .foregroundStyle(BladesTheme.textPrimary)
                }
            }
        }
    }

    private var directCard: some View {
        BladeCard(accent: accent) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Peer IPs, comma or space separated (LAN or Tailscale 100.x)").font(BladesTheme.font(12)).foregroundStyle(BladesTheme.textSecondary)
                TextField("192.168.1.20, 100.64.0.7", text: $session.directPeersText)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
            }
        }
    }

    private var envCard: some View {
        let env = session.launchEnvironmentOverrides()
        return BladeCard(accent: accent) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(env.keys.sorted(), id: \.self) { key in
                    Text("\(key)=\(env[key] ?? "")").font(.system(size: 11, design: .monospaced)).foregroundStyle(BladesTheme.textSecondary)
                }
                if env.isEmpty {
                    Text("No network play settings active").font(BladesTheme.font(11)).foregroundStyle(BladesTheme.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
