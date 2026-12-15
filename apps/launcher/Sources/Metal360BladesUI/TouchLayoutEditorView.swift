// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// In-game layout editor drawn over the live touch canvas: drag handles per control cluster plus a
/// compact panel for presets, opacity/scale, controller auto-hide, and gyro aiming.
public struct TouchLayoutEditorView: View {
    @Binding public var profile: TouchLayoutProfile
    public let titleKey: String?
    public let store: TouchLayoutStore
    public let onDone: () -> Void

    @State private var perTitle: Bool

    public init(
        profile: Binding<TouchLayoutProfile>,
        titleKey: String?,
        store: TouchLayoutStore = TouchLayoutStore(),
        onDone: @escaping () -> Void
    ) {
        self._profile = profile
        self.titleKey = titleKey
        self.store = store
        self.onDone = onDone
        self._perTitle = State(initialValue: titleKey.map { store.hasOverride(titleKey: $0) } ?? false)
    }

    public var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.opacity(0.35)
                    .ignoresSafeArea()

                ForEach(TouchControlCluster.allCases.filter { profile.isClusterVisible($0) }) { cluster in
                    handle(for: cluster, in: geo.size)
                }

                panel
                    .frame(maxWidth: 360, maxHeight: geo.size.height * 0.72)
            }
            .coordinateSpace(name: "touchLayoutEditor")
        }
    }

    private func handle(for cluster: TouchControlCluster, in size: CGSize) -> some View {
        let p = profile.placement(for: cluster)
        return Text(Self.shortName(cluster))
            .font(.system(size: 11, weight: .bold, design: .rounded))
            .foregroundStyle(Color.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(BladesTheme.accent(for: .settings).opacity(0.85)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.8), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])))
            .position(x: size.width * p.x, y: size.height * p.y)
            .gesture(
                DragGesture(coordinateSpace: .named("touchLayoutEditor"))
                    .onChanged { value in
                        profile.setPlacement(
                            TouchControlPlacement(
                                x: value.location.x / max(size.width, 1),
                                y: value.location.y / max(size.height, 1)
                            ),
                            for: cluster
                        )
                    }
            )
            .accessibilityLabel("Move \(Self.shortName(cluster))")
    }

    private var panel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Edit Layout")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(BladesTheme.textPrimary)
                    Spacer()
                    Button("Done") { save(); onDone() }
                        .buttonStyle(.borderedProminent)
                }

                Picker("Preset", selection: Binding(
                    get: { profile.preset },
                    set: { profile.apply(preset: $0) }
                )) {
                    ForEach(TouchLayoutPreset.allCases) { Text($0.displayName).tag($0) }
                }

                labeledSlider("Opacity", value: $profile.opacity, in: TouchLayoutProfile.opacityRange)
                labeledSlider("Scale", value: $profile.scale, in: TouchLayoutProfile.scaleRange)

                Toggle("Hide when a controller connects", isOn: $profile.autoHideWhenControllerConnected)

                Divider()

                Picker("Gyro Aim", selection: $profile.gyroMode) {
                    ForEach(GyroAimMode.allCases) { Text($0.displayName).tag($0) }
                }
                if profile.gyroMode != .off {
                    labeledSlider("Sensitivity", value: $profile.gyroSensitivity, in: GyroAimProcessor.sensitivityRange)
                    Toggle("Invert Y", isOn: $profile.gyroInvertY)
                }

                if titleKey != nil {
                    Divider()
                    Toggle("Use for this game only", isOn: $perTitle)
                }

                Button("Reset to Default", role: .destructive) {
                    profile.apply(preset: .standardXbox)
                }
            }
            .font(.system(size: 13))
            .padding(14)
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.ultraThinMaterial))
        .padding(12)
    }

    private func labeledSlider(_ title: String, value: Binding<Double>, in range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title)
                .frame(width: 80, alignment: .leading)
            Slider(value: value, in: range)
            Text(String(format: "%.2f", value.wrappedValue))
                .font(.system(size: 11, design: .monospaced))
                .frame(width: 38)
        }
    }

    private func save() {
        if let titleKey, perTitle {
            store.save(profile, titleKey: titleKey)
            return
        }
        if let titleKey {
            store.removeOverride(titleKey: titleKey)
        }
        store.save(profile)
    }

    private static func shortName(_ cluster: TouchControlCluster) -> String {
        switch cluster {
        case .leftShoulders: return "LT / LB"
        case .rightShoulders: return "RB / RT"
        case .centerCluster: return "BACK · START"
        case .leftStick: return "Left Stick"
        case .dpad: return "D-Pad"
        case .rightStick: return "Right Stick"
        case .faceButtons: return "ABXY"
        }
    }
}
