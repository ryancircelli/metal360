// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// Original clean-room palette for the Metal360 dashboard: a sunlit glossy "aero" look. Each hub has its own sky
/// over a shared reflective silver floor; content sits on frosted pearl glass or on lime glass cards.
public enum BladesTheme {
    /// Dark backdrop for sheets presented over the dashboard.
    public static let canvasBackground = Color(hex: 0x0B0F0D)
    public static let panelBackground = Color(hex: 0x121714)
    public static let cardBackground = Color(hex: 0x182019)
    public static let cardBorder = adaptive(dark: Color.white.opacity(0.18), light: Color(hex: 0x1A2E42).opacity(0.16))
    /// Recessed well for logs and URLs: dark over the sky, milky white inside pearl glass.
    static let well = adaptive(dark: Color.black.opacity(0.55), light: Color.white.opacity(0.62))
    /// Etched groove between rows on pearl glass; `GlassDivider` lays a white highlight under it.
    public static let panelDivider = Color(hex: 0x1A2E42).opacity(0.12)
    /// Body text. White over the sky (dark appearance); deep slate ink inside frosted pearl glass, which switches
    /// its contents to the light appearance.
    public static let textPrimary = adaptive(dark: .white, light: panelTextPrimary)
    public static let textSecondary = adaptive(dark: Color.white.opacity(0.80), light: panelTextSecondary)

    /// Ink on frosted pearl glass and pearl-chrome buttons: about 15:1 and 7.5:1 on the glass.
    public static let panelTextPrimary = Color(hex: 0x13202C)
    public static let panelTextSecondary = Color(hex: 0x3D5164)

    /// `light` in the light appearance, else `dark`; SwiftUI resolves it against the view's `colorScheme`.
    static func adaptive(dark: Color, light: Color) -> Color {
        #if canImport(UIKit)
        Color(UIColor { $0.userInterfaceStyle == .light ? UIColor(light) : UIColor(dark) })
        #else
        Color(NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .aqua ? NSColor(light) : NSColor(dark) })
        #endif
    }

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

    /// Accent-coloured text: the accent over the sky, a deep shade of it (at least 4.5:1) inside pearl glass.
    static func accentInk(_ accent: Color) -> Color {
        let deep: Color
        switch accent {
        case emerald: deep = Color(hex: 0x2F730B)
        case cobalt: deep = Color(hex: 0x1D5EA8)
        case cyan: deep = Color(hex: 0x0E5F75)
        case amber: deep = Color(hex: 0x8A5508)
        default: deep = panelTextPrimary
        }
        return adaptive(dark: accent, light: deep)
    }

    /// Text on a `jewelFill`. White everywhere; the drop shadow from `aeroText()` keeps it legible on the bright tops.
    public static func onJewel(_ accent: Color) -> Color { .white }

    /// Floor seen past the sky's edge: the same reflective silver everywhere.
    public static let obsidian = Color(hex: 0x63666B)

    /// Frosted pearl glass behind lists and cards: milky white to cool pearl, the sky faintly showing through.
    public static let frostedPearl = LinearGradient(stops: [
        .init(color: Color.white.opacity(0.84), location: 0),
        .init(color: Color(hex: 0xEAF1F7).opacity(0.76), location: 0.5),
        .init(color: Color(hex: 0xD5E1EC).opacity(0.82), location: 1),
    ], startPoint: .top, endPoint: .bottom)

    /// Inner specular rim of the glass: bright at the top, softer down the sides.
    public static let hairline = LinearGradient(
        colors: [Color.white.opacity(0.92), Color.white.opacity(0.45)],
        startPoint: .top,
        endPoint: .bottom
    )

    /// Outer cool steel edge of a glass panel.
    static let glassEdge = Color(hex: 0x2B4359).opacity(0.28)

    /// Pearl-chrome secondary button: two-tier wet gloss split at the middle.
    static let pearlChrome = LinearGradient(stops: [
        .init(color: Color(hex: 0xFFFFFF), location: 0),
        .init(color: Color(hex: 0xEFF4F8), location: 0.45),
        .init(color: Color(hex: 0xD5E0EA), location: 0.50),
        .init(color: Color(hex: 0xE4ECF3), location: 1),
    ], startPoint: .top, endPoint: .bottom)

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

    /// The hub `delta` steps on from `index` among `count` hubs. The hubs run in a line and stop at both ends.
    static func clampedIndex(_ index: Int, by delta: Int, count: Int) -> Int {
        min(max(index + delta, 0), max(count - 1, 0))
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

// MARK: - Blade rig (widescreen)

/// One hub's open-blade colours: the luminous folder tab, the deeper sheet (hood, lips, shelf), and dark ink for the tab label.
struct BladeSheetColors {
    let tab: [Color]
    let sheet: [Color]
    let ink: Color
}

extension BladesTheme {
    static func sheet(for blade: BladeTab) -> BladeSheetColors {
        switch blade {
        case .home, .games:
            return .init(tab: [Color(hex: 0xC4F598), Color(hex: 0x9EE855)], sheet: [Color(hex: 0x3F9A1F), Color(hex: 0x2A6E12)], ink: Color(hex: 0x1F4A0A))
        case .saveStates:
            return .init(tab: [Color(hex: 0xD6ECFF), Color(hex: 0x9CCFF5)], sheet: [Color(hex: 0x2C6FB5), Color(hex: 0x1D5296)], ink: Color(hex: 0x0F3556))
        case .splitScreen:
            return .init(tab: [Color(hex: 0xC8F6F9), Color(hex: 0x86DEE8)], sheet: [Color(hex: 0x1C8499), Color(hex: 0x136577)], ink: Color(hex: 0x0B4650))
        case .settings:
            return .init(tab: [Color(hex: 0xF6ECCF), Color(hex: 0xDCC592)], sheet: [Color(hex: 0x86764C), Color(hex: 0x5E5236)], ink: Color(hex: 0x4A3A12))
        }
    }

    /// Closed-blade face across its visible strip: matte pearl white to silver.
    static let pearl = Gradient(stops: [
        .init(color: Color(hex: 0xAEB5BC), location: 0),
        .init(color: Color(hex: 0xF2F4F6), location: 0.3),
        .init(color: Color(hex: 0xD4D9DE), location: 0.75),
        .init(color: Color(hex: 0xAEB5BC), location: 1),
    ])

    /// Recessed shadow where a nearer blade overlaps, from the open face into the deepest point under the overlap.
    static let groove = Gradient(colors: [Color(hex: 0x3A4046).opacity(0), Color(hex: 0x3A4046), Color(hex: 0x14181C)])
}

/// The live position of the dashboard's hub pager, in hubs: 0 is games and 3 is system, fractional mid-swipe,
/// and past either end while the pager rubber-bands. Only the layers that slide with it read `progress`, so a
/// swipe moves cached layers by GPU offset without re-running the dashboard, its cards or the backdrop drawing.
@MainActor @Observable
final class HubScroll {
    var progress: CGFloat = 0
}

/// `content` slid sideways by `factor` of the pager's travel away from hub `rest`, at most `limit` points either way.
struct ScrollShifted<Content: View>: View {
    let scroll: HubScroll?
    let rest: Int
    let width: CGFloat
    let factor: CGFloat
    let limit: CGFloat
    let content: Content

    var body: some View {
        let travel = ((scroll?.progress ?? CGFloat(rest)) - CGFloat(rest)) * width
        content.offset(x: min(max(-travel * factor, -limit), limit))
    }
}

extension View {
    func scrollShifted(_ scroll: HubScroll?, rest: Int, width: CGFloat, by factor: CGFloat, limit: CGFloat = .infinity) -> some View {
        ScrollShifted(scroll: scroll, rest: rest, width: width, factor: factor, limit: limit, content: self)
    }
}

/// The geometry of the widescreen blades, in full-screen points.
///
/// The open blade is a well between two bowed inner edges. Every blade, open or closed, is a sheet whose
/// outer edge sits `lip + depth × strip` out from the well, and steps out by `tab` into a folder tab over a
/// band of rows. Blades further from the open one have their tab lower down, so the tabs fall in a waterfall.
struct BladeRig: Equatable {
    enum Side { case left, right }

    let size: CGSize
    let safe: EdgeInsets
    let leftCount: Int
    let rightCount: Int
    let roomy: Bool
    let hasFooter: Bool

    var strip: CGFloat { roomy ? 46 : 36 }
    var tab: CGFloat { (strip * 0.68).rounded() }
    var lip: CGFloat { strip - tab }
    var bow: CGFloat { roomy ? 16 : 10 }
    var groove: CGFloat { roomy ? 6 : 5 }
    var shoulder: CGFloat { roomy ? 26 : 18 }
    /// Bottom of the header hood across the top of the open blade.
    var hood: CGFloat { safe.top + (roomy ? 104 : 58) }
    /// Height of the shelf along the bottom of the open blade.
    var shelf: CGFloat { safe.bottom + (hasFooter ? 40 : 16) }

    private func edgePad(_ side: Side) -> CGFloat { 6 + (side == .left ? safe.leading : safe.trailing) * 0.4 }
    var leftBase: CGFloat { edgePad(.left) + lip + tab + CGFloat(leftCount) * strip }
    var rightBase: CGFloat { edgePad(.right) + lip + (rightCount > 0 ? tab : 0) + CGFloat(rightCount) * strip }

    private func sag(_ y: CGFloat) -> CGFloat {
        let t = y / max(size.height, 1)
        return bow * 4 * t * (1 - t)
    }

    /// The well's edge on `side` at height `y`; both edges bow in towards the middle of the screen.
    func edge(_ side: Side, _ y: CGFloat) -> CGFloat {
        side == .left ? leftBase + sag(y) : size.width - rightBase - sag(y)
    }

    func tabTop(depth: Int) -> CGFloat { hood - shoulder * 0.5 + CGFloat(depth) * size.height * 0.035 }
    func tabBottom(depth: Int) -> CGFloat { size.height * 0.66 + CGFloat(depth) * size.height * 0.06 }

    /// 0 to 1: how far blade `depth` has stepped out into its tab at height `y`, with rounded shoulders.
    func tabAmount(depth: Int, y: CGFloat) -> CGFloat {
        func smooth(_ x: CGFloat) -> CGFloat {
            let c = min(max(x, 0), 1)
            return c * c * (3 - 2 * c)
        }
        return smooth((y - tabTop(depth: depth)) / shoulder) * (1 - smooth((y - tabBottom(depth: depth)) / shoulder))
    }

    /// Outer edge of blade `depth` (0 is the open blade, which has its tab on the left only).
    func outer(_ side: Side, depth: Int, y: CGFloat) -> CGFloat {
        let stepsOut = side == .left || depth > 0
        let step = lip + CGFloat(depth) * strip + (stepsOut ? tab * tabAmount(depth: depth, y: y) : 0)
        return side == .left ? edge(.left, y) - step : edge(.right, y) + step
    }

    /// The visible strip of blade `depth` at `y`: from its outer edge to the next blade in (or the well).
    func span(_ side: Side, depth: Int, y: CGFloat) -> ClosedRange<CGFloat> {
        let out = outer(side, depth: depth, y: y)
        let inner = depth == 0 ? edge(side, y) : outer(side, depth: depth - 1, y: y)
        return min(out, inner)...max(out, inner)
    }

    /// Where a blade's label goes: centred across its tab, starting below the top shoulder, tilted with the bow.
    func label(_ side: Side, depth: Int) -> (x: CGFloat, top: CGFloat, angle: Double) {
        let top = tabTop(depth: depth) + shoulder + 6
        let probe = top + (roomy ? 34 : 26)
        let range = span(side, depth: depth, y: probe)
        let t = probe / max(size.height, 1)
        let slope = bow * 4 * (1 - 2 * t) / max(size.height, 1) * (side == .left ? 1 : -1)
        return ((range.lowerBound + range.upperBound) / 2, top, 90 - Double(atan(slope)) * 180 / .pi)
    }

    /// Rows from the top to the bottom of the screen, for tracing edges.
    var rows: StrideThrough<CGFloat> { stride(from: 0, through: size.height, by: 3) }

    /// Shading bands from the top to the bottom of the screen. They abut exactly, so translucent shading never
    /// doubles up; 4 pt tall where both `edges` move under half a point, 1 pt across the tab shoulders where they turn.
    func bands(_ edges: (CGFloat) -> ClosedRange<CGFloat>) -> [(y: CGFloat, height: CGFloat)] {
        var out: [(y: CGFloat, height: CGFloat)] = []
        var y: CGFloat = 0
        while y <= size.height {
            let a = edges(y), b = edges(y + 4)
            let height: CGFloat = abs(b.lowerBound - a.lowerBound) < 0.5 && abs(b.upperBound - a.upperBound) < 0.5 ? 4 : 1
            out.append((y, height))
            y += height
        }
        return out
    }
}

/// The tappable visible strip of one closed blade.
struct BladeStripShape: Shape {
    let rig: BladeRig
    let side: BladeRig.Side
    let depth: Int

    func path(in rect: CGRect) -> Path {
        let rows = Array(rig.rows)
        var path = Path()
        path.addLines(rows.map { CGPoint(x: rig.span(side, depth: depth, y: $0).lowerBound, y: $0) }
            + rows.reversed().map { CGPoint(x: rig.span(side, depth: depth, y: $0).upperBound, y: $0) })
        path.closeSubpath()
        return path
    }
}

/// Draws the blades: pearl closed blades with recessed grooves, and the open blade as one continuous coloured
/// sheet (folder tab, side lips, header hood and bottom shelf) around a clear well.
/// Equatable and drawn into one GPU texture, so it renders only when the open blade or the screen size changes.
struct BladeRigChrome: View, Equatable {
    let rig: BladeRig
    let active: BladeTab

    var body: some View {
        Canvas { ctx, size in
            let colors = BladesTheme.sheet(for: active)
            let rows = Array(rig.rows)
            let sides: [(BladeRig.Side, Int)] = [(.left, rig.leftCount), (.right, rig.rightCount)]

            func row(_ c: GraphicsContext, _ x0: CGFloat, _ x1: CGFloat, _ band: (y: CGFloat, height: CGFloat), _ shading: GraphicsContext.Shading) {
                guard x1 > x0 else { return }
                c.fill(Path(CGRect(x: x0, y: band.y, width: x1 - x0, height: band.height)), with: shading)
            }
            func across(_ g: Gradient, _ x0: CGFloat, _ x1: CGFloat, _ y: CGFloat) -> GraphicsContext.Shading {
                .linearGradient(g, startPoint: CGPoint(x: x0, y: y), endPoint: CGPoint(x: x1, y: y))
            }
            func trace(_ x: (CGFloat) -> CGFloat) -> Path {
                var p = Path()
                p.addLines(rows.map { CGPoint(x: x($0), y: $0) })
                return p
            }

            // Closed blades and the chassis beyond them, outermost first; each strip shades as its own moulded face,
            // with a shadow groove where the next blade in overlaps it.
            for (side, count) in sides {
                let backing = Gradient(colors: [Color(hex: 0x8E959D), Color(hex: 0xAEB5BC)])
                var chassis = Path()
                let screenEdge: CGFloat = side == .left ? 0 : size.width
                chassis.addLines([CGPoint(x: screenEdge, y: 0)] + rows.map { CGPoint(x: rig.outer(side, depth: count, y: $0), y: $0) }
                    + [CGPoint(x: screenEdge, y: size.height)])
                chassis.closeSubpath()
                ctx.fill(chassis, with: .linearGradient(backing, startPoint: CGPoint(x: screenEdge, y: 0),
                                                        endPoint: CGPoint(x: rig.outer(side, depth: count, y: 0), y: 0)))
                for depth in stride(from: count, through: 1, by: -1) {
                    var face = ctx
                    face.clip(to: BladeStripShape(rig: rig, side: side, depth: depth).path(in: .zero))
                    // Each band shades as its middle row; the 4 pt overhang and the strip clip keep its ends crisp.
                    for band in rig.bands({ rig.span(side, depth: depth, y: $0) }) {
                        let y = band.y + band.height / 2
                        let s = rig.span(side, depth: depth, y: y)
                        let (from, to) = side == .left ? (s.lowerBound, s.upperBound) : (s.upperBound, s.lowerBound)
                        row(face, s.lowerBound - 4, s.upperBound + 4, band, across(BladesTheme.pearl, from, to, y))
                        let g = min(rig.groove, s.upperBound - s.lowerBound)
                        side == .left
                            ? row(face, to - g, to + 4, band, across(BladesTheme.groove, to - g, to, y))
                            : row(face, to - 4, to + g, band, across(BladesTheme.groove, to + g, to, y))
                    }
                    // Glossy catch-light hugging the outer edge and its tab shoulders.
                    ctx.stroke(trace { rig.outer(side, depth: depth, y: $0) + (side == .left ? 1 : -1) },
                               with: .color(.white.opacity(0.85)), lineWidth: 1.4)
                }
            }

            // The open blade: one sheet from the left tab, over the hood, down the right lip and along the shelf.
            let hoodSag: CGFloat = rig.roomy ? 16 : 10
            let shelfTop = size.height - rig.shelf
            var sheet = Path()
            sheet.addLines(rows.map { CGPoint(x: rig.outer(.left, depth: 0, y: $0), y: $0) }
                + rows.reversed().map { CGPoint(x: rig.outer(.right, depth: 0, y: $0), y: $0) })
            sheet.closeSubpath()
            var well = Path()
            let wellRows = rows.filter { $0 > rig.hood && $0 < shelfTop }
            well.move(to: CGPoint(x: rig.edge(.left, rig.hood), y: rig.hood))
            well.addQuadCurve(to: CGPoint(x: rig.edge(.right, rig.hood), y: rig.hood),
                              control: CGPoint(x: size.width / 2, y: rig.hood + 2 * hoodSag))
            // One subpath throughout: `addLines` would start a new one.
            for y in wellRows + [shelfTop] { well.addLine(to: CGPoint(x: rig.edge(.right, y), y: y)) }
            well.addQuadCurve(to: CGPoint(x: rig.edge(.left, shelfTop), y: shelfTop),
                              control: CGPoint(x: size.width / 2, y: shelfTop - 2 * hoodSag * 0.7))
            for y in wellRows.reversed() { well.addLine(to: CGPoint(x: rig.edge(.left, y), y: y)) }
            well.closeSubpath()
            var frame = sheet
            frame.addPath(well)
            ctx.fill(frame, with: .linearGradient(Gradient(colors: colors.sheet), startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)),
                     style: FillStyle(eoFill: true))

            // The folder tab glows lighter where the sheet steps out.
            var tabFace = ctx
            tabFace.clip(to: sheet)
            for band in rig.bands({ rig.outer(.left, depth: 0, y: $0)...rig.edge(.left, $0) }) {
                let y = band.y + band.height / 2
                let amount = rig.tabAmount(depth: 0, y: y)
                guard amount > 0.01 else { continue }
                let x0 = rig.outer(.left, depth: 0, y: y), x1 = rig.edge(.left, y) - 1
                var tabRow = tabFace
                tabRow.opacity = Double(amount)
                row(tabRow, x0 - 4, x1, band, across(Gradient(colors: colors.tab), x0, x1, y))
            }

            // Gloss over the hood, a soft one over the shelf, catch-lights on the sheet's outer edges, and a recessed rim round the well.
            var gloss = ctx
            gloss.clip(to: frame, style: FillStyle(eoFill: true))
            gloss.fill(Path(CGRect(x: 0, y: 0, width: size.width, height: rig.hood * 0.55)),
                       with: .linearGradient(Gradient(colors: [.white.opacity(0.42), .white.opacity(0.1)]),
                                             startPoint: .zero, endPoint: CGPoint(x: 0, y: rig.hood * 0.55)))
            gloss.fill(Path(CGRect(x: 0, y: shelfTop - 2 * hoodSag, width: size.width, height: 2 * hoodSag + 12)),
                       with: .linearGradient(Gradient(colors: [.white.opacity(0.0), .white.opacity(0.22), .white.opacity(0)]),
                                             startPoint: CGPoint(x: 0, y: shelfTop - 2 * hoodSag), endPoint: CGPoint(x: 0, y: shelfTop + 12)))
            ctx.stroke(trace { rig.outer(.left, depth: 0, y: $0) + 1 }, with: .color(.white.opacity(0.8)), lineWidth: 1.4)
            ctx.stroke(trace { rig.outer(.right, depth: 0, y: $0) - 1 }, with: .color(.white.opacity(0.6)), lineWidth: 1.2)
            var rim = ctx
            rim.addFilter(.blur(radius: 2))
            rim.stroke(well, with: .color(.black.opacity(0.35)), lineWidth: 3)
            ctx.stroke(well, with: .color(.white.opacity(0.55)), lineWidth: 1)
        }
        .drawingGroup()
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

/// White type over the sky gets a soft drop shadow; dark ink on pearl glass gets a crisp white emboss instead.
private struct AeroTextShadow: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        scheme == .light
            ? content.shadow(color: .white.opacity(0.7), radius: 0, x: 0, y: 1)
            : content.shadow(color: .black.opacity(0.35), radius: 2, x: 0, y: 1)
    }
}

extension View {
    /// The soft drop shadow that keeps white text legible on a bright sky (an emboss on pearl glass).
    func aeroText() -> some View {
        modifier(AeroTextShadow())
    }

    /// White type on a coloured gel, even inside pearl glass: the gel keeps the dark appearance.
    func onGel() -> some View {
        environment(\.colorScheme, .dark)
    }

    /// Frosted pearl glass with a wet top highlight and a double bevel, in tight `cornerRadius` corners.
    /// Its contents take the light appearance, so `textPrimary` turns to dark ink and system controls render light.
    func aeroGlass(cornerRadius: CGFloat = 6) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return environment(\.colorScheme, .light)
            .background {
                ZStack {
                    shape.fill(BladesTheme.frostedPearl)
                    shape.fill(LinearGradient(stops: [
                        .init(color: Color.white.opacity(0.65), location: 0),
                        .init(color: Color.white.opacity(0.18), location: 0.42),
                        .init(color: .clear, location: 0.42),
                    ], startPoint: .top, endPoint: .bottom))
                }
            }
            .overlay(shape.strokeBorder(BladesTheme.hairline, lineWidth: 1).padding(0.8))
            .overlay(shape.strokeBorder(BladesTheme.glassEdge, lineWidth: 0.8))
            .shadow(color: Color(hex: 0x102438).opacity(0.18), radius: 10, y: 5)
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
                    // One cached GPU texture: the mirror, blur and fade cost nothing until the card itself changes.
                    .drawingGroup()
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

    /// The field as a far and a near layer, each with the mean depth a live swipe slides it by.
    static let layers: [(bubbles: [AeroBubble], depth: CGFloat)] = [field.filter { $0.depth < 0.75 }, field.filter { $0.depth >= 0.75 }]
        .map { layer in (layer, layer.reduce(0) { $0 + $1.depth } / CGFloat(max(layer.count, 1))) }
}

/// The dashboard world: a sunlit sky in the hub's colours with glowing orbs and thin rings drifting with parallax,
/// a curved horizon, and a glossy silver floor etched with concentric ripple rings.
///
/// Everything is drawn once per hub and size into cached GPU layers; a live swipe only slides the orb layers and
/// the ripple rings sideways and crossfades the sky, so dragging never redraws the backdrop.
struct AeroBackdrop: View {
    let blade: BladeTab
    /// Height of the floor's crest, as a fraction of the view's height.
    let horizon: CGFloat
    /// Resting sideways shift (points) of the parallax layers for the open hub.
    let parallax: CGFloat
    /// The live hub pager, if any; the parallax follows it at 0.18 of a screen per hub, matching the dashboard's rest shift.
    var scroll: HubScroll?

    /// Index of `blade` in the dashboard order, the hub the pager travels away from.
    private var rest: Int { BladeTab.dashboardBlades.firstIndex(of: blade.dashboardBlade) ?? 0 }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let crest = size.height * horizon
            let glow = BladesTheme.secondaryAccent(for: blade)
            ZStack(alignment: .topLeading) {
                AeroSky(blade: blade, horizon: horizon, width: size.width)
                SkyCrossfade(scroll: scroll, rest: rest, horizon: horizon, width: size.width)
                RadialGradient(colors: [Color.white.opacity(0.28), .clear],
                               center: UnitPoint(x: 0.0, y: horizon * 0.55), startRadius: 0, endRadius: size.width * 0.6)

                ForEach(AeroBubble.layers.indices, id: \.self) { i in
                    // An overlay, so the layer's off-screen margins never widen the layout.
                    Color.clear
                        .overlay(alignment: .leading) {
                            AeroBubbleLayer(bubbles: AeroBubble.layers[i].bubbles, glow: glow, crest: crest, size: size, parallax: parallax)
                        }
                        .scrollShifted(scroll, rest: rest, width: size.width, by: 0.18 * AeroBubble.layers[i].depth,
                                       limit: size.width * AeroBubbleLayer.margin)
                }

                AeroFloor(crest: crest, size: size, parallax: parallax, scroll: scroll, rest: rest)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A hub's sky: its gradient from the top down to the horizon, and the sun low on the right of the horizon.
private struct AeroSky: View {
    let blade: BladeTab
    let horizon: CGFloat
    let width: CGFloat

    var body: some View {
        let sky = BladesTheme.sky(for: blade)
        ZStack {
            LinearGradient(stops: [
                .init(color: sky[0], location: 0),
                .init(color: sky[1], location: horizon * 0.42),
                .init(color: sky[2], location: horizon * 0.82),
                .init(color: sky[3], location: horizon),
            ], startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [sky[3].opacity(0.95), sky[3].opacity(0.35), .clear],
                           center: UnitPoint(x: 0.92, y: horizon * 0.95), startRadius: 0, endRadius: width * 0.75)
        }
    }
}

/// While the pager is between hubs, the skies of the hubs either side of it, blended by how far along it is.
/// At rest it draws nothing, leaving the open hub's sky beneath.
private struct SkyCrossfade: View {
    let scroll: HubScroll?
    let rest: Int
    let horizon: CGFloat
    let width: CGFloat

    var body: some View {
        let order = BladeTab.dashboardBlades
        let p = min(max(scroll?.progress ?? CGFloat(rest), 0), CGFloat(order.count - 1))
        if abs(p - CGFloat(rest)) > 0.001 {
            let low = Int(p.rounded(.down))
            ZStack {
                AeroSky(blade: order[low], horizon: horizon, width: width)
                if low + 1 < order.count {
                    AeroSky(blade: order[low + 1], horizon: horizon, width: width)
                        .opacity(p - CGFloat(low))
                }
            }
        }
    }
}

/// One depth layer of the sky's orbs and rings, drawn into a GPU texture wider than the screen so a swipe can
/// slide it sideways. Its margins repeat the wrapping field, so what slides in is what the sky holds there.
private struct AeroBubbleLayer: View {
    /// Off-screen margin on each side, as a fraction of the width.
    static let margin: CGFloat = 0.2

    let bubbles: [AeroBubble]
    let glow: Color
    let crest: CGFloat
    let size: CGSize
    let parallax: CGFloat

    var body: some View {
        let m = size.width * Self.margin
        Canvas { ctx, _ in
            let span = size.width * 1.6
            for b in bubbles {
                let r = b.r * max(size.width, size.height)
                var x = (b.x * size.width + parallax * b.depth).truncatingRemainder(dividingBy: span)
                if x < -size.width * 0.3 { x += span }
                // Wrapped copies only fill the margins; the screen itself shows the field exactly as before.
                for cx in [x - span, x, x + span] where cx == x || cx + r < 0 || cx - r > size.width {
                    guard cx + r > -m, cx - r < size.width + m else { continue }
                    let c = CGPoint(x: cx + m, y: b.y * crest)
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
        }
        .frame(width: size.width + 2 * m, height: size.height)
        .drawingGroup()
        .offset(x: -m)
    }
}

/// Glossy silver floor below a gently curved horizon, with etched ripple rings and a lit crest.
/// The floor and crest are cached GPU layers; only the ripple rings slide with a swipe.
private struct AeroFloor: View {
    let crest: CGFloat
    let size: CGSize
    let parallax: CGFloat
    let scroll: HubScroll?
    let rest: Int

    /// Off-screen margin (points) each side of the ripple layer, the furthest a swipe slides it.
    private let rippleMargin: CGFloat = 32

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
        let m = rippleMargin
        return ZStack(alignment: .topLeading) {
            ZStack {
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
            }
            .drawingGroup()
            // Ripple rings in the lower right, flattened by perspective; the floor clips them where they slide to.
            Color.clear
                .overlay(alignment: .leading) {
                    Canvas { ctx, _ in
                        let center = CGPoint(x: m + size.width * 0.8 + parallax * 0.15, y: crest + depth * 0.82)
                        for k in 1...7 {
                            let rx = CGFloat(k) * max(size.width, 320) * 0.07
                            let ry = rx * 0.3
                            let ring = Path(ellipseIn: CGRect(x: center.x - rx, y: center.y - ry, width: 2 * rx, height: 2 * ry))
                            ctx.stroke(ring, with: .color(Color.white.opacity(0.34 - Double(k) * 0.03)), lineWidth: 1.4)
                            ctx.stroke(ring.offsetBy(dx: 0, dy: 1.4), with: .color(Color.black.opacity(0.08)), lineWidth: 1)
                        }
                    }
                    .frame(width: size.width + 2 * m, height: size.height)
                    .drawingGroup()
                    .offset(x: -m)
                    .scrollShifted(scroll, rest: rest, width: size.width, by: 0.18 * 0.15, limit: m)
                }
                .mask { floor }
            // Shadow just under the crest, then the lit rim of the horizon.
            ZStack {
                floor.fill(LinearGradient(colors: [Color.black.opacity(0.22), .clear],
                                          startPoint: UnitPoint(x: 0.5, y: (crest - sag) / max(size.height, 1)),
                                          endPoint: UnitPoint(x: 0.5, y: (crest + sag + 30) / max(size.height, 1))))
                rim.stroke(Color.white.opacity(0.75), lineWidth: 1.5)
                    .shadow(color: Color.white.opacity(0.8), radius: 6)
            }
            .drawingGroup()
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
        .drawingGroup()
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

/// Frosted pearl glass panel; highlighted cards get a rim in `accent`.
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
            .foregroundStyle(isPrimary ? Color.white : BladesTheme.panelTextPrimary)
            .aeroText()
            .environment(\.colorScheme, isPrimary ? .dark : .light)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: 44)
            .background {
                if isPrimary {
                    ZStack {
                        shape.fill(BladesTheme.jewelFill(accent))
                        // Glass highlight: a bright gel across the top half with a crisp lower edge.
                        shape.fill(LinearGradient(stops: [
                            .init(color: Color.white.opacity(0.58), location: 0),
                            .init(color: Color.white.opacity(0.08), location: 0.45),
                            .init(color: .clear, location: 0.46),
                        ], startPoint: .top, endPoint: .bottom))
                    }
                } else {
                    shape.fill(BladesTheme.pearlChrome)
                }
            }
            .overlay {
                if isPrimary {
                    shape.strokeBorder(LinearGradient(colors: [Color.white.opacity(0.75), Color.white.opacity(0.18)],
                                                      startPoint: .top, endPoint: .bottom), lineWidth: 1)
                } else {
                    // White inner top bevel inside a cool steel border.
                    shape.strokeBorder(LinearGradient(colors: [.white, .white.opacity(0)], startPoint: .top, endPoint: .center),
                                       lineWidth: 1).padding(1)
                    shape.strokeBorder(Color(hex: 0x5B7186).opacity(0.45), lineWidth: 1)
                }
            }
            .shadow(color: .black.opacity(isPrimary ? 0.28 : 0.14), radius: isPrimary ? 5 : 4, y: isPrimary ? 3 : 2)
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
                .onGel()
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

/// Etched glass divider: a faint ink groove over a 1 px white highlight.
struct GlassDivider: View {
    var body: some View {
        VStack(spacing: 0) {
            BladesTheme.panelDivider.frame(height: 1)
            Color.white.opacity(0.75).frame(height: 1)
        }
        .accessibilityHidden(true)
    }
}

/// Group of rows on one frosted pearl glass panel.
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
                .fill(isCustom ? AnyShapeStyle(BladesTheme.jewelFill(BladesTheme.emerald)) : AnyShapeStyle(BladesTheme.textSecondary.opacity(0.12))))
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
