// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// Original clean-room palette for the Metal360 dashboard: a sunlit glossy "aero" look. Each hub has its own sky
/// over a shared reflective silver floor; content sits on smoky glass or on lime glass cards.
public enum BladesTheme {
    /// Dark backdrop for sheets presented over the dashboard.
    public static let canvasBackground = Color(hex: 0x0B0F0D)
    public static let panelBackground = Color(hex: 0x121714)
    public static let cardBackground = Color(hex: 0x182019)
    public static let cardBorder = Color.white.opacity(0.18)
    public static let textPrimary = Color.white
    public static let textSecondary = Color.white.opacity(0.80)

    /// Leaf green (Games, toggles); `emeraldGlow` is its sunlit highlight.
    public static let emerald = Color(hex: 0x5CC81A)
    public static let emeraldGlow = Color(hex: 0x8EE024)
    /// Sky cobalt (Saves).
    public static let cobalt = Color(hex: 0x3EA4F0)
    /// Aqua (Connect).
    public static let cyan = Color(hex: 0x2EC2D8)
    public static let violet = Color(hex: 0x9B8CFF)
    /// Warm amber (System accents).
    public static let amber = Color(hex: 0xF2B33D)
    public static let silver = Color(hex: 0xDCE2E8)

    /// Accent colour of each blade. `.home` is the Games blade (the dashboard's default).
    public static func accent(for blade: BladeTab) -> Color {
        switch blade {
        case .home, .games: return emerald
        case .saveStates: return cobalt
        case .splitScreen: return cyan
        case .settings: return amber
        }
    }

    /// Bright highlight of each blade colour, used where its glow peaks.
    public static func secondaryAccent(for blade: BladeTab) -> Color {
        switch blade {
        case .home, .games: return emeraldGlow
        case .saveStates: return Color(hex: 0xA3E4FF)
        case .splitScreen: return Color(hex: 0x9CF4FF)
        case .settings: return Color(hex: 0xFFD173)
        }
    }

    /// Sky of each hub, top to horizon.
    public static func sky(for blade: BladeTab) -> [Color] {
        switch blade {
        case .home, .games: return [Color(hex: 0x375718), Color(hex: 0x659528), Color(hex: 0xCFE799), Color(hex: 0xC7D8AC)]
        case .saveStates: return [Color(hex: 0x1D5EA8), Color(hex: 0x2F84D6), Color(hex: 0x3EA4F0), Color(hex: 0xA3E4FF)]
        case .splitScreen: return [Color(hex: 0x15738C), Color(hex: 0x1F9DB4), Color(hex: 0x2EC2D8), Color(hex: 0x9CF4FF)]
        case .settings: return [Color(hex: 0x4D5A68), Color(hex: 0x6E7F91), Color(hex: 0x8FA0B2), Color(hex: 0xDCE5EE)]
        }
    }

    /// Glossy fill for primary buttons and play discs, darkest at the foot.
    public static func jewelFill(_ accent: Color) -> LinearGradient {
        LinearGradient(colors: jewelStops(accent), startPoint: .top, endPoint: .bottom)
    }

    /// The gel colours behind `jewelFill`, lightest first.
    static func jewelStops(_ accent: Color) -> [Color] {
        switch accent {
        case emerald: return [Color(hex: 0x9AE62E), Color(hex: 0x4FA816), Color(hex: 0x2F730B)]
        case cobalt: return [Color(hex: 0x5CB8FF), Color(hex: 0x1D5EA8)]
        case cyan: return [Color(hex: 0x4FDCEB), Color(hex: 0x12708A)]
        case amber: return [Color(hex: 0xFFC757), Color(hex: 0xB9760F)]
        default: return [accent, accent.opacity(0.75)]
        }
    }

    /// The open blade's tab across its width: gel rounded like the spines, brightest down the middle.
    static func tabGel(_ accent: Color) -> Gradient {
        let stops = jewelStops(accent)
        let light = stops[0], dark = stops[stops.count - 1]
        return Gradient(stops: [
            .init(color: dark, location: 0),
            .init(color: light, location: 0.5),
            .init(color: dark, location: 1),
        ])
    }

    /// Text on a `jewelFill`. White everywhere; the drop shadow from `aeroText()` keeps it legible on the bright tops.
    public static func onJewel(_ accent: Color) -> Color { .white }

    /// Floor seen past the sky's edge: the same reflective silver everywhere.
    public static let obsidian = Color(hex: 0x63666B)

    /// Closed-blade face across its width: moulded pearl-silver plastic, rounded like a cylinder,
    /// with the specular highlight running down the middle.
    public static let spineMetal = Gradient(stops: [
        .init(color: Color(hex: 0x9DA4AC), location: 0.00),
        .init(color: Color(hex: 0xCFD5DB), location: 0.24),
        .init(color: Color(hex: 0xEEF1F4), location: 0.44),
        .init(color: Color(hex: 0xFBFCFD), location: 0.52),
        .init(color: Color(hex: 0xEEF1F4), location: 0.60),
        .init(color: Color(hex: 0xCFD5DB), location: 0.80),
        .init(color: Color(hex: 0x9DA4AC), location: 1.00),
    ])

    /// The recessed shadow groove between neighbouring blades, from the face into the gap.
    public static let spineGroove = Gradient(colors: [Color(hex: 0x2E3338), Color(hex: 0x161A1E)])

    /// Smoky translucent glass behind lists and cards; the sky and floor tint it from behind.
    public static let gunmetal = LinearGradient(
        colors: [Color(hex: 0x18222A).opacity(0.84), Color(hex: 0x18222A).opacity(0.80)],
        startPoint: .top,
        endPoint: .bottom
    )

    /// Glass rim: a bright top edge fading down the sides.
    public static let hairline = LinearGradient(
        colors: [Color.white.opacity(0.65), Color.white.opacity(0.10)],
        startPoint: .top,
        endPoint: .bottom
    )

    /// Lime glass card: a sunlit chartreuse top deepening into a dark forest-green footer band for the title.
    /// Used for every game card, so a library reads as one set; real cover art is drawn over it.
    public static func coverGradient(for gameID: String) -> LinearGradient {
        LinearGradient(stops: [
            .init(color: Color(hex: 0xEAFE9D), location: 0.00),
            .init(color: Color(hex: 0xAAE440), location: 0.24),
            .init(color: Color(hex: 0xA5E52F), location: 0.46),
            .init(color: Color(hex: 0x77AB23), location: 0.66),
            .init(color: Color(hex: 0x304316), location: 0.78),
            .init(color: Color(hex: 0x172309), location: 1.00),
        ], startPoint: .top, endPoint: .bottom)
    }

    /// Glyph for a game without cover art, picked from its ID so each placeholder differs.
    static func placeholderSymbol(for gameID: String) -> String {
        let symbols = ["opticaldisc.fill", "gamecontroller.fill", "cube.fill", "sparkles", "music.note"]
        let hash = abs(gameID.unicodeScalars.reduce(5381) { (($0 << 5) &+ $0) &+ Int($1.value) })
        return symbols[hash % symbols.count]
    }

    /// The dashboard's one typeface: Avenir Next, the humanist sans of the 2008 era, built into iOS and macOS.
    /// Fixed size like the `.system(size:)` calls it replaces.
    static func font(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        let face: String
        switch weight {
        case .ultraLight, .thin, .light: face = "UltraLight"
        case .medium: face = "Medium"
        case .semibold: face = "DemiBold"
        case .bold: face = "Bold"
        case .heavy, .black: face = "Heavy"
        default: face = "Regular"
        }
        return .custom("AvenirNext-\(face)", fixedSize: size)
    }
}

/// Turns a view away from the viewer about a vertical edge, faking perspective with an affine shear and squash.
/// Positive `amount` keeps the leading edge and sends the trailing edge into the distance; negative mirrors it.
/// Affine on purpose: unlike `rotation3DEffect`, it renders the same in snapshots as on screen.
struct AeroTurn: GeometryEffect {
    var amount: CGFloat
    var animatableData: CGFloat {
        get { amount }
        set { amount = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        let k = min(abs(amount), 1.4)
        let sx = 1 - 0.16 * k
        let sy = 1 - 0.07 * k
        let rise = -0.09 * amount
        let x0 = amount >= 0 ? 0 : size.width
        // x' = x0 + sx (x - x0);  y' = mid + sy (y - mid) + rise (x - x0)
        return ProjectionTransform(CGAffineTransform(a: sx, b: rise, c: 0, d: sy,
                                                     tx: (1 - sx) * x0, ty: (1 - sy) * size.height / 2 - rise * x0))
    }
}

extension Color {
    /// `0xRRGGBB` in sRGB.
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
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

    /// Panorama hub title: set lowercase and light, like a phone hub header.
    public var hubTitle: String { dashboardTitle.lowercased() }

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

/// A closed blade: a sheet of metal of constant width, bent so both long edges follow the same curve.
/// `curve > 0` bows the middle to the right (the left-hand stack), `curve < 0` to the left (the right-hand stack),
/// so neighbouring spines nest edge to edge when laid out with `spacing: -abs(curve)`.
public struct BladeSpineShape: Shape {
    public var curve: CGFloat

    public init(curve: CGFloat) {
        self.curve = curve
    }

    public func path(in rect: CGRect) -> Path {
        let c = max(-rect.width * 0.45, min(curve, rect.width * 0.45))
        let left = c > 0 ? rect.minX : rect.minX - c
        let right = c > 0 ? rect.maxX - c : rect.maxX
        var path = Path()
        path.move(to: CGPoint(x: left, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: left, y: rect.maxY), control: CGPoint(x: left + 2 * c, y: rect.midY))
        path.addLine(to: CGPoint(x: right, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: right, y: rect.minY), control: CGPoint(x: right + 2 * c, y: rect.midY))
        path.closeSubpath()
        return path
    }
}

/// Only the edge of `BladeSpineShape` that faces the open blade, for the neon glow and the specular lip.
public struct BladeSpineEdge: Shape {
    public var curve: CGFloat

    public init(curve: CGFloat) {
        self.curve = curve
    }

    public func path(in rect: CGRect) -> Path {
        let c = max(-rect.width * 0.45, min(curve, rect.width * 0.45))
        let x = c > 0 ? rect.maxX - c : rect.minX - c
        var path = Path()
        path.move(to: CGPoint(x: x, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: x, y: rect.maxY), control: CGPoint(x: x + 2 * c, y: rect.midY))
        return path
    }
}

/// The open blade: both long edges curve inwards to meet the closed spines on either side.
public struct CurvedBladePanel: InsettableShape {
    public var curve: CGFloat
    var inset: CGFloat = 0

    public init(curve: CGFloat) {
        self.curve = curve
    }

    public func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: inset, dy: inset)
        let c = min(curve, r.width * 0.2)
        var path = Path()
        path.move(to: CGPoint(x: r.minX, y: r.minY))
        path.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        path.addQuadCurve(to: CGPoint(x: r.maxX, y: r.maxY), control: CGPoint(x: r.maxX - 2 * c, y: r.midY))
        path.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        path.addQuadCurve(to: CGPoint(x: r.minX, y: r.minY), control: CGPoint(x: r.minX + 2 * c, y: r.midY))
        path.closeSubpath()
        return path
    }

    public func inset(by amount: CGFloat) -> CurvedBladePanel {
        var copy = self
        copy.inset += amount
        return copy
    }
}

/// Shading that follows a `BladeSpineShape` bend. Each scanline, from the outer edge to the edge facing the
/// open blade: `outer` points of plain edge colour (the part tucked under the screen edge), the rounded
/// `gradient` face, then a `groove` of recessed shadow at the lip.
struct CurvedMetalFill: View {
    let curve: CGFloat
    let gradient: Gradient
    var groove: CGFloat = 0
    var outer: CGFloat = 0

    var body: some View {
        Canvas { ctx, size in
            let c = max(-size.width * 0.45, min(curve, size.width * 0.45))
            let band = size.width - abs(c)
            let face = max(band - groove - outer, 1)
            let base: CGFloat = c > 0 ? 0 : -c
            // The left-hand stack faces the open blade on its right, the right-hand stack on its left.
            let edge = gradient.stops.first?.color ?? .gray
            let grooveStops = c > 0 ? BladesTheme.spineGroove : Gradient(stops: BladesTheme.spineGroove.stops.reversed().map { .init(color: $0.color, location: 1 - $0.location) })
            var y: CGFloat = 0
            while y < size.height {
                let t = y / max(size.height, 1)
                let x = base + c * 4 * t * (1 - t)
                let (outerX, faceX, grooveX) = c > 0 ? (x, x + outer, x + outer + face) : (x + groove + face, x + groove, x)
                if outer > 0 { ctx.fill(Path(CGRect(x: outerX, y: y, width: outer, height: 2.5)), with: .color(edge)) }
                ctx.fill(Path(CGRect(x: faceX, y: y, width: face, height: 2.5)),
                         with: .linearGradient(gradient, startPoint: CGPoint(x: faceX, y: y), endPoint: CGPoint(x: faceX + face, y: y)))
                if groove > 0 {
                    ctx.fill(Path(CGRect(x: grooveX, y: y, width: groove, height: 2.5)),
                             with: .linearGradient(grooveStops, startPoint: CGPoint(x: grooveX, y: y), endPoint: CGPoint(x: grooveX + groove, y: y)))
                }
                y += 2
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A thin crescent that sags in the middle and tapers to points at both ends: the glowing hub underline.
public struct GlowArc: Shape {
    public var thickness: CGFloat

    public init(thickness: CGFloat = 2.5) {
        self.thickness = thickness
    }

    public func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY), control: CGPoint(x: rect.midX, y: rect.minY + 2 * rect.height))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.minY),
                          control: CGPoint(x: rect.midX, y: rect.minY + 2 * max(rect.height - thickness, 0)))
        path.closeSubpath()
        return path
    }
}

/// Glossy underline arc under the active hub title: white-hot in the middle, tinted towards the tips.
struct HubUnderline: View {
    let blade: BladeTab

    var body: some View {
        let glow = BladesTheme.secondaryAccent(for: blade)
        GlowArc(thickness: 2.8)
            .fill(LinearGradient(colors: [glow.opacity(0.2), Color.white, glow, glow.opacity(0.15)], startPoint: .leading, endPoint: .trailing))
            .shadow(color: glow.opacity(0.9), radius: 4)
            .shadow(color: .black.opacity(0.25), radius: 1, y: 1)
            .frame(height: 7)
            .accessibilityHidden(true)
    }
}

extension View {
    /// The soft drop shadow that keeps white text legible on a bright sky.
    func aeroText() -> some View {
        shadow(color: .black.opacity(0.35), radius: 2, x: 0, y: 1)
    }

    /// Smoky translucent glass with a glossy top strip and a bright rim, in tight `cornerRadius` corners.
    func aeroGlass(cornerRadius: CGFloat = 6) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return background {
            ZStack {
                shape.fill(BladesTheme.gunmetal)
                shape.fill(LinearGradient(stops: [
                    .init(color: Color.white.opacity(0.16), location: 0),
                    .init(color: Color.white.opacity(0.05), location: 0.42),
                    .init(color: .clear, location: 0.43),
                ], startPoint: .top, endPoint: .bottom))
            }
        }
        .overlay(shape.strokeBorder(BladesTheme.hairline, lineWidth: 1))
        .shadow(color: .black.opacity(0.22), radius: 8, y: 4)
    }

    /// A faded mirror image of this view on the floor just below it (drawn outside its frame; leave room under it).
    func floorReflection(depth: CGFloat = 0.28, opacity: Double = 0.32) -> some View {
        overlay {
            GeometryReader { geo in
                self
                    .scaleEffect(x: 1, y: -1)
                    .blur(radius: 1)
                    .mask(LinearGradient(stops: [
                        .init(color: Color.white.opacity(opacity), location: 0),
                        .init(color: .clear, location: depth),
                    ], startPoint: .top, endPoint: .bottom))
                    .offset(y: geo.size.height + 2)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// Positions of the floating orbs and rings, in unit coordinates of the sky, deterministic so frames match.
private struct AeroBubble {
    let x: CGFloat, y: CGFloat, r: CGFloat, kind: Int, depth: CGFloat

    static let field: [AeroBubble] = {
        var seed: UInt64 = 0x5EED_A3B0
        func next() -> CGFloat {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return CGFloat((seed >> 33) % 10_000) / 10_000
        }
        return (0..<34).map { _ in
            AeroBubble(x: next() * 1.6 - 0.1, y: next() * 0.95, r: 0.015 + pow(next(), 2) * 0.11, kind: Int(next() * 4), depth: 0.3 + next() * 0.9)
        }
    }()
}

/// The dashboard world: a sunlit sky in the hub's colours with glowing orbs and thin rings drifting with parallax,
/// a curved horizon, and a glossy silver floor etched with concentric ripple rings.
struct AeroBackdrop: View {
    let blade: BladeTab
    /// Height of the floor's crest, as a fraction of the view's height.
    let horizon: CGFloat
    /// Sideways shift (points) for the parallax layers.
    let parallax: CGFloat

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let crest = size.height * horizon
            let sky = BladesTheme.sky(for: blade)
            let glow = BladesTheme.secondaryAccent(for: blade)
            ZStack(alignment: .topLeading) {
                LinearGradient(stops: [
                    .init(color: sky[0], location: 0),
                    .init(color: sky[1], location: horizon * 0.42),
                    .init(color: sky[2], location: horizon * 0.82),
                    .init(color: sky[3], location: horizon),
                ], startPoint: .top, endPoint: .bottom)
                // Sun low on the right of the horizon, and a pale haze on the left.
                RadialGradient(colors: [sky[3].opacity(0.95), sky[3].opacity(0.35), .clear],
                               center: UnitPoint(x: 0.92, y: horizon * 0.95), startRadius: 0, endRadius: size.width * 0.75)
                RadialGradient(colors: [Color.white.opacity(0.28), .clear],
                               center: UnitPoint(x: 0.0, y: horizon * 0.55), startRadius: 0, endRadius: size.width * 0.6)

                Canvas { ctx, canvas in
                    for b in AeroBubble.field {
                        let r = b.r * max(canvas.width, canvas.height)
                        let span = canvas.width * 1.6
                        var x = (b.x * canvas.width + parallax * b.depth).truncatingRemainder(dividingBy: span)
                        if x < -canvas.width * 0.3 { x += span }
                        let c = CGPoint(x: x, y: b.y * crest)
                        let disc = Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
                        switch b.kind {
                        case 0:  // soft light orb
                            ctx.fill(disc, with: .radialGradient(Gradient(colors: [Color.white.opacity(0.22), Color.white.opacity(0.06), .clear]),
                                                                 center: c, startRadius: 0, endRadius: r))
                        case 1:  // translucent bubble with a rim
                            ctx.fill(disc, with: .color(glow.opacity(0.10)))
                            ctx.stroke(disc, with: .color(Color.white.opacity(0.22)), lineWidth: 1.2)
                        case 2:  // concentric rings
                            for k in 0..<3 {
                                let rr = r * (1 - CGFloat(k) * 0.28)
                                ctx.stroke(Path(ellipseIn: CGRect(x: c.x - rr, y: c.y - rr, width: 2 * rr, height: 2 * rr)),
                                           with: .color(Color.white.opacity(0.16 - Double(k) * 0.03)), lineWidth: k == 0 ? 2 : 1)
                            }
                        default:  // faint filled disc
                            ctx.fill(disc, with: .color(Color.white.opacity(0.07)))
                        }
                    }
                }

                AeroFloor(crest: crest, size: size, parallax: parallax)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Glossy silver floor below a gently curved horizon, with etched ripple rings and a lit crest.
private struct AeroFloor: View {
    let crest: CGFloat
    let size: CGSize
    let parallax: CGFloat

    var body: some View {
        let sag = max(size.height * 0.035, 14)
        let floor = Path { p in
            p.move(to: CGPoint(x: 0, y: crest + sag))
            p.addQuadCurve(to: CGPoint(x: size.width, y: crest + sag), control: CGPoint(x: size.width * 0.5, y: crest - sag))
            p.addLine(to: CGPoint(x: size.width, y: size.height))
            p.addLine(to: CGPoint(x: 0, y: size.height))
            p.closeSubpath()
        }
        let rim = Path { p in
            p.move(to: CGPoint(x: 0, y: crest + sag))
            p.addQuadCurve(to: CGPoint(x: size.width, y: crest + sag), control: CGPoint(x: size.width * 0.5, y: crest - sag))
        }
        let depth = size.height - crest
        return ZStack(alignment: .topLeading) {
            floor.fill(LinearGradient(stops: [
                .init(color: Color(hex: 0x63666B), location: 0),
                .init(color: Color(hex: 0xB3BCC3), location: 0.34),
                .init(color: Color(hex: 0xA7AEB8), location: 0.68),
                .init(color: Color(hex: 0x8B949E), location: 1),
            ], startPoint: UnitPoint(x: 0.5, y: (crest - sag) / max(size.height, 1)), endPoint: .bottom))
            // Mirror sheen across the left of the floor.
            floor.fill(RadialGradient(colors: [Color.white.opacity(0.35), .clear],
                                      center: UnitPoint(x: 0.18, y: (crest + depth * 0.55) / max(size.height, 1)),
                                      startRadius: 0, endRadius: size.width * 0.55))
            // Ripple rings in the lower right, flattened by perspective.
            Canvas { ctx, _ in
                ctx.clip(to: floor)
                let center = CGPoint(x: size.width * 0.8 + parallax * 0.15, y: crest + depth * 0.82)
                for k in 1...7 {
                    let rx = CGFloat(k) * max(size.width, 320) * 0.07
                    let ry = rx * 0.3
                    let ring = Path(ellipseIn: CGRect(x: center.x - rx, y: center.y - ry, width: 2 * rx, height: 2 * ry))
                    ctx.stroke(ring, with: .color(Color.white.opacity(0.34 - Double(k) * 0.03)), lineWidth: 1.4)
                    ctx.stroke(ring.offsetBy(dx: 0, dy: 1.4), with: .color(Color.black.opacity(0.08)), lineWidth: 1)
                }
            }
            // Shadow just under the crest, then the lit rim of the horizon.
            floor.fill(LinearGradient(colors: [Color.black.opacity(0.22), .clear],
                                      startPoint: UnitPoint(x: 0.5, y: (crest - sag) / max(size.height, 1)),
                                      endPoint: UnitPoint(x: 0.5, y: (crest + sag + 30) / max(size.height, 1))))
            rim.stroke(Color.white.opacity(0.75), lineWidth: 1.5)
                .shadow(color: Color.white.opacity(0.8), radius: 6)
        }
    }
}

/// Large tilted glossy clip-art glyph with its reflection below, as on the lime game cards.
struct AeroGlyph: View {
    let symbol: String
    let size: CGFloat
    var tilt: Double = -8

    var body: some View {
        let glyph = Image(systemName: symbol)
            .font(.system(size: size, weight: .bold))
            .foregroundStyle(LinearGradient(stops: [
                .init(color: Color(hex: 0xFEFFF9), location: 0),
                .init(color: Color(hex: 0xFBFFF0), location: 0.55),
                .init(color: Color(hex: 0xD9F28A).opacity(0.85), location: 0.8),
                .init(color: Color(hex: 0xADE11D).opacity(0.65), location: 1),
            ], startPoint: .top, endPoint: .bottom))
            .rotationEffect(.degrees(tilt))
        // The reflection hangs below without taking layout space, so the glyph itself centres in its container.
        glyph.shadow(color: .black.opacity(0.28), radius: 5, y: 4)
            .overlay(alignment: .bottom) {
                glyph
                    .scaleEffect(x: 1, y: -1)
                    .opacity(0.22)
                    .mask(LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .center))
                    .frame(height: size * 0.42, alignment: .top)
                    .clipped()
                    .alignmentGuide(.bottom) { _ in -size * 0.04 }
            }
            .accessibilityHidden(true)
    }
}

/// Faint rings and orbs inside a lime card, like light caught in the glass.
struct CardBokeh: View {
    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height)
            let spots: [(CGFloat, CGFloat, CGFloat, Bool)] = [
                (0.12, 0.18, 0.09, true), (0.86, 0.12, 0.07, false), (0.78, 0.48, 0.12, true),
                (0.2, 0.62, 0.06, false), (0.5, 0.08, 0.05, true), (0.95, 0.7, 0.05, false),
            ]
            for (x, y, r, ring) in spots {
                let rr = r * s
                let rect = CGRect(x: x * size.width - rr, y: y * size.height - rr, width: 2 * rr, height: 2 * rr)
                if ring {
                    ctx.stroke(Path(ellipseIn: rect), with: .color(Color.white.opacity(0.22)), lineWidth: 1.2)
                } else {
                    ctx.fill(Path(ellipseIn: rect), with: .color(Color.white.opacity(0.14)))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Small wordmark: a lime core inside a silver orbit, then "METAL360".
struct Metal360Emblem: View {
    var body: some View {
        HStack(spacing: 8) {
            ZStack {
                Circle()
                    .fill(RadialGradient(colors: [Color.white, BladesTheme.emeraldGlow, Color(hex: 0x2E7D0E)],
                                         center: UnitPoint(x: 0.35, y: 0.3), startRadius: 0, endRadius: 6))
                    .frame(width: 10, height: 10)
                Ellipse()
                    .stroke(Color.white, lineWidth: 1.3)
                    .frame(width: 22, height: 7)
                    .rotationEffect(.degrees(-16))
            }
            .frame(width: 22, height: 14)
            Text("METAL360")
                .font(BladesTheme.font(12, .heavy))
                .tracking(2.4)
                .foregroundStyle(Color.white)
        }
        .aeroText()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Metal360")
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

/// Smoky glass panel; highlighted cards get a rim in `accent`.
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
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        content
            .padding(16)
            .aeroGlass()
            .overlay {
                if isHighlighted {
                    shape.strokeBorder((accent ?? BladesTheme.emerald), lineWidth: 1.5)
                        .shadow(color: (accent ?? BladesTheme.emerald).opacity(0.6), radius: 6)
                }
            }
    }
}

/// Glossy rounded button: the primary style is a coloured gel with a glass highlight across its top half.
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
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 14, weight: .bold))
                Text(title)
                    .font(BladesTheme.font(15, .bold))
                    .lineLimit(1)
            }
            .foregroundStyle(Color.white)
            .aeroText()
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: 44)
            .background {
                ZStack {
                    shape.fill(isPrimary ? AnyShapeStyle(BladesTheme.jewelFill(accent)) : AnyShapeStyle(BladesTheme.gunmetal))
                    // Glass highlight: a bright gel across the top half with a crisp lower edge.
                    shape.fill(LinearGradient(stops: [
                        .init(color: Color.white.opacity(isPrimary ? 0.58 : 0.18), location: 0),
                        .init(color: Color.white.opacity(isPrimary ? 0.08 : 0.04), location: 0.45),
                        .init(color: .clear, location: 0.46),
                    ], startPoint: .top, endPoint: .bottom))
                }
            }
            .overlay(shape.strokeBorder(LinearGradient(colors: [Color.white.opacity(0.75), Color.white.opacity(0.18)],
                                                       startPoint: .top, endPoint: .bottom), lineWidth: 1))
            .shadow(color: .black.opacity(0.28), radius: 5, y: 3)
            .opacity(isDisabled ? 0.45 : 1.0)
            .contentShape(shape)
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

/// Section title used inside blades ("Graphics", "Savepoints"…): a small glass tab, legible over sky and floor alike.
struct BladeSectionHeader: View {
    let title: String
    var trailing: String?

    var body: some View {
        HStack {
            tab(title, weight: .bold)
            Spacer()
            if let trailing { tab(trailing, weight: .semibold) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    /// Plain white type with a firm drop shadow and a soft glow, readable over both sky and silver floor.
    private func tab(_ text: String, weight: Font.Weight) -> some View {
        Text(text)
            .font(BladesTheme.font(15, weight))
            .foregroundStyle(Color.white)
            .shadow(color: .black.opacity(0.55), radius: 1, y: 1)
            .shadow(color: .black.opacity(0.35), radius: 6)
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
        let tile = RoundedRectangle(cornerRadius: 5, style: .continuous)
        let row = HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.white)
                .aeroText()
                .frame(width: 32, height: 32)
                .background(tile.fill(BladesTheme.jewelFill(tint)))
                .overlay(tile.fill(LinearGradient(stops: [.init(color: Color.white.opacity(0.35), location: 0),
                                                          .init(color: .clear, location: 0.5)],
                                                  startPoint: .top, endPoint: .bottom)))
                .overlay(tile.strokeBorder(Color.white.opacity(0.35), lineWidth: 0.75))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(BladesTheme.font(15, .semibold))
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
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isFocused ? tint.opacity(0.22) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(isFocused ? tint : Color.clear, lineWidth: 1.5)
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

/// Group of rows on one smoky glass panel.
struct BladeGroup<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 2) { content() }
            .padding(6)
            .aeroGlass()
    }
}

/// "Default" (glass) or "Custom" (green gel) marker for a per-game override.
struct OverrideBadge: View {
    let isCustom: Bool
    var defaultValue: String?

    var body: some View {
        Text(isCustom ? "Custom" : (defaultValue.map { "Default · \($0)" } ?? "Default"))
            .font(BladesTheme.font(11, .bold))
            .foregroundStyle(isCustom ? Color.white : BladesTheme.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(isCustom ? AnyShapeStyle(BladesTheme.jewelFill(BladesTheme.emerald)) : AnyShapeStyle(Color.white.opacity(0.12))))
            .accessibilityLabel(isCustom ? "Custom for this game" : "Uses the default\(defaultValue.map { ", \($0)" } ?? "")")
    }
}

/// Two columns side by side on widescreen blades, one column on phones.
struct BladeColumns<Leading: View, Trailing: View>: View {
    let isWide: Bool
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        if isWide {
            HStack(alignment: .top, spacing: 18) {
                VStack(alignment: .leading, spacing: 18) { leading() }
                    .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 18) { trailing() }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            VStack(alignment: .leading, spacing: 18) {
                leading()
                trailing()
            }
        }
    }
}
