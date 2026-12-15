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
                // Specular sheen across the procedural cover, like light on a glossy case.
                LinearGradient(colors: [Color.white.opacity(0.16), .clear, .clear, Color.black.opacity(0.25)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                VStack(spacing: 6) {
                    Image(systemName: "opticaldisc.fill")
                        .font(.system(size: 30, weight: .semibold))
                        .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                    if showsTitle {
                        Text(game.displayName)
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .padding(.horizontal, 6)
                    }
                }
                .foregroundStyle(Color.white.opacity(0.85))
            }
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
                    bladesStage(size: geo.size)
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

    /// Obsidian floor, a glow in the open hub's colour, and the orbit ring gliding with the hub position (parallax).
    private func backdrop(size: CGSize, panorama: Bool) -> some View {
        let glow = BladesTheme.accent(for: active)
        let second = BladesTheme.secondaryAccent(for: active)
        let span = max(size.width, size.height)
        let parallax = -CGFloat(activeIndex) * size.width * 0.14 + dragX * 0.25
        return BladesTheme.obsidian
            .overlay {
                ZStack {
                    RadialGradient(colors: [glow.opacity(0.26), glow.opacity(0.05), .clear], center: UnitPoint(x: 0.25, y: 0.0),
                                   startRadius: 10, endRadius: span * 0.7)
                    RadialGradient(colors: [second.opacity(0.10), .clear], center: UnitPoint(x: 0.95, y: 0.9),
                                   startRadius: 10, endRadius: span * 0.55)
                    OrbitRing()
                        .frame(width: span * 1.5, height: span * 0.36)
                        .offset(x: parallax + size.width * 0.3, y: panorama ? -size.height * 0.28 : -size.height * 0.1)
                        // On a phone the ring stays behind the hub header, never between the cards.
                        .mask(LinearGradient(stops: [.init(color: .white, location: 0), .init(color: .white, location: panorama ? 0.16 : 0.5),
                                                     .init(color: .clear, location: panorama ? 0.30 : 0.85)],
                                             startPoint: .top, endPoint: .bottom))
                    BrushedGrain(opacity: 0.03)
                }
            }
            .clipped()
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
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .foregroundStyle(BladesTheme.textSecondary)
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
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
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
                HStack(alignment: .firstTextBaseline, spacing: 22) {
                    ForEach(rotated, id: \.self) { blade in
                        pivotTitle(blade)
                    }
                }
                .padding(.leading, margin - 2)
                .offset(x: dragX * 0.5)
                .id(active)
                .transition(.push(from: forward ? .trailing : .leading))
            }
            .clipped()
    }

    private func pivotTitle(_ blade: BladeTab) -> some View {
        let isActive = blade == active
        return Button {
            open(blade)
        } label: {
            Text(blade.hubTitle)
                .font(.system(size: 48, weight: .light))
                .tracking(-0.8)
                .foregroundStyle(isActive ? BladesTheme.textPrimary : Color.white.opacity(0.24))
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

    private func bladesStage(size: CGSize) -> some View {
        let roomy = size.height >= 560
        let spineWidth: CGFloat = roomy ? 56 : 44
        let curve: CGFloat = roomy ? 16 : 11
        let gap: CGFloat = 4
        let order = BladeTab.dashboardBlades
        let before = Array(order[..<activeIndex])
        let after = Array(order[(activeIndex + 1)...])
        let spinesWidth = CGFloat(order.count - 1) * (spineWidth - curve)
        return HStack(spacing: gap - curve) {
            if !before.isEmpty { spineStack(before, curve: curve, width: spineWidth, roomy: roomy) }
            openBlade(curve: curve, roomy: roomy, wide: size.width - spinesWidth >= 620)
            if !after.isEmpty { spineStack(after, curve: -curve, width: spineWidth, roomy: roomy) }
        }
        .padding(.vertical, roomy ? 14 : 6)
        .padding(.horizontal, roomy ? 14 : 6)
    }

    private func spineStack(_ blades: [BladeTab], curve: CGFloat, width: CGFloat, roomy: Bool) -> some View {
        HStack(spacing: -abs(curve)) {
            ForEach(Array(blades.enumerated()), id: \.element) { index, blade in
                spine(blade, curve: curve, width: width, roomy: roomy)
                    // Spines nearer the open blade sit on top, like a fanned stack.
                    .zIndex(curve > 0 ? Double(index) : Double(blades.count - index))
            }
        }
    }

    private func spine(_ blade: BladeTab, curve: CGFloat, width: CGFloat, roomy: Bool) -> some View {
        let tint = BladesTheme.accent(for: blade)
        let shape = BladeSpineShape(curve: curve)
        let band = width - abs(curve)
        return Button {
            open(blade)
        } label: {
            ZStack(alignment: .top) {
                CurvedMetalFill(curve: curve, gradient: BladesTheme.spineMetal)
                BrushedGrain(opacity: 0.10)
                // Light falls from above: a sheen at the top, the floor of the blade in shadow.
                LinearGradient(stops: [
                    .init(color: Color.white.opacity(0.14), location: 0),
                    .init(color: .clear, location: 0.3),
                    .init(color: Color.black.opacity(0.45), location: 1),
                ], startPoint: .top, endPoint: .bottom)
                // Neon arc on the lip facing the open blade.
                BladeSpineEdge(curve: curve)
                    .stroke(tint, lineWidth: 2)
                    .shadow(color: tint.opacity(0.95), radius: 5)

                VStack(spacing: roomy ? 14 : 10) {
                    Image(systemName: blade.dashboardSymbol)
                        .font(.system(size: roomy ? 16 : 13, weight: .semibold))
                        .foregroundStyle(tint)
                        .shadow(color: tint.opacity(0.8), radius: 4)
                    Text(blade.dashboardTitle.uppercased())
                        .font(.system(size: roomy ? 15 : 12, weight: .semibold, design: .rounded))
                        .tracking(roomy ? 3 : 2)
                        .foregroundStyle(Color.white.opacity(0.86))
                        .shadow(color: .black.opacity(0.6), radius: 1, y: 1)
                        .fixedSize()
                        .rotationEffect(.degrees(-90))
                        .frame(width: band * 0.6, height: roomy ? 130 : 92)
                }
                .padding(.top, roomy ? 22 : 14)
                // Sit the label on the darker graphite half of the band, away from the bright lip.
                .frame(width: band * 0.6)
                .frame(maxWidth: .infinity, alignment: curve > 0 ? .leading : .trailing)
                .padding(curve > 0 ? .leading : .trailing, band * 0.06)
            }
            .frame(width: width)
            .clipShape(shape)
            .overlay(
                // Hairline specular rim round the whole blade.
                shape.stroke(LinearGradient(colors: [Color.white.opacity(0.35), Color.white.opacity(0.04)], startPoint: .top, endPoint: .bottom),
                             lineWidth: 0.75)
            )
            .compositingGroup()
            .shadow(color: .black.opacity(0.6), radius: 7, x: curve > 0 ? 4 : -4)
            .contentShape(shape)
        }
        .buttonStyle(BladePressStyle())
        .matchedGeometryEffect(id: blade, in: spines)
        .accessibilityLabel("\(blade.dashboardTitle) blade")
        .accessibilityHint("Opens \(blade.dashboardTitle)")
    }

    private func openBlade(curve: CGFloat, roomy: Bool, wide: Bool) -> some View {
        let tint = BladesTheme.accent(for: active)
        let shape = CurvedBladePanel(curve: curve)
        let inset = curve + (roomy ? 18 : 12)
        return VStack(alignment: .leading, spacing: 0) {
            bladeHeader(roomy: roomy)
                .padding(.horizontal, inset)
                .padding(.top, roomy ? 16 : 10)
            ScrollView {
                hubContent(wide: wide, compact: !roomy)
                    .padding(.horizontal, inset)
                    .padding(.top, roomy ? 14 : 10)
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            .id(active)
            .transition(.push(from: forward ? .trailing : .leading))
            footer
        }
        .background(shape.fill(BladesTheme.gunmetal))
        .background(
            RadialGradient(colors: [tint.opacity(0.14), .clear], center: .top, startRadius: 0, endRadius: 420)
                .clipShape(shape)
        )
        .overlay(
            shape.strokeBorder(
                LinearGradient(colors: [tint.opacity(0.9), Color.white.opacity(0.16), Color.white.opacity(0.04)], startPoint: .top, endPoint: .bottom),
                lineWidth: 1.25
            )
        )
        .clipShape(shape)
        .shadow(color: tint.opacity(0.22), radius: 18)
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
                    .font(.system(size: roomy ? 40 : 30, weight: .light))
                    .tracking(-0.6)
                    .foregroundStyle(BladesTheme.textPrimary)
                    .fixedSize()
                    .padding(.bottom, 8)
                    .overlay(alignment: .bottom) { HubUnderline(blade: active).padding(.horizontal, 2) }
                Text(active.dashboardSubtitle)
                    .font(.system(size: roomy ? 14 : 12, weight: .medium, design: .rounded))
                    .foregroundStyle(BladesTheme.textSecondary)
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
                    .font(.system(size: 11, weight: .bold, design: .rounded))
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
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .lineLimit(1)
                .foregroundStyle(BladesTheme.emerald)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.white.opacity(0.08)))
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
        .font(.system(size: 12, weight: .semibold, design: .rounded))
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
            .font(.system(size: 10, weight: .black, design: .rounded))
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
                .font(.system(size: 11, weight: .semibold, design: .rounded))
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
