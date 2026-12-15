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
            bookmarksDirectory: bookmarksDirectory,
            useUserDefaultsBookmarkFallback: true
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
    @ObservedObject private var library = LibraryMetadataStore.shared

    init(game: GameEntry, bookmarksDirectory: URL?) {
        self.game = game
        self.bookmarksDirectory = bookmarksDirectory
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
                VStack(spacing: 6) {
                    Image(systemName: "opticaldisc.fill")
                        .font(.system(size: 30, weight: .semibold))
                    Text(game.displayName)
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .padding(.horizontal, 6)
                }
                .foregroundStyle(Color.white.opacity(0.85))
            }
        }
        .clipped()
        .accessibilityHidden(true)
    }
}

// MARK: - Dashboard

/// The Metal360 home screen: four curved metal blades (Games, Saves, Connect, System).
/// Closed blades stand as spines on the left and right edges; tap one, swipe, or press LB/RB to open it.
public struct BladesDashboardView: View {
    @ObservedObject public var viewModel: BladesLauncherViewModel
    @Namespace private var spines
    @State private var forward = true

    public init(viewModel: BladesLauncherViewModel) {
        self.viewModel = viewModel
    }

    private var active: BladeTab { viewModel.selectedBlade.dashboardBlade }

    public var body: some View {
        GeometryReader { geo in
            let compact = geo.size.width < 600
            let spineWidth: CGFloat = compact ? 30 : 46
            let bulge: CGFloat = compact ? 7 : 11
            let order = BladeTab.dashboardBlades
            let activeIndex = order.firstIndex(of: active) ?? 0

            ZStack {
                backdrop(size: geo.size)

                HStack(spacing: 0) {
                    spineStack(Array(order[..<activeIndex]), edge: .trailing, width: spineWidth, bulge: bulge, compact: compact)
                    openBlade(compact: compact, wide: geo.size.width >= 820)
                        .padding(.horizontal, activeIndex == 0 || activeIndex == order.count - 1 ? 4 : 2)
                    spineStack(Array(order[(activeIndex + 1)...]), edge: .leading, width: spineWidth, bulge: bulge, compact: compact)
                }
                .padding(.vertical, compact ? 6 : 12)
                .padding(.horizontal, compact ? 4 : 10)
            }
            .animation(.spring(response: 0.42, dampingFraction: 0.86), value: active)
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 30)
                .onEnded { value in
                    let dx = value.translation.width
                    guard abs(dx) > 70, abs(dx) > abs(value.translation.height) * 1.6 else { return }
                    step(dx < 0 ? 1 : -1)
                }
        )
    }

    private func step(_ delta: Int) {
        let order = BladeTab.dashboardBlades
        guard let index = order.firstIndex(of: active) else { return }
        let target = min(max(index + delta, 0), order.count - 1)
        open(order[target])
    }

    private func open(_ blade: BladeTab) {
        guard blade != active else { return }
        let order = BladeTab.dashboardBlades
        forward = (order.firstIndex(of: blade) ?? 0) > (order.firstIndex(of: active) ?? 0)
        viewModel.selectBlade(blade)
    }

    // MARK: Backdrop

    private func backdrop(size: CGSize) -> some View {
        let glow = BladesTheme.accent(for: active)
        let second = BladesTheme.secondaryAccent(for: active)
        return ZStack {
            BladesTheme.canvasBackground
            RadialGradient(colors: [glow.opacity(0.30), glow.opacity(0.06), .clear], center: UnitPoint(x: 0.5, y: 0.08),
                           startRadius: 10, endRadius: max(size.width, size.height) * 0.75)
            RadialGradient(colors: [second.opacity(0.12), .clear], center: UnitPoint(x: 0.9, y: 0.95),
                           startRadius: 10, endRadius: max(size.width, size.height) * 0.6)
            BrushedGrain(opacity: 0.035)
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.45), value: active)
    }

    // MARK: Spines

    private func spineStack(_ blades: [BladeTab], edge: HorizontalEdge, width: CGFloat, bulge: CGFloat, compact: Bool) -> some View {
        HStack(spacing: -bulge) {
            ForEach(Array(blades.enumerated()), id: \.element) { index, blade in
                spine(blade, edge: edge, width: width, bulge: bulge, compact: compact)
                    // Spines nearer the open blade sit on top, like a fanned stack.
                    .zIndex(edge == .trailing ? Double(index) : Double(blades.count - index))
            }
        }
    }

    private func spine(_ blade: BladeTab, edge: HorizontalEdge, width: CGFloat, bulge: CGFloat, compact: Bool) -> some View {
        let tint = BladesTheme.accent(for: blade)
        let shape = BladeSpineShape(curvedEdge: edge, bulge: bulge)
        return Button {
            open(blade)
        } label: {
            ZStack {
                shape.fill(BladesTheme.brushedSilver)
                BrushedGrain(opacity: 0.22).clipShape(shape)
                shape.fill(LinearGradient(colors: [tint.opacity(0.22), .clear], startPoint: edge == .trailing ? .trailing : .leading,
                                          endPoint: edge == .trailing ? .leading : .trailing))
                // Neon glow along the bowed edge, then a white specular rim on top of it.
                BladeSpineEdge(curvedEdge: edge, bulge: bulge)
                    .stroke(tint, lineWidth: 2.5)
                    .shadow(color: tint.opacity(0.9), radius: 6)
                BladeSpineEdge(curvedEdge: edge, bulge: bulge)
                    .stroke(Color.white.opacity(0.75), lineWidth: 0.75)
                    .offset(x: edge == .trailing ? -1.5 : 1.5)

                VStack(spacing: 10) {
                    Image(systemName: blade.dashboardSymbol)
                        .font(.system(size: compact ? 12 : 15, weight: .bold))
                        .foregroundStyle(Color.black.opacity(0.72))
                        .padding(.top, compact ? 14 : 20)
                    Text(blade.dashboardTitle.uppercased())
                        .font(.system(size: compact ? 12 : 15, weight: .heavy, design: .rounded))
                        .tracking(compact ? 1.5 : 2.5)
                        .foregroundStyle(Color.black.opacity(0.78))
                        .fixedSize()
                        .rotationEffect(.degrees(-90))
                        .frame(width: width - bulge, height: compact ? 90 : 130)
                    Spacer(minLength: 0)
                }
                .padding(edge == .trailing ? .trailing : .leading, bulge)
            }
            .frame(width: width)
            .compositingGroup()
            .shadow(color: .black.opacity(0.55), radius: 6, x: edge == .trailing ? 3 : -3)
            .contentShape(shape)
        }
        .buttonStyle(BladePressStyle())
        .matchedGeometryEffect(id: blade, in: spines)
        .accessibilityLabel("\(blade.dashboardTitle) blade")
        .accessibilityHint("Opens \(blade.dashboardTitle)")
    }

    // MARK: Open blade

    private func openBlade(compact: Bool, wide: Bool) -> some View {
        let tint = BladesTheme.accent(for: active)
        let shape = RoundedRectangle(cornerRadius: compact ? 22 : 28, style: .continuous)
        return VStack(spacing: 0) {
            header(compact: compact)
            ScrollView {
                bladeContent(compact: compact, wide: wide)
                    .padding(.horizontal, compact ? 12 : 20)
                    .padding(.top, 6)
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            .id(active)
            .transition(.push(from: forward ? .trailing : .leading))
            footer
        }
        .background(shape.fill(BladesTheme.gunmetal))
        .background(BrushedGrain(opacity: 0.05).clipShape(shape))
        .overlay(
            shape.strokeBorder(
                LinearGradient(colors: [tint.opacity(0.85), Color.white.opacity(0.18), Color.white.opacity(0.04)], startPoint: .top, endPoint: .bottom),
                lineWidth: 1.25
            )
        )
        .clipShape(shape)
        .shadow(color: tint.opacity(0.25), radius: 18)
        .frame(maxWidth: .infinity)
    }

    private func header(compact: Bool) -> some View {
        let tint = BladesTheme.accent(for: active)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("METAL360")
                    .font(.system(size: 11, weight: .black, design: .rounded))
                    .tracking(2)
                    .foregroundStyle(BladesTheme.silver)
                Spacer()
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
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(active.dashboardTitle)
                    .font(.system(size: compact ? 30 : 38, weight: .heavy, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)
                Text(active.dashboardSubtitle)
                    .font(.system(size: compact ? 12 : 14, weight: .medium, design: .rounded))
                    .foregroundStyle(BladesTheme.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            Capsule()
                .fill(LinearGradient(colors: [tint, BladesTheme.secondaryAccent(for: active).opacity(0.6), .clear], startPoint: .leading, endPoint: .trailing))
                .frame(height: 2)
                .shadow(color: tint.opacity(0.9), radius: 4)
        }
        .padding(.horizontal, compact ? 14 : 22)
        .padding(.top, compact ? 12 : 18)
        .padding(.bottom, 8)
    }

    @ViewBuilder private var footer: some View {
        if let error = viewModel.errorMessage {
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
        } else if viewModel.isControllerConnected {
            HStack(spacing: 14) {
                prompt("LB RB", "Blades")
                prompt("A", "Select")
                prompt("B", "Back")
                prompt("Y", "Logs")
            }
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(Color.black.opacity(0.25))
        }
    }

    private func prompt(_ key: String, _ label: String) -> some View {
        HStack(spacing: 5) {
            Text(key)
                .font(.system(size: 10, weight: .black, design: .rounded))
                .foregroundStyle(Color.black)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(BladesTheme.silver))
            Text(label)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(BladesTheme.textSecondary)
        }
    }

    @ViewBuilder
    private func bladeContent(compact: Bool, wide: Bool) -> some View {
        switch active {
        case .home, .games:
            GamesBladeView(viewModel: viewModel, isWide: wide, isCompact: compact)
        case .saveStates:
            SaveStatesBladeView(viewModel: viewModel)
        case .splitScreen:
            ConnectBladeView(viewModel: viewModel)
        case .settings:
            SettingsBladeView(viewModel: viewModel)
        }
    }
}
