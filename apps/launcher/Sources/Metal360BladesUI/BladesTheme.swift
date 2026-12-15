// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// Original clean-room palette for the Metal360 dashboard: anodized emerald on brushed silver and gunmetal.
public enum BladesTheme {
    public static let canvasBackground = Color(red: 0.035, green: 0.043, blue: 0.050)
    public static let panelBackground = Color(red: 0.075, green: 0.086, blue: 0.096)
    public static let cardBackground = Color(red: 0.115, green: 0.130, blue: 0.142)
    public static let cardBorder = Color.white.opacity(0.10)
    public static let textPrimary = Color.white
    public static let textSecondary = Color.white.opacity(0.66)

    public static let emerald = Color(red: 0.13, green: 0.86, blue: 0.52)
    public static let cobalt = Color(red: 0.30, green: 0.55, blue: 1.00)
    public static let cyan = Color(red: 0.32, green: 0.86, blue: 0.98)
    public static let violet = Color(red: 0.64, green: 0.48, blue: 1.00)
    public static let amber = Color(red: 1.00, green: 0.72, blue: 0.26)
    public static let silver = Color(red: 0.80, green: 0.83, blue: 0.86)

    /// Neon glow colour of each blade. `.home` is the Games blade (the dashboard's default).
    public static func accent(for blade: BladeTab) -> Color {
        switch blade {
        case .home, .games: return emerald
        case .saveStates: return cobalt
        case .splitScreen: return cyan
        case .settings: return amber
        }
    }

    /// Second colour mixed into a blade's glow (violet on Connect, silver on System).
    public static func secondaryAccent(for blade: BladeTab) -> Color {
        switch blade {
        case .home, .games: return Color(red: 0.55, green: 0.95, blue: 0.40)
        case .saveStates: return cyan
        case .splitScreen: return violet
        case .settings: return silver
        }
    }

    /// Brushed-silver blade spine, light at the top edge and darker towards the floor.
    public static let brushedSilver = LinearGradient(
        stops: [
            .init(color: Color(red: 0.86, green: 0.88, blue: 0.90), location: 0.00),
            .init(color: Color(red: 0.62, green: 0.65, blue: 0.69), location: 0.18),
            .init(color: Color(red: 0.74, green: 0.77, blue: 0.80), location: 0.42),
            .init(color: Color(red: 0.46, green: 0.49, blue: 0.53), location: 0.78),
            .init(color: Color(red: 0.32, green: 0.35, blue: 0.38), location: 1.00),
        ],
        startPoint: .top,
        endPoint: .bottom
    )

    /// Dark gunmetal face used behind content (the open blade and cards).
    public static let gunmetal = LinearGradient(
        colors: [
            Color(red: 0.150, green: 0.165, blue: 0.180),
            Color(red: 0.090, green: 0.100, blue: 0.112),
            Color(red: 0.060, green: 0.068, blue: 0.078),
        ],
        startPoint: .top,
        endPoint: .bottom
    )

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

extension BladeTab {
    /// The four blades the dashboard shows, left to right. `.home` folds into Games.
    public static let dashboardBlades: [BladeTab] = [.games, .saveStates, .splitScreen, .settings]

    /// `.home` is shown as the Games blade.
    public var dashboardBlade: BladeTab { self == .home ? .games : self }

    public var dashboardTitle: String {
        switch self {
        case .home, .games: return "Games"
        case .saveStates: return "Saves"
        case .splitScreen: return "Connect"
        case .settings: return "System"
        }
    }

    public var dashboardSubtitle: String {
        switch self {
        case .home, .games: return "Your library"
        case .saveStates: return "Quick Resume, savepoints & backups"
        case .splitScreen: return "TV, controllers & friends"
        case .settings: return "Graphics, controls & tools"
        }
    }

    public var dashboardSymbol: String {
        switch self {
        case .home, .games: return "opticaldisc.fill"
        case .saveStates: return "clock.arrow.circlepath"
        case .splitScreen: return "tv.and.mediabox.fill"
        case .settings: return "gearshape.2.fill"
        }
    }
}

// MARK: - Blade geometry

/// A blade spine: straight on its outer edge, bowed outwards on the edge that faces the open blade.
public struct BladeSpineShape: Shape {
    /// The side that curves (`.trailing` for spines stacked on the left, `.leading` for the right stack).
    public var curvedEdge: HorizontalEdge
    public var bulge: CGFloat

    public init(curvedEdge: HorizontalEdge, bulge: CGFloat) {
        self.curvedEdge = curvedEdge
        self.bulge = bulge
    }

    public func path(in rect: CGRect) -> Path {
        var path = Path()
        let b = min(bulge, rect.width * 0.45)
        if curvedEdge == .trailing {
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX - b, y: rect.minY))
            path.addQuadCurve(to: CGPoint(x: rect.maxX - b, y: rect.maxY), control: CGPoint(x: rect.maxX + b, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        } else {
            path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.minX + b, y: rect.minY))
            path.addQuadCurve(to: CGPoint(x: rect.minX + b, y: rect.maxY), control: CGPoint(x: rect.minX - b, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        }
        path.closeSubpath()
        return path
    }
}

/// Only the bowed edge of `BladeSpineShape`, for the specular rim and the neon glow line.
public struct BladeSpineEdge: Shape {
    public var curvedEdge: HorizontalEdge
    public var bulge: CGFloat

    public init(curvedEdge: HorizontalEdge, bulge: CGFloat) {
        self.curvedEdge = curvedEdge
        self.bulge = bulge
    }

    public func path(in rect: CGRect) -> Path {
        var path = Path()
        let b = min(bulge, rect.width * 0.45)
        let x = curvedEdge == .trailing ? rect.maxX - b : rect.minX + b
        let control = curvedEdge == .trailing ? rect.maxX + b : rect.minX - b
        path.move(to: CGPoint(x: x, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: x, y: rect.maxY), control: CGPoint(x: control, y: rect.midY))
        return path
    }
}

/// Fine horizontal brushing lines laid over metal surfaces.
public struct BrushedGrain: View {
    public var opacity: Double

    public init(opacity: Double = 0.10) {
        self.opacity = opacity
    }

    public var body: some View {
        Canvas { ctx, size in
            var seed: UInt64 = 0x9E37_79B9
            var y: CGFloat = 0
            while y < size.height {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1
                let alpha = Double((seed >> 33) % 100) / 100.0
                var line = Path()
                line.move(to: CGPoint(x: 0, y: y))
                line.addLine(to: CGPoint(x: size.width, y: y))
                ctx.stroke(line, with: .color(Color.white.opacity(opacity * alpha)), lineWidth: 0.5)
                y += 1.5
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Shared controls

/// Gunmetal panel with a hairline silver rim; highlighted cards get a neon rim in `accent`.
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
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        content
            .padding(16)
            .background(shape.fill(BladesTheme.gunmetal))
            .overlay(
                shape.strokeBorder(
                    isHighlighted
                        ? AnyShapeStyle((accent ?? BladesTheme.emerald).opacity(0.9))
                        : AnyShapeStyle(LinearGradient(colors: [Color.white.opacity(0.22), Color.white.opacity(0.05)], startPoint: .top, endPoint: .bottom)),
                    lineWidth: isHighlighted ? 1.5 : 1
                )
            )
            .shadow(color: isHighlighted ? (accent ?? BladesTheme.emerald).opacity(0.28) : .clear, radius: 10)
    }
}

/// Tactile pill button; the primary style is filled with the blade colour.
public struct BladeActionButton: View {
    public let title: String
    public let systemImage: String
    public let accent: Color
    public let isPrimary: Bool
    public let isDisabled: Bool
    public let fillsWidth: Bool
    public let action: () -> Void

    public init(
        _ title: String,
        systemImage: String,
        accent: Color,
        isPrimary: Bool = true,
        isDisabled: Bool = false,
        fillsWidth: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.accent = accent
        self.isPrimary = isPrimary
        self.isDisabled = isDisabled
        self.fillsWidth = fillsWidth
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 14, weight: .semibold))
                Text(title)
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .lineLimit(1)
            }
            .foregroundStyle(isPrimary ? Color.black : BladesTheme.textPrimary)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: 44)
            .background(
                Capsule(style: .continuous)
                    .fill(isPrimary ? accent : Color.white.opacity(0.08))
                    .overlay(
                        Capsule(style: .continuous)
                            .fill(LinearGradient(colors: [Color.white.opacity(isPrimary ? 0.30 : 0.06), .clear], startPoint: .top, endPoint: .center))
                    )
            )
            .overlay(
                // Gradient rim (a specular highlight at the top) rather than a flat colour line.
                Capsule(style: .continuous)
                    .strokeBorder(
                        LinearGradient(colors: [Color.white.opacity(isPrimary ? 0.55 : 0.26), Color.white.opacity(isPrimary ? 0.15 : 0.06)],
                                       startPoint: .top, endPoint: .bottom),
                        lineWidth: 1
                    )
            )
            .opacity(isDisabled ? 0.45 : 1.0)
            .contentShape(Capsule())
        }
        .buttonStyle(BladePressStyle())
        .disabled(isDisabled)
    }
}

/// Subtle press-in feedback for touch.
public struct BladePressStyle: ButtonStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Section title used inside blades ("GRAPHICS", "SAVEPOINTS"…).
struct BladeSectionHeader: View {
    let title: String
    var trailing: String?

    var body: some View {
        HStack {
            Text(title)
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .foregroundStyle(BladesTheme.textSecondary)
            Spacer()
            if let trailing {
                Text(trailing)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(BladesTheme.textSecondary)
            }
        }
        .padding(.horizontal, 4)
        .accessibilityAddTraits(.isHeader)
    }
}

/// One tappable row: icon, title, optional detail, chevron.
struct BladeRow<Trailing: View>: View {
    let icon: String
    let tint: Color
    let title: String
    var subtitle: String?
    var isFocused = false
    let action: (() -> Void)?
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        let row = HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 32, height: 32)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(tint.opacity(0.16)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(BladesTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(minHeight: 52)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isFocused ? tint.opacity(0.14) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isFocused ? tint.opacity(0.8) : Color.clear, lineWidth: 1.5)
        )
        .contentShape(Rectangle())

        if let action {
            Button(action: action) { row }
                .buttonStyle(BladePressStyle())
        } else {
            row
        }
    }
}

extension BladeRow where Trailing == BladeChevron {
    init(icon: String, tint: Color, title: String, subtitle: String? = nil, isFocused: Bool = false, action: @escaping () -> Void) {
        self.init(icon: icon, tint: tint, title: title, subtitle: subtitle, isFocused: isFocused, action: action) { BladeChevron() }
    }
}

struct BladeChevron: View {
    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(BladesTheme.textSecondary)
            .accessibilityHidden(true)
    }
}

/// Group of rows on one gunmetal card, separated by hairlines.
struct BladeGroup<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 2) { content() }
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(BladesTheme.gunmetal))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(LinearGradient(colors: [Color.white.opacity(0.20), Color.white.opacity(0.04)], startPoint: .top, endPoint: .bottom), lineWidth: 1)
            )
    }
}

/// "Default" (silver) or "Custom" (emerald) marker for a per-game override.
struct OverrideBadge: View {
    let isCustom: Bool
    var defaultValue: String?

    var body: some View {
        Text(isCustom ? "Custom" : (defaultValue.map { "Default · \($0)" } ?? "Default"))
            .font(.system(size: 11, weight: .bold, design: .rounded))
            .foregroundStyle(isCustom ? Color.black : BladesTheme.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(isCustom ? BladesTheme.emerald : Color.white.opacity(0.10)))
            .accessibilityLabel(isCustom ? "Custom for this game" : "Uses the default\(defaultValue.map { ", \($0)" } ?? "")")
    }
}
