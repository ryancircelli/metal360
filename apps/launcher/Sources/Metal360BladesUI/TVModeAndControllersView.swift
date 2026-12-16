// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// TV / HDMI status, TV Mode toggle and the `P1`...`P4` couch co-op slots.
public struct TVModeAndControllersView: View {
    @ObservedObject private var display: ExternalDisplayManager
    @ObservedObject private var pads: MultiControllerSlotManager
    private let accent = BladesTheme.accent(for: .splitScreen)

    public init(display: ExternalDisplayManager, pads: MultiControllerSlotManager) {
        self.display = display
        self.pads = pads
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            tvCard
            playersCard
        }
    }

    private var tvCard: some View {
        let state = display.state
        return card {
            HStack(spacing: 12) {
                Image(systemName: state.isConnected ? "tv.fill" : "tv")
                    .font(.title2)
                    .foregroundStyle(state.isConnected ? accent : BladesTheme.textSecondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.isConnected ? (state.displayName ?? "External display") : "No TV connected")
                        .font(BladesTheme.font(17, .semibold))
                        .foregroundStyle(BladesTheme.textPrimary)
                    Text(tvSubtitle(state))
                        .font(BladesTheme.font(12))
                        .foregroundStyle(BladesTheme.textSecondary)
                }
                Spacer()
                Toggle("TV Mode", isOn: Binding(
                    get: { display.state.tvModeEnabled },
                    set: { display.setTVModeEnabled($0) }
                ))
                .labelsHidden()
                .tint(accent)
                .accessibilityLabel("TV Mode")
            }
        }
    }

    private func tvSubtitle(_ state: ExternalDisplayState) -> String {
        guard state.isConnected else { return "Plug in USB-C HDMI or start AirPlay to play on a TV" }
        let size = state.gameplayPixelSize
        return state.tvModeEnabled
            ? "TV Mode on · \(Int(size.width))×\(Int(size.height)) 16:9"
            : "TV Mode off · mirroring this screen"
    }

    private var playersCard: some View {
        card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Players")
                        .font(BladesTheme.font(17, .semibold))
                        .foregroundStyle(BladesTheme.textPrimary)
                    Spacer()
                    Text("\(pads.connectedPhysicalCount) connected")
                        .font(BladesTheme.font(12))
                        .foregroundStyle(BladesTheme.textSecondary)
                }
                ForEach(pads.slots) { slotRow($0) }
                if !pads.overflow.isEmpty {
                    Text("\(pads.overflow.count) more waiting for a free slot")
                        .font(BladesTheme.font(12))
                        .foregroundStyle(BladesTheme.textSecondary)
                }
            }
        }
    }

    private func slotRow(_ slot: ControllerSlotInfo) -> some View {
        HStack(spacing: 10) {
            Text(slot.label)
                .font(BladesTheme.font(15, .bold))
                .foregroundStyle(slot.isConnected ? Color.white : BladesTheme.textSecondary)
                .shadow(color: .black.opacity(slot.isConnected ? 0.35 : 0), radius: 1, y: 1)
                .frame(width: 34, height: 34)
                .background(Circle().fill(slot.isConnected ? AnyShapeStyle(BladesTheme.jewelFill(accent)) : AnyShapeStyle(BladesTheme.cardBorder)))
            VStack(alignment: .leading, spacing: 2) {
                Text(slot.name ?? "Empty")
                    .font(BladesTheme.font(15))
                    .foregroundStyle(slot.isEmpty ? BladesTheme.textSecondary : BladesTheme.textPrimary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if let kind = slot.kind {
                        Text(kind.rawValue)
                            .font(BladesTheme.font(11, .semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(BladesTheme.cardBorder))
                            .foregroundStyle(BladesTheme.textPrimary)
                    }
                    if !slot.isEmpty && !slot.isConnected {
                        Text("Asleep · slot kept")
                            .font(BladesTheme.font(11))
                            .foregroundStyle(BladesTheme.textSecondary)
                    }
                }
            }
            Spacer()
            if let level = slot.batteryLevel, slot.isConnected {
                battery(level)
            }
            if !slot.isEmpty && slot.slot > 0 {
                Button("Swap to P1") { pads.moveToP1(slot.slot) }
                    .buttonStyle(.bordered)
                    .tint(BladesTheme.accentInk(accent))
                    .font(BladesTheme.font(12, .semibold))
            }
            if slot.slot < ControllerSlotAssigner.maxPlayers - 1 {
                Button { pads.swap(slot.slot, slot.slot + 1) } label: {
                    Image(systemName: "arrow.down")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(BladesTheme.textSecondary)
                .accessibilityLabel("Swap \(slot.label) with P\(slot.slot + 2)")
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func battery(_ level: Float) -> some View {
        let percent = Int((level * 100).rounded())
        let symbol: String
        switch percent {
        case ..<13: symbol = "battery.0"
        case ..<38: symbol = "battery.25"
        case ..<63: symbol = "battery.50"
        case ..<88: symbol = "battery.75"
        default: symbol = "battery.100"
        }
        return Image(systemName: symbol)
            .foregroundStyle(percent < 13 ? Color.red : BladesTheme.textSecondary)
            .accessibilityLabel("Battery \(percent) percent")
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .aeroGlass()
    }
}
