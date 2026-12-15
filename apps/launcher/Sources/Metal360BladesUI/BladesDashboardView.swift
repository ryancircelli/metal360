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
///   peeking in from the right edge; tap a title, swipe sideways, or press LB/RB to move.
/// - Widescreen: curved metal blades. The open blade fills the middle; closed blades stand as spines at the sides.
public struct BladesDashboardView: View {
    @ObservedObject public var viewModel: BladesLauncherViewModel
    @Namespace private var spines
    @State private var forward = true
    /// Live sideways drag, so the hub header and backdrop follow the finger before the page changes.
    @GestureState(resetTransaction: Transaction(animation: .spring(response: 0.35, dampingFraction: 0.85)))
    private var dragX: CGFloat = 0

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
                    panoramaHub(size: geo.size)
                } else {
                    bladesStage(size: geo.size, safe: geo.safeAreaInsets)
                        .ignoresSafeArea()
                }
            }
            .animation(.spring(response: 0.42, dampingFraction: 0.86), value: active)
        }
        .simultaneousGesture(swipe)
    }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 24)
            .updating($dragX) { value, state, _ in
                let dx = value.translation.width
                guard abs(dx) > abs(value.translation.height) * 1.6 else { return }
                state = dx
            }
            .onEnded { value in
                let dx = value.translation.width
                guard abs(dx) > 70, abs(dx) > abs(value.translation.height) * 1.6 else { return }
                step(dx < 0 ? 1 : -1)
            }
    }

    private func step(_ delta: Int) {
        let order = BladeTab.dashboardBlades
        let target = min(max(activeIndex + delta, 0), order.count - 1)
        open(order[target])
    }

    private func open(_ blade: BladeTab) {
        guard blade != active else { return }
        let order = BladeTab.dashboardBlades
        forward = (order.firstIndex(of: blade) ?? 0) > activeIndex
        viewModel.selectBlade(blade)
    }

    // MARK: Backdrop

    /// Sunlit sky in the open hub's colours over the silver floor; its orbs and rings glide with the hub position (parallax).
    private func backdrop(size: CGSize, panorama: Bool) -> some View {
        AeroBackdrop(blade: active, horizon: panorama ? 0.6 : 0.64,
                     parallax: -CGFloat(activeIndex) * size.width * 0.18 + dragX * 0.3)
            .ignoresSafeArea()
            .animation(.easeInOut(duration: 0.45), value: active)
    }

    // MARK: Panorama (portrait)

    private func panoramaHub(size: CGSize) -> some View {
        let margin: CGFloat = size.width >= 700 ? 36 : 20
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Metal360Emblem()
                Spacer(minLength: 8)
                statusPills
            }
            .padding(.horizontal, margin)
            .padding(.top, 4)

            pivotStrip(margin: margin)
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

            ScrollView {
                hubContent(wide: false, compact: size.width < 700)
                    .padding(.horizontal, margin)
                    .padding(.top, 16)
                    .padding(.bottom, 28)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            .id(active)
            .transition(.push(from: forward ? .trailing : .leading))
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

    /// Hub titles in panorama order starting from the open hub (wrapping round), so the next hubs peek in from the right.
    private func pivotStrip(margin: CGFloat) -> some View {
        let order = BladeTab.dashboardBlades
        let rotated = order.indices.map { order[(activeIndex + $0) % order.count] }
        return Color.clear
            .frame(height: 68)
            .overlay(alignment: .topLeading) {
                HStack(alignment: .firstTextBaseline, spacing: 18) {
                    ForEach(Array(rotated.enumerated()), id: \.element) { distance, blade in
                        pivotTitle(blade, distance: distance)
                    }
                }
                .padding(.leading, margin - 2)
                .offset(x: dragX * 0.5)
                .id(active)
                .transition(.push(from: forward ? .trailing : .leading))
            }
            .clipped()
    }

    /// `distance` counts hubs to the right of the open one; further titles get smaller and fainter, all on one baseline.
    private func pivotTitle(_ blade: BladeTab, distance: Int) -> some View {
        let isActive = blade == active
        let d = CGFloat(distance)
        return Button {
            open(blade)
        } label: {
            Text(blade.hubTitle)
                .font(BladesTheme.font(isActive ? 48 : 48 - 5 * d, .light))
                .tracking(-0.8)
                .foregroundStyle(isActive ? Color.white : Color.white.opacity(max(0.62 - 0.12 * (d - 1), 0.3)))
                .aeroText()
                .fixedSize()
                .padding(.bottom, 10)
                .overlay(alignment: .bottom) {
                    if isActive { HubUnderline(blade: blade).padding(.horizontal, 2) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(blade.dashboardTitle)
        .accessibilityHint(isActive ? "" : "Opens \(blade.dashboardTitle)")
        .accessibilityAddTraits(isActive ? [.isSelected, .isHeader] : [])
    }

    // MARK: Blades (widescreen)

    /// Full-bleed blades: the chrome runs to every screen edge, and only the content inside respects the safe area.
    /// The row is pushed `curve` past each side, so the outermost bent edge meets the screen edge at mid-height.
    private func bladesStage(size: CGSize, safe: EdgeInsets) -> some View {
        let roomy = size.height >= 560
        let spineWidth: CGFloat = roomy ? 58 : 46
        let curve: CGFloat = roomy ? 18 : 12
        let order = BladeTab.dashboardBlades
        let before = Array(order[..<activeIndex])
        let after = Array(order[(activeIndex + 1)...])
        let spinesWidth = CGFloat(order.count - 1) * (spineWidth - curve)
        return HStack(spacing: -curve) {
            if before.isEmpty {
                endCap(curve: curve, width: safe.leading + 2 * curve + 8)
            } else {
                spineStack(before, curve: curve, width: spineWidth, roomy: roomy, top: safe.top, outer: safe.leading + curve)
            }
            openBlade(curve: curve, tabWidth: spineWidth, roomy: roomy, wide: size.width - spinesWidth >= 620, safe: safe)
            if after.isEmpty {
                endCap(curve: -curve, width: safe.trailing + 2 * curve + 8)
            } else {
                spineStack(after, curve: -curve, width: spineWidth, roomy: roomy, top: safe.top, outer: safe.trailing + curve)
            }
        }
        .padding(.horizontal, -curve)
    }

    /// Bare pearl chassis at a screen edge with no closed blades, so the blades still run edge to edge.
    private func endCap(curve: CGFloat, width: CGFloat) -> some View {
        CurvedMetalFill(curve: curve, gradient: BladesTheme.spineMetal, groove: 5)
            .frame(width: width)
            .clipShape(BladeSpineShape(curve: curve))
            .compositingGroup()
            .shadow(color: .black.opacity(0.4), radius: 5, x: curve > 0 ? 3 : -3, y: 0)
            .accessibilityHidden(true)
    }

    /// `outer` widens the spine at the screen edge so it tucks under the edge and any sensor housing.
    private func spineStack(_ blades: [BladeTab], curve: CGFloat, width: CGFloat, roomy: Bool, top: CGFloat, outer: CGFloat) -> some View {
        HStack(spacing: -abs(curve)) {
            ForEach(Array(blades.enumerated()), id: \.element) { index, blade in
                let isOuter = curve > 0 ? index == 0 : index == blades.count - 1
                spine(blade, curve: curve, width: width, roomy: roomy, top: top, outer: isOuter ? outer : 0,
                      depth: curve > 0 ? blades.count - index : index + 1)
                    // Spines nearer the open blade sit on top, like a fanned stack.
                    .zIndex(curve > 0 ? Double(index) : Double(blades.count - index))
            }
        }
    }

    /// Where a label sits across a bent blade: the middle of the visible face at height `y`,
    /// leaving out the groove at the lip and the part tucked under the screen edge.
    private static func channelCentre(curve c: CGFloat, frameWidth: CGFloat, height: CGFloat, y: CGFloat, outer: CGFloat, groove: CGFloat) -> CGFloat {
        let band = frameWidth - abs(c)
        let t = y / max(height, 1)
        let left = (c > 0 ? 0 : -c) + c * 4 * t * (1 - t)
        let lo = c > 0 ? max(left, outer) : left + groove
        let hi = c > 0 ? left + band - groove : min(left + band, frameWidth - outer)
        return (lo + hi) / 2
    }

    /// A lowercase hub name reading top to bottom (+90°), its first letter at `top`, centred on `x` and tilted with the bend.
    private func bladeLabel(_ text: String, size: CGFloat, color: Color, catchLight: Color, x: CGFloat, top: CGFloat, slope: Double) -> some View {
        Text(text)
            .font(BladesTheme.font(size, .medium))
            .foregroundStyle(color)
            .shadow(color: catchLight, radius: 0, y: 1)
            .fixedSize()
            // A zero-size frame pins the text's leading-centre to one point, so the rotation pivots there.
            .frame(width: 0, height: 0, alignment: .leading)
            .rotationEffect(.degrees(90 - slope))
            .position(x: x, y: top)
            .accessibilityHidden(true)
    }

    /// `depth` is 1 for the spine next to the open blade and grows outwards; outer spines are foreshortened.
    private func spine(_ blade: BladeTab, curve: CGFloat, width: CGFloat, roomy: Bool, top: CGFloat, outer: CGFloat, depth: Int) -> some View {
        let far = CGFloat(depth - 1)
        let shape = BladeSpineShape(curve: curve)
        let frameWidth = width + outer
        let groove: CGFloat = roomy ? 6 : 5
        return Button {
            open(blade)
        } label: {
            ZStack(alignment: .top) {
                CurvedMetalFill(curve: curve, gradient: BladesTheme.spineMetal, groove: groove, outer: outer > 0 ? abs(curve) : 0)
                BrushedGrain(opacity: 0.08)
                // Daylight from above: a bright top, the foot of the blade in soft shadow.
                LinearGradient(stops: [
                    .init(color: Color.white.opacity(0.3), location: 0),
                    .init(color: .clear, location: 0.3),
                    .init(color: Color.black.opacity(0.18), location: 1),
                ], startPoint: .top, endPoint: .bottom)

                GeometryReader { geo in
                    let labelTop = top + (roomy ? 28 : 16)
                    let probe = labelTop + (roomy ? 40 : 30)
                    let x = Self.channelCentre(curve: curve, frameWidth: geo.size.width, height: geo.size.height, y: probe,
                                               outer: outer > 0 ? abs(curve) : 0, groove: groove)
                    let slope = Double(atan(4 * curve * (1 - 2 * probe / max(geo.size.height, 1)) / max(geo.size.height, 1))) * 180 / .pi
                    bladeLabel(blade.hubTitle, size: roomy ? 19 : 15, color: Color(hex: 0x3A4148), catchLight: Color.white.opacity(0.75),
                               x: x, top: labelTop, slope: slope)
                        .scaleEffect(1 - 0.06 * far, anchor: .top)
                        .opacity(1 - 0.14 * Double(far))
                }
            }
            .frame(width: frameWidth)
            .clipShape(shape)
            .overlay(
                // Hairline catch-light round the moulded edge.
                shape.stroke(LinearGradient(colors: [Color.white.opacity(0.7), Color.white.opacity(0.15)], startPoint: .top, endPoint: .bottom),
                             lineWidth: 0.75)
            )
            .compositingGroup()
            .shadow(color: .black.opacity(0.4), radius: 5, x: curve > 0 ? 3 : -3, y: 0)
            .contentShape(shape)
        }
        .buttonStyle(BladePressStyle())
        .matchedGeometryEffect(id: blade, in: spines)
        .accessibilityLabel("\(blade.dashboardTitle) blade")
        .accessibilityHint("Opens \(blade.dashboardTitle)")
    }

    /// The open blade: a glossy coloured tab on its leading edge (named like the spines), a glass centre,
    /// and gloss rims along the top and bottom screen edges.
    private func openBlade(curve: CGFloat, tabWidth: CGFloat, roomy: Bool, wide: Bool, safe: EdgeInsets) -> some View {
        let tint = BladesTheme.accent(for: active)
        let shape = CurvedBladePanel(curve: curve)
        let pad: CGFloat = roomy ? 18 : 12
        let tabFrame = tabWidth
        let groove: CGFloat = roomy ? 6 : 5
        return VStack(alignment: .leading, spacing: 0) {
            bladeHeader(roomy: roomy)
                .padding(.top, safe.top + (roomy ? 16 : 10))
            ScrollView {
                hubContent(wide: wide, compact: !roomy)
                    .padding(.top, roomy ? 14 : 10)
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            .id(active)
            .transition(.push(from: forward ? .trailing : .leading))
            footer
        }
        .padding(.leading, tabFrame + pad)
        .padding(.trailing, curve + pad)
        .padding(.bottom, safe.bottom)
        .background(shape.fill(LinearGradient(colors: [Color.white.opacity(0.16), Color.white.opacity(0.04), Color.black.opacity(0.06)],
                                              startPoint: .top, endPoint: .bottom)))
        .background(alignment: .leading) {
            // The open blade's own tab, following the bent leading edge.
            let tab = BladeSpineShape(curve: curve)
            ZStack(alignment: .top) {
                CurvedMetalFill(curve: curve, gradient: BladesTheme.tabGel(tint), groove: groove)
                LinearGradient(stops: [
                    .init(color: Color.white.opacity(0.45), location: 0),
                    .init(color: .clear, location: 0.35),
                    .init(color: Color.black.opacity(0.15), location: 1),
                ], startPoint: .top, endPoint: .bottom)
                GeometryReader { geo in
                    let labelTop = safe.top + (roomy ? 28 : 16)
                    let probe = labelTop + (roomy ? 40 : 30)
                    let x = Self.channelCentre(curve: curve, frameWidth: geo.size.width, height: geo.size.height, y: probe, outer: 0, groove: groove)
                    let slope = Double(atan(4 * curve * (1 - 2 * probe / max(geo.size.height, 1)) / max(geo.size.height, 1))) * 180 / .pi
                    bladeLabel(active.hubTitle, size: roomy ? 19 : 15, color: .white, catchLight: Color.black.opacity(0.55),
                               x: x, top: labelTop, slope: slope)
                }
            }
            .frame(width: tabFrame)
            .clipShape(tab)
            .overlay(tab.stroke(Color.white.opacity(0.6), lineWidth: 0.75))
        }
        .overlay(alignment: .top) {
            // Gloss rim where the blade meets the top of the screen.
            LinearGradient(colors: [Color.white.opacity(0.55), Color.white.opacity(0.12), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: 10)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            // Tinted lip along the bottom edge.
            LinearGradient(colors: [.clear, tint.opacity(0.3), Color.black.opacity(0.25)], startPoint: .top, endPoint: .bottom)
                .frame(height: 14)
                .allowsHitTesting(false)
        }
        .overlay(
            shape.strokeBorder(
                LinearGradient(stops: [
                    .init(color: Color.white.opacity(0.85), location: 0),
                    .init(color: tint.opacity(0.6), location: 0.1),
                    .init(color: Color.white.opacity(0.18), location: 1),
                ], startPoint: .top, endPoint: .bottom),
                lineWidth: 1.25
            )
        )
        .clipShape(shape)
        .frame(maxWidth: .infinity)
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
                .foregroundStyle(Color.white)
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
            .background(Color.black.opacity(0.28))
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
    private func hubContent(wide: Bool, compact: Bool) -> some View {
        switch active {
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
