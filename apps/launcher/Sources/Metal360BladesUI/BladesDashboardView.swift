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
///   peeking in from the right edge; tap a title, swipe sideways, or press LB/RB to move. Swiping loops round.
/// - Widescreen: curved metal blades. The open blade fills the middle; closed blades stand as spines at the sides.
public struct BladesDashboardView: View {
    @ObservedObject public var viewModel: BladesLauncherViewModel
    @State private var forward = true
    /// The live sideways drag, so the hub, its titles and the backdrop follow the finger before the page changes.
    /// It lives outside this view's state: a drag never re-runs this body, only the `dragShifted` offsets.
    @State private var drag = SwipeDrag()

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
        .modifier(HubSwipe(drag: drag, onSwipe: step))
        // A hub opened any way (swipe, tap, controller) starts centred.
        .onChange(of: active) { _, _ in drag.x = 0 }
    }

    /// Moves `delta` hubs along, looping round both ends; the new hub slides in from the side the swipe came from.
    private func step(_ delta: Int) {
        let order = BladeTab.dashboardBlades
        open(order[BladeTab.wrappedIndex(activeIndex, by: delta, count: order.count)], forward: delta > 0)
    }

    private func open(_ blade: BladeTab, forward: Bool) {
        guard blade != active else { return }
        drag.x = 0
        self.forward = forward
        viewModel.selectBlade(blade)
    }

    // MARK: Backdrop

    /// Sunlit sky in the open hub's colours over the silver floor; its orbs and rings glide with the hub position (parallax).
    private func backdrop(size: CGSize, panorama: Bool) -> some View {
        AeroBackdrop(blade: active, horizon: panorama ? 0.6 : 0.64,
                     parallax: -CGFloat(activeIndex) * size.width * 0.18, drag: drag)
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
                    .dragShifted(drag, by: 0.45)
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
                .dragShifted(drag, by: 0.5)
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
            // Every other title peeks in from the right, so the tapped hub always slides in from there.
            open(blade, forward: true)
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
                        hubContent(wide: geo.size.width - rig.leftBase - rig.rightBase >= 640, compact: !roomy)
                            .padding(.top, roomy ? 22 : 14)
                            .padding(.bottom, 20)
                            .padding(.horizontal, rig.bow)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .dragShifted(drag, by: 0.45)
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

/// The dashboard's sideways swipe. The hub follows the finger; a long drag or a quick flick moves one hub.
/// Its gesture state lives here, so each drag tick re-runs only this modifier and the views reading `drag.x`.
///
/// `tracking` is the only writer of `drag.x` while a finger is down. Gesture state always returns to 0 when the
/// gesture ends or is cancelled (a scroll view or toggle taking the touch), so the hub can never stay off-centre.
private struct HubSwipe: ViewModifier {
    let drag: SwipeDrag
    let onSwipe: (Int) -> Void
    @GestureState private var tracking: CGFloat = 0

    /// Furthest the hub follows the finger before the swipe commits.
    static let reach: CGFloat = 220
    private static let settle = Animation.spring(response: 0.32, dampingFraction: 0.86)

    func body(content: Content) -> some View {
        content
            .simultaneousGesture(
                DragGesture(minimumDistance: 14)
                    .updating($tracking) { value, state, _ in
                        if let dx = Self.sideways(value) { state = Self.clamped(dx) }
                    }
                    .onEnded { value in
                        withAnimation(Self.settle) { drag.x = 0 }
                        guard let dx = Self.sideways(value) else { return }
                        let flick = value.predictedEndTranslation.width
                        if abs(dx) > 60 || (abs(flick) > 140 && (flick < 0) == (dx < 0)) {
                            onSwipe(dx < 0 ? 1 : -1)
                        }
                    }
            )
            .onChange(of: tracking) { _, x in
                if x == 0 {
                    withAnimation(Self.settle) { drag.x = 0 }
                } else {
                    drag.x = x
                }
            }
    }

    static func clamped(_ dx: CGFloat) -> CGFloat { min(max(dx, -reach), reach) }

    /// The drag's sideways travel, when it is clearly sideways rather than a scroll.
    private static func sideways(_ value: DragGesture.Value) -> CGFloat? {
        let dx = value.translation.width
        return abs(dx) > abs(value.translation.height) * 1.6 ? dx : nil
    }
}
