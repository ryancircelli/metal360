// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

#if os(macOS)
import AppKit
typealias BladesPlatformImage = NSImage
#else
import UIKit
typealias BladesPlatformImage = UIImage
#endif

/// In-memory cover art cache so redraws never touch the disk.
@MainActor
final class BladesArtworkCache {
    static let shared = BladesArtworkCache()
    private var images: [String: BladesPlatformImage] = [:]
    private var misses: Set<String> = []

    func image(for game: GameEntry, bookmarksDirectory: URL?) -> BladesPlatformImage? {
        let key = cacheKey(for: game)
        if let cached = images[key] { return cached }
        if misses.contains(key) { return nil }

        if let data = GameArtworkLoader.loadArtworkData(
            for: game,
            bookmarksDirectory: bookmarksDirectory
        ), let decoded = BladesPlatformImage(data: data) {
            images[key] = decoded
            return decoded
        }

        #if os(macOS)
        if case .macOSBundle(let bundleURL, _, _) = game.source {
            let icon = NSWorkspace.shared.icon(forFile: bundleURL.path)
            images[key] = icon
            return icon
        }
        #endif

        misses.insert(key)
        return nil
    }

    private func cacheKey(for game: GameEntry) -> String {
        let assetPath: String
        switch game.source {
        case .macOSBundle(let bundleURL, _, let iconURL):
            assetPath = "\(bundleURL.path)|\(iconURL?.path ?? "")"
        case .iOSModule(_, _, let assetsURL, let imported):
            assetPath = "\(assetsURL?.path ?? "")|\(imported)|\(game.m360Metadata?.totalSize ?? 0)"
        }
        return "\(game.id)|\(game.artworkURL?.path ?? "")|\(assetPath)|\(LibraryMetadataStore.shared.coverRevision)"
    }
}

extension Image {
    init(bladesImage: BladesPlatformImage) {
        #if os(macOS)
        self.init(nsImage: bladesImage)
        #else
        self.init(uiImage: bladesImage)
        #endif
    }
}

/// Cover art for `game` (custom cover, then embedded art, then a procedural disc), filling its frame.
struct GameCoverView: View {
    let game: GameEntry
    let bookmarksDirectory: URL?
    /// Draw the game's name on the procedural fallback (off where the caller labels the art itself).
    var showsTitle = true
    @ObservedObject private var library = LibraryMetadataStore.shared

    init(game: GameEntry, bookmarksDirectory: URL?, showsTitle: Bool = true) {
        self.game = game
        self.bookmarksDirectory = bookmarksDirectory
        self.showsTitle = showsTitle
    }

    var body: some View {
        ZStack {
            BladesTheme.coverGradient(for: game.gameID)
            if library.hasCustomCover(for: game.titleKey) {
                GameCoverImageView(titleKey: game.titleKey, store: library)
            } else if let image = BladesArtworkCache.shared.image(for: game, bookmarksDirectory: bookmarksDirectory) {
                Image(bladesImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                CardBokeh()
                RadialGradient(colors: [Color.white.opacity(0.35), Color.white.opacity(0.0)], center: UnitPoint(x: 0.5, y: 0.0),
                               startRadius: 0, endRadius: 160)
                GeometryReader { geo in
                    VStack(spacing: 4) {
                        AeroGlyph(symbol: BladesTheme.placeholderSymbol(for: game.gameID), size: min(min(geo.size.width, geo.size.height) * 0.42, 120))
                        if showsTitle {
                            Text(game.displayName)
                                .font(BladesTheme.font(11, .bold))
                                .foregroundStyle(Color.white)
                                .aeroText()
                                .lineLimit(1)
                        }
                    }
                    // Sit the glyph in the lit part of the card, above the dark title band.
                    .frame(width: geo.size.width, height: geo.size.height * 0.7)
                }
            }
            // Glass sheen along the top of every card, art or not.
            LinearGradient(stops: [.init(color: Color.white.opacity(0.22), location: 0), .init(color: .clear, location: 0.18)],
                           startPoint: .top, endPoint: .bottom)
        }
        .clipped()
        .accessibilityHidden(true)
    }
}

// MARK: - Dashboard

/// The Metal360 home screen, with four hubs (Games, Saves, Connect, System) in two shapes:
/// - Portrait or narrow: a full-width panorama hub. A large hub title sits on the left with the next hubs
///   peeking in from the right edge; tap a title, swipe sideways, or press LB/RB to move. The hubs run in a
///   line from games to system and stop at both ends.
/// - Widescreen: curved metal blades. The open blade fills the middle; closed blades stand as spines at the sides.
public struct BladesDashboardView: View {
    @ObservedObject public var viewModel: BladesLauncherViewModel
    @State private var forward = true
    /// The portrait pager's live position, so the titles and the backdrop follow the finger between hubs.
    /// It lives outside this view's state: a swipe never re-runs this body, only the views that read it.
    @State private var scroll = HubScroll()

    public init(viewModel: BladesLauncherViewModel) {
        self.viewModel = viewModel
    }

    private var active: BladeTab { viewModel.selectedBlade.dashboardBlade }
    private var activeIndex: Int { BladeTab.dashboardBlades.firstIndex(of: active) ?? 0 }

    public var body: some View {
        GeometryReader { geo in
            // Portrait phones, portrait iPads and narrow windows get the panorama hub; widescreen gets the blades.
            let panorama = geo.size.height > geo.size.width || geo.size.width < 600
            ZStack {
                backdrop(size: geo.size, panorama: panorama)
                if panorama {
                    panoramaHub(size: geo.size, safeBottom: geo.safeAreaInsets.bottom)
                } else {
                    bladesStage(size: geo.size, safe: geo.safeAreaInsets)
                        .ignoresSafeArea()
                        .animation(.spring(response: 0.42, dampingFraction: 0.86), value: active)
                }
            }
        }
    }

    /// The live pager position where there is a pager: the panorama hub on iOS.
    private func pager(_ panorama: Bool) -> HubScroll? {
        #if os(iOS)
        return panorama ? scroll : nil
        #else
        return nil
        #endif
    }

    private func open(_ blade: BladeTab, forward: Bool) {
        guard blade != active else { return }
        self.forward = forward
        viewModel.selectBlade(blade)
    }

    // MARK: Backdrop

    /// Sunlit sky in the open hub's colours over the silver floor; its orbs and rings glide with the hub position (parallax).
    /// With a pager, the pager drives the slide and the sky crossfade, so a hub change itself does not animate.
    private func backdrop(size: CGSize, panorama: Bool) -> some View {
        let live = pager(panorama)
        return AeroBackdrop(blade: active, horizon: panorama ? 0.6 : 0.64,
                            parallax: -CGFloat(activeIndex) * size.width * 0.18, scroll: live)
            .ignoresSafeArea()
            .animation(live == nil ? .easeInOut(duration: 0.45) : nil, value: active)
    }

    // MARK: Panorama (portrait)

    private func panoramaHub(size: CGSize, safeBottom: CGFloat) -> some View {
        let margin: CGFloat = size.width >= 700 ? 36 : 20
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Metal360Emblem()
                Spacer(minLength: 8)
                statusPills
            }
            .padding(.horizontal, margin)
            .padding(.top, 4)

            PivotStrip(active: active, scroll: pager(true), margin: margin) { open($0, forward: true) }
                .padding(.top, 10)

            HStack(spacing: 8) {
                Text(active.dashboardSubtitle)
                    .font(BladesTheme.font(14, .semibold))
                    .foregroundStyle(Color.white)
                    .aeroText()
                    .lineLimit(1)
                Spacer(minLength: 8)
                if viewModel.isControllerConnected {
                    keycap("LB")
                    keycap("RB")
                }
            }
            .padding(.horizontal, margin)
            .padding(.top, 2)
            .id(active)
            .transition(.opacity)

            hubPages(size: size, margin: margin, safeBottom: safeBottom)
        }
        .safeAreaInset(edge: .bottom) {
            if let error = viewModel.errorMessage {
                errorBanner(error)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .padding(.horizontal, margin)
                    .padding(.bottom, 6)
            }
        }
    }

    /// The hubs' scrolling content. On iOS all four sit side by side in the native pager; elsewhere the open hub
    /// slides in from the side it was opened from.
    @ViewBuilder private func hubPages(size: CGSize, margin: CGFloat, safeBottom: CGFloat) -> some View {
        #if os(iOS)
        // Pages scroll on under the home indicator, as a SwiftUI scroll view does; not under an error banner.
        let under = viewModel.errorMessage == nil ? safeBottom : 0
        AeroHorizontalPager(index: activeIndex,
                            pages: BladeTab.dashboardBlades.map { AnyView(hubPage($0, size: size, margin: margin, bottom: under)) },
                            scroll: scroll) { page in
            // The pager has already slid there; set the hub without animating anything again.
            viewModel.selectedBlade = BladeTab.dashboardBlades[page]
        }
        .ignoresSafeArea(.container, edges: under > 0 ? .bottom : [])
        #else
        hubPage(active, size: size, margin: margin)
            .id(active)
            .transition(.push(from: forward ? .trailing : .leading))
        #endif
    }

    private func hubPage(_ blade: BladeTab, size: CGSize, margin: CGFloat, bottom: CGFloat = 0) -> some View {
        ScrollView {
            hubContent(blade, wide: false, compact: size.width < 700)
                .padding(.horizontal, margin)
                .padding(.top, 16)
                .padding(.bottom, 28 + bottom)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.hidden)
    }

    // MARK: Blades (widescreen)

    /// Full-bleed blades in the stepped folder-tab layout (see `BladeRig`). The chrome runs to every screen
    /// edge; only the content in the open blade's well respects the safe area.
    private func bladesStage(size: CGSize, safe: EdgeInsets) -> some View {
        let order = BladeTab.dashboardBlades
        let before = Array(order[..<activeIndex])
        let after = Array(order[(activeIndex + 1)...])
        return GeometryReader { geo in
            let roomy = geo.size.height >= 560
            let rig = BladeRig(size: geo.size, safe: safe, leftCount: before.count, rightCount: after.count, roomy: roomy,
                               hasFooter: viewModel.errorMessage != nil || viewModel.isControllerConnected)
            let pad: CGFloat = roomy ? 18 : 12
            let labelSize: CGFloat = roomy ? 19 : 15
            ZStack(alignment: .topLeading) {
                BladeRigChrome(rig: rig, active: active)
                    .equatable()

                // Closed blades: depth counts outwards from the open blade on each side.
                ForEach(Array(before.reversed().enumerated()), id: \.element) { index, blade in
                    closedBlade(blade, rig: rig, side: .left, depth: index + 1, labelSize: labelSize)
                }
                ForEach(Array(after.enumerated()), id: \.element) { index, blade in
                    closedBlade(blade, rig: rig, side: .right, depth: index + 1, labelSize: labelSize)
                }
                let tab = rig.label(.left, depth: 0)
                bladeLabel(active.hubTitle, size: labelSize, color: BladesTheme.sheet(for: active).ink,
                           catchLight: Color.white.opacity(0.6), x: tab.x, top: tab.top, angle: tab.angle)

                VStack(alignment: .leading, spacing: 0) {
                    bladeHeader(roomy: roomy)
                        .padding(.top, safe.top + (roomy ? 14 : 8))
                        .frame(height: rig.hood, alignment: .top)
                    ScrollView {
                        hubContent(active, wide: geo.size.width - rig.leftBase - rig.rightBase >= 640, compact: !roomy)
                            .padding(.top, roomy ? 22 : 14)
                            .padding(.bottom, 20)
                            .padding(.horizontal, rig.bow)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .scrollIndicators(.hidden)
                    .id(active)
                    .transition(.push(from: forward ? .trailing : .leading))
                    // The shelf keeps its height even with no footer to show.
                    Color.clear
                        .frame(height: rig.shelf - safe.bottom)
                        .overlay { footer }
                        .padding(.bottom, safe.bottom)
                }
                .padding(.leading, rig.leftBase + pad)
                .padding(.trailing, rig.rightBase + pad)
            }
        }
    }

    /// A closed blade: its tab label, and its visible strip as the tap target.
    private func closedBlade(_ blade: BladeTab, rig: BladeRig, side: BladeRig.Side, depth: Int, labelSize: CGFloat) -> some View {
        let spot = rig.label(side, depth: depth)
        let shape = BladeStripShape(rig: rig, side: side, depth: depth)
        return Button {
            open(blade, forward: side == .right)
        } label: {
            bladeLabel(blade.hubTitle, size: labelSize, color: Color(hex: 0x30363C), catchLight: Color.white.opacity(0.8),
                       x: spot.x, top: spot.top, angle: spot.angle)
                .frame(width: rig.size.width, height: rig.size.height)
                .contentShape(shape)
        }
        .buttonStyle(BladePressStyle())
        .accessibilityLabel("\(blade.dashboardTitle) blade")
        .accessibilityHint("Opens \(blade.dashboardTitle)")
    }

    /// A lowercase hub name reading top to bottom, its first letter at `top`, centred on `x`, turned by `angle` degrees.
    private func bladeLabel(_ text: String, size: CGFloat, color: Color, catchLight: Color, x: CGFloat, top: CGFloat, angle: Double) -> some View {
        Text(text)
            .font(BladesTheme.font(size, .medium))
            .foregroundStyle(color)
            .shadow(color: catchLight, radius: 0, y: 1)
            .fixedSize()
            // A zero-size frame pins the text's leading-centre to one point, so the rotation pivots there.
            .frame(width: 0, height: 0, alignment: .leading)
            .rotationEffect(.degrees(angle))
            .position(x: x, y: top)
            .accessibilityHidden(true)
    }

    /// Emblem row above the title when there is height to spare; one row on a landscape phone.
    private func bladeHeader(roomy: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if roomy {
                HStack(spacing: 8) {
                    Metal360Emblem()
                    Spacer(minLength: 8)
                    statusPills
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(active.hubTitle)
                    .font(BladesTheme.font(roomy ? 40 : 30, .light))
                    .tracking(-0.6)
                    .foregroundStyle(Color.white)
                    .aeroText()
                    .fixedSize()
                    .padding(.bottom, 8)
                    .overlay(alignment: .bottom) { HubUnderline(blade: active).padding(.horizontal, 2) }
                Text(active.dashboardSubtitle)
                    .font(BladesTheme.font(roomy ? 14 : 12, .semibold))
                    .foregroundStyle(Color.white)
                    .aeroText()
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                if !roomy {
                    Spacer(minLength: 8)
                    statusPills
                    Metal360Emblem()
                }
            }
            .id(active)
            .transition(.opacity)
        }
    }

    // MARK: Shared chrome

    @ViewBuilder private var statusPills: some View {
        if viewModel.failureReport != nil {
            Button {
                viewModel.showDiagnosticsSheet = true
            } label: {
                Label("Issue", systemImage: "exclamationmark.triangle.fill")
                    .font(BladesTheme.font(11, .bold))
                    .foregroundStyle(Color.black)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.orange))
            }
            .buttonStyle(BladePressStyle())
            .accessibilityLabel("Last session had a problem. Open diagnostics.")
        }
        if viewModel.isControllerConnected {
            Label(viewModel.connectedControllerName ?? "Controller", systemImage: "gamecontroller.fill")
                .font(BladesTheme.font(11, .semibold))
                .lineLimit(1)
                .foregroundStyle(BladesTheme.textPrimary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .aeroGlass(cornerRadius: 5)
        }
    }

    private func errorBanner(_ error: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(error)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button {
                viewModel.errorMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .font(BladesTheme.font(12, .semibold))
        .foregroundStyle(Color.black)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.orange)
    }

    /// Widescreen footer: an error, or the controller legend when a controller is connected.
    @ViewBuilder private var footer: some View {
        if let error = viewModel.errorMessage {
            errorBanner(error)
        } else if viewModel.isControllerConnected {
            HStack(spacing: 14) {
                prompt("LB RB", "Blades")
                prompt("A", "Select")
                prompt("B", "Back")
                prompt("Y", "Logs")
            }
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity)
        }
    }

    private func keycap(_ key: String) -> some View {
        Text(key)
            .font(BladesTheme.font(10, .black))
            .foregroundStyle(Color.black)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(BladesTheme.silver))
            .accessibilityHidden(true)
    }

    private func prompt(_ key: String, _ label: String) -> some View {
        HStack(spacing: 5) {
            keycap(key)
            Text(label)
                .font(BladesTheme.font(11, .semibold))
                .foregroundStyle(BladesTheme.textSecondary)
        }
    }

    @ViewBuilder
    private func hubContent(_ blade: BladeTab, wide: Bool, compact: Bool) -> some View {
        switch blade {
        case .home, .games:
            GamesBladeView(viewModel: viewModel, isWide: wide, isCompact: compact)
        case .saveStates:
            SaveStatesBladeView(viewModel: viewModel, isWide: wide)
        case .splitScreen:
            ConnectBladeView(viewModel: viewModel, isWide: wide)
        case .settings:
            SettingsBladeView(viewModel: viewModel, isWide: wide)
        }
    }
}

/// The panorama's hub titles in one line on a shared baseline, sliding with the pager: the open hub sits at the left
/// margin at full size, the next hubs peek in from the right smaller and fainter, and passed hubs slide off the left.
/// It reads the pager's live position itself, so a swipe re-runs only this strip.
private struct PivotStrip: View {
    let active: BladeTab
    let scroll: HubScroll?
    let margin: CGFloat
    let open: (BladeTab) -> Void

    var body: some View {
        let order = BladeTab.dashboardBlades
        let progress = scroll?.progress ?? CGFloat(order.firstIndex(of: active) ?? 0)
        Color.clear
            .frame(height: 68)
            .overlay(alignment: .topLeading) {
                PivotLayout(progress: progress, spacing: 18) {
                    ForEach(Array(order.enumerated()), id: \.element) { index, blade in
                        title(blade, distance: CGFloat(index) - progress)
                    }
                }
                .padding(.leading, margin - 2)
            }
            .clipped()
    }

    /// `distance` is how many hubs right of the pager's position the title is (negative once passed).
    private func title(_ blade: BladeTab, distance: CGFloat) -> some View {
        let isActive = blade == active
        return Button {
            open(blade)
        } label: {
            Text(blade.hubTitle)
                .font(BladesTheme.font(48, .light))
                .tracking(-0.8)
                .foregroundStyle(Color.white)
                .aeroText()
                .fixedSize()
                .padding(.bottom, 10)
                .overlay(alignment: .bottom) {
                    HubUnderline(blade: blade)
                        .padding(.horizontal, 2)
                        .opacity(PivotLayout.underline(distance))
                }
                .contentShape(Rectangle())
                // GPU-only per frame: the text is laid out once at full size, then scaled and faded.
                .scaleEffect(PivotLayout.scale(distance), anchor: .bottomLeading)
                .opacity(PivotLayout.opacity(distance))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(blade.dashboardTitle)
        .accessibilityHint(isActive ? "" : "Opens \(blade.dashboardTitle)")
        .accessibilityAddTraits(isActive ? [.isSelected, .isHeader] : [])
    }
}

/// Lays the hub titles left to right on one baseline, each at `scale(index - progress)` of full size, and slides the
/// line so the point `progress` hubs along it sits at the leading edge. Past either end it keeps sliding, following
/// the pager's rubber-band.
struct PivotLayout: Layout {
    var progress: CGFloat
    var spacing: CGFloat

    /// Title size for `distance` hubs right of the pager: 48 pt open, 5 pt smaller per hub; passed titles stay full size.
    static func scale(_ distance: CGFloat) -> CGFloat { (48 - 5 * min(max(distance, 0), 3)) / 48 }

    /// Peeking titles fade from 0.62 down to 0.3; a passed title fades out by the time it is one hub behind.
    static func opacity(_ distance: CGFloat) -> CGFloat {
        if distance < 0 { return max(1 + distance, 0) }
        if distance < 1 { return 1 - 0.38 * distance }
        return max(0.62 - 0.12 * (distance - 1), 0.3)
    }

    /// The glowing underline belongs to the open hub and hands over as the pager moves.
    static func underline(_ distance: CGFloat) -> CGFloat { max(1 - abs(distance), 0) }

    /// Each title's leading x, given their full widths, with the point `progress` hubs along the line at 0.
    static func positions(widths: [CGFloat], progress: CGFloat, spacing: CGFloat) -> [CGFloat] {
        var xs: [CGFloat] = []
        var x: CGFloat = 0
        for (i, width) in widths.enumerated() {
            xs.append(x)
            x += width * scale(CGFloat(i) - progress) + spacing
        }
        guard xs.count > 1 else { return xs.map { _ in 0 } }
        let i = min(max(Int(progress.rounded(.down)), 0), xs.count - 2)
        let origin = xs[i] + (xs[i + 1] - xs[i]) * (progress - CGFloat(i))
        return xs.map { $0 - origin }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.dimensions(in: .unspecified) }
        let xs = Self.positions(widths: sizes.map(\.width), progress: progress, spacing: spacing)
        for (i, size) in sizes.enumerated() {
            // Titles shrink about their bottom-leading corner; drop each so its baseline meets the full-size one.
            let baseline = size[VerticalAlignment.firstTextBaseline]
            let bottom = baseline + (size.height - baseline) * Self.scale(CGFloat(i) - progress)
            subviews[i].place(at: CGPoint(x: bounds.minX + xs[i], y: bounds.minY + bottom), anchor: .bottomLeading,
                              proposal: .unspecified)
        }
    }
}
