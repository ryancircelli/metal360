// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// Original clean-room visual palette for the Metal360 Blades Launcher.
public enum BladesTheme {
    public static let canvasBackground = Color(red: 0.06, green: 0.07, blue: 0.09)
    public static let panelBackground = Color(red: 0.10, green: 0.11, blue: 0.14)
    public static let cardBackground = Color(red: 0.14, green: 0.16, blue: 0.20)
    public static let cardBorder = Color.white.opacity(0.11)
    public static let textPrimary = Color.white
    public static let textSecondary = Color.white.opacity(0.68)

    public static func accent(for blade: BladeTab) -> Color {
        switch blade {
        case .home:
            return Color(red: 0.36, green: 0.84, blue: 0.24)
        case .games:
            return Color(red: 0.18, green: 0.80, blue: 0.48)
        case .saveStates:
            return Color(red: 0.22, green: 0.64, blue: 0.96)
        case .splitScreen:
            return Color(red: 0.96, green: 0.60, blue: 0.20)
        case .settings:
            return Color(red: 0.62, green: 0.48, blue: 0.96)
        }
    }

    /// Subtle warm amber/emerald studio glow behind the stage for each channel.
    public static func stageGlow(for blade: BladeTab) -> Color {
        switch blade {
        case .home:
            return Color(red: 0.34, green: 0.78, blue: 0.22)
        case .games:
            return Color(red: 0.16, green: 0.74, blue: 0.44)
        case .saveStates:
            return Color(red: 0.18, green: 0.54, blue: 0.88)
        case .splitScreen:
            return Color(red: 0.90, green: 0.54, blue: 0.18)
        case .settings:
            return Color(red: 0.52, green: 0.42, blue: 0.88)
        }
    }

    /// Secondary warm studio accent that blends with the channel glow on the upper backdrop.
    public static func secondaryGlow(for blade: BladeTab) -> Color {
        switch blade {
        case .home:
            return Color(red: 0.88, green: 0.64, blue: 0.22)
        case .games:
            return Color(red: 0.45, green: 0.82, blue: 0.28)
        case .saveStates:
            return Color(red: 0.26, green: 0.76, blue: 0.74)
        case .splitScreen:
            return Color(red: 0.86, green: 0.38, blue: 0.20)
        case .settings:
            return Color(red: 0.24, green: 0.64, blue: 0.82)
        }
    }

    /// Glossy 2008-era emerald/accent card base gradient.
    public static func glossyCardGradient(accent: Color, isFront: Bool) -> LinearGradient {
        LinearGradient(
            colors: [
                accent.opacity(isFront ? 0.52 : 0.34),
                Color(red: 0.10, green: 0.13, blue: 0.16).opacity(isFront ? 0.94 : 0.88),
                Color(red: 0.06, green: 0.08, blue: 0.11).opacity(0.98),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    public static func gradient(for blade: BladeTab) -> LinearGradient {
        let primary = accent(for: blade)
        return LinearGradient(
            colors: [primary.opacity(0.28), panelBackground.opacity(0.95)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    public static func tabGradient(for blade: BladeTab) -> LinearGradient {
        let primary = accent(for: blade)
        return LinearGradient(
            colors: [primary.opacity(0.85), primary.opacity(0.38)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    /// Deterministic procedural cover gradient per game ID (clean-room fallback artwork).
    public static func coverGradient(for gameID: String) -> LinearGradient {
        let hash = abs(gameID.unicodeScalars.reduce(5381) { (($0 << 5) &+ $0) &+ Int($1.value) })
        let hueA = Double(hash % 360) / 360.0
        let hueB = Double((hash + 54) % 360) / 360.0
        return LinearGradient(
            colors: [
                Color(hue: hueA, saturation: 0.62, brightness: 0.52),
                Color(hue: hueB, saturation: 0.70, brightness: 0.24),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

/// Reusable elevated container card matching the Metal360 Blades surface style.
public struct BladeCard<Content: View>: View {
    private let accent: Color?
    private let isHighlighted: Bool
    private let content: Content

    public init(
        accent: Color? = nil,
        isHighlighted: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.accent = accent
        self.isHighlighted = isHighlighted
        self.content = content()
    }

    public var body: some View {
        content
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(BladesTheme.cardBackground.opacity(isHighlighted ? 0.96 : 0.78))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        isHighlighted ? (accent ?? Color.white).opacity(0.85) : BladesTheme.cardBorder,
                        lineWidth: isHighlighted ? 2 : 1
                    )
            )
    }
}

/// Tactile primary/secondary pill button with clear focus ring for controller & touch use.
public struct BladeActionButton: View {
    public let title: String
    public let systemImage: String
    public let accent: Color
    public let isPrimary: Bool
    public let isDisabled: Bool
    public let action: () -> Void

    public init(
        _ title: String,
        systemImage: String,
        accent: Color,
        isPrimary: Bool = true,
        isDisabled: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.accent = accent
        self.isPrimary = isPrimary
        self.isDisabled = isDisabled
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 14, weight: .semibold))
                Text(title)
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
            }
            .foregroundStyle(isPrimary ? Color.black : BladesTheme.textPrimary)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                Capsule(style: .continuous)
                    .fill(isPrimary ? accent : Color.white.opacity(0.10))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(isPrimary ? Color.clear : Color.white.opacity(0.16), lineWidth: 1)
            )
            .opacity(isDisabled ? 0.45 : 1.0)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
    }
}
