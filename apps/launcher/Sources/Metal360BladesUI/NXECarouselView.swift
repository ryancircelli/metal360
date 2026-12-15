// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

#if os(macOS)
import AppKit
typealias NXEPlatformImage = NSImage
#else
import UIKit
typealias NXEPlatformImage = UIImage
#endif

/// In-memory artwork cache so 120 Hz carousel scrolling performs zero disk I/O per frame.
@MainActor
final class NXEArtworkCache {
    static let shared = NXEArtworkCache()
    private var images: [String: NXEPlatformImage] = [:]
    private var misses: Set<String> = []

    func image(for game: GameEntry, bookmarksDirectory: URL?) -> NXEPlatformImage? {
        let key = cacheKey(for: game)
        if let cached = images[key] {
            return cached
        }
        if misses.contains(key) {
            return nil
        }

        if let data = GameArtworkLoader.loadArtworkData(
            for: game,
            bookmarksDirectory: bookmarksDirectory,
            useUserDefaultsBookmarkFallback: true
        ), let decoded = decodeImage(from: data) {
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

    private func decodeImage(from data: Data) -> NXEPlatformImage? {
        #if os(macOS)
        return NSImage(data: data)
        #else
        return UIImage(data: data)
        #endif
    }
}

private func nxeSwiftUIImage(_ image: NXEPlatformImage) -> Image {
    #if os(macOS)
    return Image(nsImage: image)
    #else
    return Image(uiImage: image)
    #endif
}

/// Subtle tactile press feedback for touch-native NXE channel & card controls.
private struct NXETouchButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .opacity(configuration.isPressed ? 0.82 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// MARK: - 2008 NXE-Inspired Stage Backdrop & Curved Silver Horizon Floor

/// Subtle upward-curving horizon floor shape for the bottom ~38% of the console stage.
struct HorizonArcShape: Shape {
    var horizonRatio: CGFloat = 0.62
    var arcLift: CGFloat = 26

    func path(in rect: CGRect) -> Path {
        let baseY = rect.height * horizonRatio
        let edgeY = baseY + arcLift * 0.45
        let controlY = baseY - arcLift
        var path = Path()
        path.move(to: CGPoint(x: 0, y: edgeY))
        path.addQuadCurve(
            to: CGPoint(x: rect.width, y: edgeY),
            control: CGPoint(x: rect.width * 0.46, y: controlY)
        )
        path.addLine(to: CGPoint(x: rect.width, y: rect.height))
        path.addLine(to: CGPoint(x: 0, y: rect.height))
        path.closeSubpath()
        return path
    }
}

/// Exact top rim curve of the silver horizon floor for a crisp metallic highlight.
struct HorizonRimShape: Shape {
    var horizonRatio: CGFloat = 0.62
    var arcLift: CGFloat = 26

    func path(in rect: CGRect) -> Path {
        let baseY = rect.height * horizonRatio
        let edgeY = baseY + arcLift * 0.45
        let controlY = baseY - arcLift
        var path = Path()
        path.move(to: CGPoint(x: 0, y: edgeY))
        path.addQuadCurve(
            to: CGPoint(x: rect.width, y: edgeY),
            control: CGPoint(x: rect.width * 0.46, y: controlY)
        )
        return path
    }
}

/// Diagonal top-half glass gloss overlay for console hero cards.
struct CardGlossSheenShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 0, y: 0))
        path.addLine(to: CGPoint(x: rect.width, y: 0))
        path.addLine(to: CGPoint(x: rect.width, y: rect.height * 0.32))
        path.addQuadCurve(
            to: CGPoint(x: 0, y: rect.height * 0.54),
            control: CGPoint(x: rect.width * 0.45, y: rect.height * 0.42)
        )
        path.closeSubpath()
        return path
    }
}

/// Atmospheric dark-charcoal studio stage with channel-reactive radial glow, subtle active cover art blend, and curved silver floor.
struct NXEStageBackdrop: View {
    let channel: BladeTab
    let gameTint: Color?
    let coverImage: NXEPlatformImage?
    let horizonRatio: CGFloat

    init(
        channel: BladeTab,
        gameTint: Color?,
        coverImage: NXEPlatformImage? = nil,
        horizonRatio: CGFloat = 0.62
    ) {
        self.channel = channel
        self.gameTint = gameTint
        self.coverImage = coverImage
        self.horizonRatio = horizonRatio
    }

    var body: some View {
        GeometryReader { geo in
            let primaryGlow = gameTint ?? BladesTheme.stageGlow(for: channel)
            let secondaryGlow = BladesTheme.secondaryGlow(for: channel)
            let arcLift = min(34, max(18, geo.size.height * 0.065))

            ZStack {
                // Upper atmospheric dark-charcoal backdrop
                LinearGradient(
                    colors: [
                        Color(red: 0.06, green: 0.07, blue: 0.09),
                        Color(red: 0.10, green: 0.12, blue: 0.15),
                        Color(red: 0.13, green: 0.15, blue: 0.18),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )

                // Subtle 2008 NXE-style blurred cover art ambient blend in the upper stage
                if let coverImage {
                    nxeSwiftUIImage(coverImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width * 1.12, height: geo.size.height * (horizonRatio + 0.14))
                        .blur(radius: 28)
                        .saturation(1.15)
                        .opacity(0.28)
                        .clipped()
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .mask(
                            LinearGradient(
                                colors: [
                                    Color.black.opacity(0.95),
                                    Color.black.opacity(0.65),
                                    Color.clear,
                                ],
                                startPoint: .top,
                                endPoint: UnitPoint(x: 0.5, y: horizonRatio + 0.06)
                            )
                        )
                        .transition(.opacity)
                }

                // Subtle channel/game radial studio glow (upper-left / center)
                RadialGradient(
                    colors: [
                        primaryGlow.opacity(0.32),
                        primaryGlow.opacity(0.08),
                        Color.clear,
                    ],
                    center: UnitPoint(x: 0.28, y: 0.36),
                    startRadius: 12,
                    endRadius: max(geo.size.width, geo.size.height) * 0.62
                )

                // Warm amber/emerald secondary rim studio light (upper-right)
                RadialGradient(
                    colors: [
                        secondaryGlow.opacity(0.20),
                        secondaryGlow.opacity(0.04),
                        Color.clear,
                    ],
                    center: UnitPoint(x: 0.80, y: 0.22),
                    startRadius: 10,
                    endRadius: max(geo.size.width, geo.size.height) * 0.48
                )

                // Bottom curved glossy silver/pearl reflective horizon floor
                HorizonArcShape(horizonRatio: horizonRatio, arcLift: arcLift)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.90, green: 0.92, blue: 0.95),
                                Color(red: 0.78, green: 0.81, blue: 0.86),
                                Color(red: 0.65, green: 0.69, blue: 0.75),
                                Color(red: 0.50, green: 0.54, blue: 0.61),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                // Soft studio sheen across the silver floor beneath the front carousel cards
                HorizonArcShape(horizonRatio: horizonRatio, arcLift: arcLift)
                    .fill(
                        RadialGradient(
                            colors: [
                                Color.white.opacity(0.45),
                                primaryGlow.opacity(0.10),
                                Color.clear,
                            ],
                            center: UnitPoint(x: 0.32, y: min(0.84, horizonRatio + 0.10)),
                            startRadius: 10,
                            endRadius: geo.size.width * 0.42
                        )
                    )

                // Crisp luminous top rim highlight on the horizon curve
                HorizonRimShape(horizonRatio: horizonRatio, arcLift: arcLift)
                    .stroke(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0.35),
                                Color.white.opacity(0.92),
                                primaryGlow.opacity(0.55),
                                Color.white.opacity(0.70),
                                Color.white.opacity(0.22),
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        lineWidth: 2.0
                    )
            }
            .animation(.easeInOut(duration: 0.42), value: channel)
        }
        .ignoresSafeArea()
    }
}

// MARK: - Main 2008 NXE Console Home View

public struct NXEConsoleHomeView: View {
    @ObservedObject public var viewModel: BladesLauncherViewModel
    @State private var tappedCardIndex: Int?

    public init(viewModel: BladesLauncherViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        GeometryReader { geo in
            let isPortrait = geo.size.height > geo.size.width
            let isCompactHeight = !isPortrait && geo.size.height < 500
            let horizontalInset: CGFloat = isPortrait ? 20 : (isCompactHeight ? 28 : 48)
            let horizonRatio: CGFloat = isPortrait ? 0.68 : 0.62
            let cardWidth: CGFloat = isPortrait
                ? min(332, max(250, geo.size.width - 76))
                : (isCompactHeight
                    ? min(306, max(256, geo.size.width * 0.36))
                    : min(376, max(310, geo.size.width * 0.37)))
            let cardHeight: CGFloat = isPortrait
                ? min(236, max(196, geo.size.height * 0.28))
                : (isCompactHeight
                    ? min(192, max(164, geo.size.height * 0.48))
                    : min(244, max(206, geo.size.height * 0.42)))

            ZStack(alignment: .topLeading) {
                NXEStageBackdrop(
                    channel: viewModel.selectedBlade,
                    gameTint: activeGameAccent,
                    coverImage: activeStageCoverImage,
                    horizonRatio: horizonRatio
                )

                if isPortrait {
                    // Portrait layout: compact top chrome pill strip above receding channel stack
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Spacer()
                            topRightChrome(isCompactHeight: true, isPortrait: true)
                        }
                        .padding(.horizontal, horizontalInset)
                        .padding(.top, 8)

                        channelStackView(isCompactHeight: false)
                            .padding(.leading, horizontalInset)
                    }
                    .zIndex(60)
                } else {
                    // Landscape layout: upper-left receding vertical channel list + top-right minimal chrome
                    channelStackView(isCompactHeight: isCompactHeight)
                        .padding(.leading, horizontalInset)
                        .padding(.top, isCompactHeight ? 10 : 20)
                        .zIndex(50)

                    VStack {
                        HStack {
                            Spacer()
                            topRightChrome(isCompactHeight: isCompactHeight, isPortrait: false)
                        }
                        .padding(.trailing, isCompactHeight ? 18 : 28)
                        .padding(.top, isCompactHeight ? 10 : 18)
                        Spacer()
                    }
                    .zIndex(60)
                }

                // 3D perspective-receding horizontal glossy card carousel resting on the silver floor
                carouselStage(
                    containerSize: geo.size,
                    leadingInset: horizontalInset,
                    cardWidth: cardWidth,
                    cardHeight: cardHeight,
                    isCompactHeight: isCompactHeight,
                    isPortrait: isPortrait
                )
                .zIndex(30)

                // Bottom console prompts & status strip resting on the silver horizon floor
                VStack {
                    Spacer()
                    bottomFloorBar(isCompactHeight: isCompactHeight || isPortrait)
                        .padding(.horizontal, horizontalInset)
                        .padding(.bottom, isPortrait ? 14 : (isCompactHeight ? 8 : 14))
                }
                .zIndex(70)
            }
        }
    }

    private var activeStageGame: GameEntry? {
        switch viewModel.selectedBlade {
        case .games:
            return viewModel.gamesCardIndex < viewModel.games.count ? viewModel.games[viewModel.gamesCardIndex] : nil
        case .home:
            return viewModel.homeCardIndex == 0 ? (viewModel.selectedGame ?? viewModel.games.first) : nil
        default:
            return nil
        }
    }

    private var activeStageCoverImage: NXEPlatformImage? {
        guard let game = activeStageGame else { return nil }
        return coverImage(for: game)
    }

    private func coverImage(for game: GameEntry) -> NXEPlatformImage? {
        NXEArtworkCache.shared.image(for: game, bookmarksDirectory: viewModel.iosLayout?.bookmarksRootURL)
    }

    private var activeGameAccent: Color? {
        if let game = activeStageGame {
            let hash = abs(game.gameID.unicodeScalars.reduce(5381) { (($0 << 5) &+ $0) &+ Int($1.value) })
            let hue = Double(hash % 360) / 360.0
            return Color(hue: hue, saturation: 0.68, brightness: 0.72)
        }
        return nil
    }

    // MARK: - Upper-Left Receding Vertical Channel Stack

    private func channelStackView(isCompactHeight: Bool) -> some View {
        let all = BladeTab.allCases
        let activeIdx = viewModel.selectedBlade.rawValue
        // Stack the other 4 channels above the active one so upcoming channels recede upward
        let aboveChannels: [BladeTab] = (1..<all.count).reversed().map { step in
            all[(activeIdx + step) % all.count]
        }

        return HStack(alignment: .bottom, spacing: 10) {
            // Subtle vertical channel rail indicator
            VStack(spacing: 4) {
                ForEach(all) { channel in
                    let isCurrent = channel == viewModel.selectedBlade
                    Capsule()
                        .fill(isCurrent ? BladesTheme.accent(for: channel) : Color.white.opacity(0.24))
                        .frame(width: 3, height: isCurrent ? 14 : 5)
                }
            }
            .padding(.bottom, 5)

            VStack(alignment: .leading, spacing: isCompactHeight ? 1 : 3) {
                ForEach(Array(aboveChannels.enumerated()), id: \.element.id) { idx, channel in
                    // idx 0 is farthest at top, idx 3 is closest above active
                    let depth = aboveChannels.count - idx // 4, 3, 2, 1
                    let fontSize: CGFloat = isCompactHeight
                        ? [11.0, 12.0, 13.5, 15.5][idx]
                        : [12.5, 14.0, 16.0, 18.5][idx]
                    let opacity: Double = [0.28, 0.40, 0.56, 0.74][idx]

                    Button {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                            viewModel.selectBlade(channel)
                        }
                    } label: {
                        Text(channel.title)
                            .font(.system(size: fontSize, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.white.opacity(opacity))
                            .padding(.leading, CGFloat(depth) * 1.5)
                            .padding(.vertical, isCompactHeight ? 2 : 3)
                            .padding(.trailing, 20)
                            .frame(minHeight: isCompactHeight ? 20 : 24, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(NXETouchButtonStyle())
                }

                // Active channel at the bottom in crisp bold white with glowing emerald dot
                Button {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                        viewModel.selectBlade(viewModel.selectedBlade)
                    }
                } label: {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(BladesTheme.accent(for: viewModel.selectedBlade))
                            .frame(width: isCompactHeight ? 9 : 11, height: isCompactHeight ? 9 : 11)
                            .shadow(color: BladesTheme.accent(for: viewModel.selectedBlade).opacity(0.95), radius: 6)

                        Text(viewModel.selectedBlade.title)
                            .font(.system(size: isCompactHeight ? 21 : 27, weight: .heavy, design: .rounded))
                            .foregroundStyle(Color.white)
                            .shadow(color: Color.black.opacity(0.55), radius: 6, y: 2)
                    }
                    .padding(.vertical, 2)
                    .padding(.trailing, 16)
                    .contentShape(Rectangle())
                }
                .buttonStyle(NXETouchButtonStyle())
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Channel list, active \(viewModel.selectedBlade.title)")
    }

    // MARK: - Top-Right Minimal Console Chrome

    private func topRightChrome(isCompactHeight: Bool, isPortrait: Bool = false) -> some View {
        HStack(spacing: isPortrait ? 6 : 8) {
            // Compact Metal360 brand pill
            HStack(spacing: 5) {
                Circle()
                    .fill(BladesTheme.accent(for: .home))
                    .frame(width: 6, height: 6)
                Text("METAL360")
                    .font(.system(size: isCompactHeight ? 10 : 11, weight: .black, design: .rounded))
                    .tracking(1.3)
                    .foregroundStyle(Color.white.opacity(0.92))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.black.opacity(0.38)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))

            // Controller-connected badge
            if !isPortrait || viewModel.isControllerConnected {
                HStack(spacing: 5) {
                    Image(systemName: viewModel.isControllerConnected ? "gamecontroller.fill" : "hand.tap.fill")
                        .font(.system(size: 10, weight: .bold))
                    Text(viewModel.isControllerConnected ? (viewModel.connectedControllerName ?? "Controller") : "Touch / Keys")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .lineLimit(1)
                }
                .foregroundStyle(viewModel.isControllerConnected ? BladesTheme.accent(for: .home) : Color.white.opacity(0.80))
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.black.opacity(0.38)))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
            }

            // RAM / library count pill
            HStack(spacing: 5) {
                Image(systemName: "memorychip")
                    .font(.system(size: 10, weight: .semibold))
                Text(isPortrait ? "\(viewModel.games.count) Title\(viewModel.games.count == 1 ? "" : "s")" : "\(viewModel.systemMemoryLabel) • \(viewModel.games.count) Title\(viewModel.games.count == 1 ? "" : "s")")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
            }
            .foregroundStyle(Color.white.opacity(0.78))
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.black.opacity(0.38)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))

            // Orange log alert button (or clean log icon)
            Button {
                viewModel.showDiagnosticsSheet = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: viewModel.failureReport != nil ? "exclamationmark.triangle.fill" : "doc.text.magnifyingglass")
                        .font(.system(size: 11, weight: .bold))
                    if viewModel.failureReport != nil {
                        Text("Log")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                    }
                }
                .foregroundStyle(viewModel.failureReport != nil ? Color.black : Color.white.opacity(0.9))
                .padding(.horizontal, viewModel.failureReport != nil ? 9 : 7)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(viewModel.failureReport != nil ? Color.orange : Color.black.opacity(0.38))
                )
                .overlay(
                    Capsule().strokeBorder(
                        viewModel.failureReport != nil ? Color.orange.opacity(0.9) : Color.white.opacity(0.16),
                        lineWidth: 1
                    )
                )
            }
            .buttonStyle(.plain)
            .help("Diagnostics & iCloud Logs")
            .accessibilityLabel("Diagnostics and logs")

            // Quick Touch Pad button
            Button {
                viewModel.showTouchGamepadEditor = true
            } label: {
                Image(systemName: "dpad.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.9))
                    .padding(6)
                    .background(Circle().fill(Color.black.opacity(0.38)))
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("Touch Gamepad Studio")
            .accessibilityLabel("Touch Gamepad Studio")
        }
    }

    // MARK: - 3D Perspective-Receding Glossy Card Carousel

    private func carouselStage(
        containerSize: CGSize,
        leadingInset: CGFloat,
        cardWidth: CGFloat,
        cardHeight: CGFloat,
        isCompactHeight: Bool,
        isPortrait: Bool = false
    ) -> some View {
        let count = viewModel.cardCount(for: viewModel.selectedBlade)
        let selectedIdx = viewModel.currentCardIndex
        // Anchor the front card so its bottom edge rests firmly onto the silver horizon floor
        let frontCenterY = containerSize.height * (isPortrait ? 0.62 : (isCompactHeight ? 0.56 : 0.57))
        let frontCenterX = isPortrait
            ? max(leadingInset + cardWidth * 0.5, containerSize.width * 0.45)
            : (leadingInset + cardWidth * 0.5)

        return ZStack {
            ForEach(0..<count, id: \.self) { index in
                let delta = index - selectedIdx
                if delta >= -1 && delta <= 4 {
                    let metrics = cardMetrics(
                        delta: delta,
                        cardWidth: cardWidth,
                        isCompactHeight: isCompactHeight,
                        isPortrait: isPortrait
                    )
                    let isFront = delta == 0
                    let tapPulse: CGFloat = (tappedCardIndex == index) ? 0.96 : 1.0

                    carouselCardView(
                        channel: viewModel.selectedBlade,
                        index: index,
                        isFront: isFront,
                        width: cardWidth,
                        height: cardHeight,
                        isCompactHeight: isCompactHeight
                    )
                    .contentShape(Rectangle())
                    .scaleEffect(metrics.scale * tapPulse, anchor: .center)
                    .rotation3DEffect(
                        .degrees(metrics.rotationY),
                        axis: (x: 0, y: 1, z: 0),
                        perspective: 0.45
                    )
                    .opacity(metrics.opacity)
                    .position(
                        x: frontCenterX + metrics.xOffset,
                        y: frontCenterY + metrics.yOffset
                    )
                    .zIndex(Double(100 - abs(delta) * 10 - (delta < 0 ? 50 : 0)))
                    .allowsHitTesting(delta >= 0)
                    .onTapGesture {
                        withAnimation(.easeOut(duration: 0.08)) {
                            tappedCardIndex = index
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.78)) {
                                if tappedCardIndex == index {
                                    tappedCardIndex = nil
                                }
                            }
                        }
                        // Touch-native: tapping ANY card (active or receding) immediately selects AND invokes its primary action.
                        viewModel.activateCard(at: index)
                    }
                }
            }
        }
        .animation(.spring(response: 0.36, dampingFraction: 0.82), value: selectedIdx)
        .animation(.spring(response: 0.36, dampingFraction: 0.84), value: viewModel.selectedBlade)
    }

    private struct CarouselMetrics {
        let scale: CGFloat
        let opacity: Double
        let xOffset: CGFloat
        let yOffset: CGFloat
        let rotationY: Double
    }

    private func cardMetrics(delta: Int, cardWidth: CGFloat, isCompactHeight: Bool, isPortrait: Bool = false) -> CarouselMetrics {
        if delta < 0 {
            return CarouselMetrics(
                scale: 1.06,
                opacity: 0.0,
                xOffset: -cardWidth * 0.78,
                yOffset: 10,
                rotationY: 8
            )
        }
        let scales: [CGFloat] = [1.0, 0.86, 0.74, 0.64, 0.56]
        let opacities: [Double] = [1.0, 0.92, 0.78, 0.62, 0.46]
        let rotations: [Double] = [0, -10, -13, -15, -17]
        let ySteps: [CGFloat] = isCompactHeight
            ? [0, -13, -24, -33, -40]
            : [0, -18, -33, -46, -56]
        let xFractions: [CGFloat] = isPortrait
            ? [0, 0.58, 1.04, 1.44, 1.78]
            : [0, 0.78, 1.38, 1.88, 2.30]

        let clamped = min(delta, 4)
        return CarouselMetrics(
            scale: scales[clamped],
            opacity: opacities[clamped],
            xOffset: cardWidth * xFractions[clamped],
            yOffset: ySteps[clamped],
            rotationY: rotations[clamped]
        )
    }

    // MARK: - Glossy Card Shell + Real Cover Art + Inverted Horizon Reflection

    private func glossyCard<Content: View>(
        accent: Color,
        isFront: Bool,
        width: CGFloat,
        height: CGFloat,
        customGradient: LinearGradient? = nil,
        coverImage: NXEPlatformImage? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let cardShape = RoundedRectangle(cornerRadius: 18, style: .continuous)

        let cardBody = ZStack {
            if let coverImage {
                nxeSwiftUIImage(coverImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: height)
                    .clipped()
                    .clipShape(cardShape)
                // Dark bottom scrim for crisp title, badges, and button legibility
                cardShape.fill(
                    LinearGradient(
                        stops: [
                            .init(color: Color.black.opacity(0.24), location: 0.0),
                            .init(color: Color.black.opacity(0.18), location: 0.36),
                            .init(color: Color.black.opacity(0.68), location: 0.70),
                            .init(color: Color.black.opacity(0.88), location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            } else if let customGradient {
                cardShape.fill(customGradient)
                cardShape.fill(
                    LinearGradient(
                        colors: [Color.black.opacity(0.18), Color.black.opacity(0.66)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            } else {
                cardShape.fill(BladesTheme.glossyCardGradient(accent: accent, isFront: isFront))
            }

            // Classic 2008 diagonal glossy glass sheen across the top half
            CardGlossSheenShape()
                .fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(isFront ? 0.28 : 0.16),
                            Color.white.opacity(0.03),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .clipShape(cardShape)

            content()
                .padding(isFront ? 14 : 12)
        }
        .frame(width: width, height: height)
        .overlay(
            cardShape.strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(isFront ? 0.78 : 0.34),
                        accent.opacity(isFront ? 0.85 : 0.32),
                        Color.white.opacity(isFront ? 0.22 : 0.10),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: isFront ? 2.0 : 1.2
            )
        )
        .shadow(color: Color.black.opacity(isFront ? 0.56 : 0.34), radius: isFront ? 18 : 10, x: 0, y: isFront ? 10 : 6)

        return ZStack(alignment: .top) {
            // Faint inverted reflection fading into the silver horizon floor
            if isFront {
                ZStack {
                    if let coverImage {
                        nxeSwiftUIImage(coverImage)
                            .resizable()
                            .scaledToFill()
                            .frame(width: width, height: height)
                            .clipped()
                            .clipShape(cardShape)
                    } else if let customGradient {
                        cardShape.fill(customGradient)
                    } else {
                        cardShape.fill(BladesTheme.glossyCardGradient(accent: accent, isFront: true))
                    }
                    cardShape.fill(accent.opacity(0.14))
                }
                .frame(width: width, height: height)
                .scaleEffect(x: 1, y: -1, anchor: .center)
                .frame(height: 44, alignment: .top)
                .clipped()
                .mask(
                    LinearGradient(
                        colors: [Color.black.opacity(0.32), Color.black.opacity(0.0)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .blur(radius: 1.4)
                .offset(y: height + 3)
                .allowsHitTesting(false)
            }

            cardBody
        }
        .frame(width: width, height: height)
    }

    // MARK: - Channel Card Content Routing

    @ViewBuilder
    private func carouselCardView(
        channel: BladeTab,
        index: Int,
        isFront: Bool,
        width: CGFloat,
        height: CGFloat,
        isCompactHeight: Bool
    ) -> some View {
        switch channel {
        case .home:
            homeChannelCard(index: index, isFront: isFront, width: width, height: height, isCompact: isCompactHeight)
        case .games:
            gamesChannelCard(index: index, isFront: isFront, width: width, height: height, isCompact: isCompactHeight)
        case .saveStates:
            saveStatesChannelCard(index: index, isFront: isFront, width: width, height: height, isCompact: isCompactHeight)
        case .splitScreen:
            splitScreenChannelCard(index: index, isFront: isFront, width: width, height: height, isCompact: isCompactHeight)
        case .settings:
            settingsChannelCard(index: index, isFront: isFront, width: width, height: height, isCompact: isCompactHeight)
        }
    }

    // MARK: - Channel 0: My Metal360 (Home)

    @ViewBuilder
    private func homeChannelCard(
        index: Int,
        isFront: Bool,
        width: CGFloat,
        height: CGFloat,
        isCompact: Bool
    ) -> some View {
        switch index {
        case 0:
            // Card 0: Featured / Resume Game
            if let game = viewModel.selectedGame ?? viewModel.games.first {
                let saveBadge = viewModel.saveStatusBadge(for: game)
                let artwork = coverImage(for: game)
                glossyCard(
                    accent: BladesTheme.accent(for: .home),
                    isFront: isFront,
                    width: width,
                    height: height,
                    customGradient: BladesTheme.coverGradient(for: game.gameID),
                    coverImage: artwork
                ) {
                    VStack(alignment: .leading, spacing: isCompact ? 6 : 10) {
                        HStack {
                            cardBadge("FEATURED", icon: "star.fill", tint: BladesTheme.accent(for: .home))
                            Spacer()
                            readinessPill(for: game)
                            if !isFront {
                                gameSettingsIconButton(for: game)
                            }
                        }

                        Spacer(minLength: 0)

                        HStack(spacing: 10) {
                            if artwork == nil {
                                gameMiniEmblem(for: game, size: isCompact ? 38 : 48)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(game.displayName)
                                    .font(.system(size: isCompact ? 16 : 20, weight: .heavy, design: .rounded))
                                    .foregroundStyle(Color.white)
                                    .shadow(color: .black.opacity(0.65), radius: 4, y: 1)
                                    .lineLimit(2)
                                if let saveBadge {
                                    Label(saveBadge, systemImage: "checkmark.seal.fill")
                                        .font(.system(size: isCompact ? 10 : 11, weight: .bold, design: .rounded))
                                        .foregroundStyle(BladesTheme.accent(for: .home))
                                } else {
                                    Text("v\(game.version) • \(game.titleKey)")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(Color.white.opacity(0.80))
                                }
                            }
                        }

                        if isFront {
                            HStack(spacing: 8) {
                                #if os(iOS)
                                if !game.source.isReadyToLaunch {
                                    compactCardButton(
                                        "Import Game (.m360)",
                                        icon: "opticaldisc.fill",
                                        tint: BladesTheme.accent(for: .home),
                                        isPrimary: true
                                    ) {
                                        viewModel.triggerM360Import(context: .games(gameID: game.gameID))
                                    }
                                } else {
                                    compactCardButton(
                                        "Play Now",
                                        icon: "play.fill",
                                        tint: BladesTheme.accent(for: .home),
                                        isPrimary: true
                                    ) {
                                        viewModel.launchGame(game, saveState: nil)
                                    }
                                }
                                #else
                                compactCardButton(
                                    "Play Now",
                                    icon: "play.fill",
                                    tint: BladesTheme.accent(for: .home),
                                    isPrimary: true
                                ) {
                                    viewModel.launchGame(game, saveState: nil)
                                }
                                #endif
                                if let latest = game.saveStates.first {
                                    compactCardButton(
                                        "Resume",
                                        icon: "arrow.uturn.forward.circle.fill",
                                        tint: BladesTheme.accent(for: .saveStates),
                                        isPrimary: false
                                    ) {
                                        viewModel.launchGame(game, saveState: latest)
                                    }
                                }
                                compactCardButton(
                                    "Game Settings",
                                    icon: "gearshape.fill",
                                    tint: BladesTheme.accent(for: .settings),
                                    isPrimary: false
                                ) {
                                    viewModel.openGameSettings(for: game)
                                }
                            }
                        }
                    }
                }
            } else {
                standardFeatureCard(
                    accent: BladesTheme.accent(for: .home),
                    badge: "CONSOLE HOME",
                    icon: "opticaldisc.fill",
                    title: "Welcome to Metal360",
                    subtitle: "Import a retail Xbox 360 .m360 archive — routed automatically by Title ID.",
                    actionTitle: "Import Game (.m360)",
                    actionIcon: "opticaldisc.fill",
                    isFront: isFront,
                    width: width,
                    height: height,
                    isCompact: isCompact
                ) {
                    viewModel.triggerM360Import(context: .games(gameID: nil))
                }
            }

        case 1:
            // Card 1: Game Library
            standardFeatureCard(
                accent: BladesTheme.accent(for: .games),
                badge: "\(viewModel.games.count) TITLE\(viewModel.games.count == 1 ? "" : "S")",
                icon: "gamecontroller.fill",
                title: "Game Library",
                subtitle: viewModel.games.isEmpty
                    ? "Browse installed titles and check asset readiness."
                    : viewModel.games.map(\.displayName).prefix(2).joined(separator: " • "),
                actionTitle: "Open Games",
                actionIcon: "chevron.right.circle.fill",
                isFront: isFront,
                width: width,
                height: height,
                isCompact: isCompact
            ) {
                viewModel.selectBlade(.games)
            }

        case 2:
            // Card 2: Touch Gamepad Studio
            standardFeatureCard(
                accent: Color(red: 0.20, green: 0.78, blue: 0.86),
                badge: viewModel.settings.touchPad.thumbstickMode.displayName.uppercased(),
                icon: "dpad.fill",
                title: "Touch Gamepad Studio",
                subtitle: "Test virtual controls live or customize button positions, opacity & haptics.",
                actionTitle: "Open Studio",
                actionIcon: "slider.horizontal.below.rectangle",
                isFront: isFront,
                width: width,
                height: height,
                isCompact: isCompact
            ) {
                viewModel.showTouchGamepadEditor = true
            }

        case 3:
            // Card 3: Universal .m360 Import (auto-routed by Title ID / Game ID)
            let accent = BladesTheme.accent(for: .saveStates)
            glossyCard(accent: accent, isFront: isFront, width: width, height: height) {
                VStack(alignment: .leading, spacing: isCompact ? 6 : 10) {
                    HStack {
                        cardBadge("M360 ARCHIVE", icon: "opticaldisc.fill", tint: accent)
                        Spacer()
                        Image(systemName: "opticaldisc.fill")
                            .font(.system(size: isCompact ? 20 : 26, weight: .bold))
                            .foregroundStyle(accent.opacity(0.92))
                    }

                    Spacer(minLength: 0)

                    Text("Import Game (.m360)")
                        .font(.system(size: isCompact ? 15 : 19, weight: .heavy, design: .rounded))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)

                    Text("Auto-matches any installed game by Xbox 360 Title ID — Feather-safe copy or in-place link.")
                        .font(.system(size: isCompact ? 11 : 12))
                        .foregroundStyle(Color.white.opacity(0.76))
                        .lineLimit(2)

                    if isFront {
                        HStack(spacing: 6) {
                            compactCardButton(
                                viewModel.isImporting ? "Importing…" : "Import Game (.m360)",
                                icon: "opticaldisc.fill",
                                tint: accent,
                                isPrimary: true
                            ) {
                                viewModel.triggerM360Import(context: .games(gameID: nil))
                            }
                            compactCardButton(
                                "Link In-Place",
                                icon: "link",
                                tint: accent,
                                isPrimary: false
                            ) {
                                viewModel.triggerM360LinkImport(context: .games(gameID: nil))
                            }
                            #if os(iOS)
                            compactCardButton(
                                "From URL…",
                                icon: "network",
                                tint: accent,
                                isPrimary: false
                            ) {
                                viewModel.triggerURLDownload()
                            }
                            #endif
                        }
                    }
                }
            }

        default:
            // Card 4: Diagnostics & iCloud Logs
            let hasFailure = viewModel.failureReport != nil
            let tint = hasFailure ? Color.orange : BladesTheme.accent(for: .settings)
            glossyCard(accent: tint, isFront: isFront, width: width, height: height) {
                VStack(alignment: .leading, spacing: isCompact ? 6 : 10) {
                    HStack {
                        cardBadge(
                            hasFailure ? "LAST RUN ALERT" : "DIAGNOSTICS",
                            icon: hasFailure ? "exclamationmark.triangle.fill" : "stethoscope",
                            tint: tint
                        )
                        Spacer()
                        Image(systemName: hasFailure ? "exclamationmark.bubble.fill" : "icloud.and.arrow.up")
                            .font(.system(size: isCompact ? 20 : 24, weight: .bold))
                            .foregroundStyle(tint)
                    }

                    Spacer(minLength: 0)

                    Text("Diagnostics & iCloud Logs")
                        .font(.system(size: isCompact ? 15 : 19, weight: .heavy, design: .rounded))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)

                    Text(viewModel.failureReport?.title ?? "Inspect session logs, crash breadcrumbs, and export to iCloud Drive in 1 tap.")
                        .font(.system(size: isCompact ? 11 : 12))
                        .foregroundStyle(Color.white.opacity(0.76))
                        .lineLimit(2)

                    if isFront {
                        HStack(spacing: 8) {
                            DiagnosticExportControls(viewModel: viewModel, title: "Save to iCloud")
                            compactCardButton("Logs", icon: "doc.text.magnifyingglass", tint: tint, isPrimary: false) {
                                viewModel.showDiagnosticsSheet = true
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Channel 1: Games

    @ViewBuilder
    private func gamesChannelCard(
        index: Int,
        isFront: Bool,
        width: CGFloat,
        height: CGFloat,
        isCompact: Bool
    ) -> some View {
        if index < viewModel.games.count {
            let game = viewModel.games[index]
            let saveBadge = viewModel.saveStatusBadge(for: game)
            let artwork = coverImage(for: game)
            glossyCard(
                accent: BladesTheme.accent(for: .games),
                isFront: isFront,
                width: width,
                height: height,
                customGradient: BladesTheme.coverGradient(for: game.gameID),
                coverImage: artwork
            ) {
                VStack(alignment: .leading, spacing: isCompact ? 6 : 10) {
                    HStack(spacing: 6) {
                        cardBadge(game.gameID.uppercased(), icon: "opticaldisc.fill", tint: BladesTheme.accent(for: .games))
                        Spacer()
                        readinessPill(for: game)
                        if !isFront {
                            gameSettingsIconButton(for: game)
                        }
                    }

                    Spacer(minLength: 0)

                    HStack(spacing: 10) {
                        if artwork == nil {
                            gameMiniEmblem(for: game, size: isCompact ? 40 : 50)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(game.displayName)
                                .font(.system(size: isCompact ? 16 : 20, weight: .heavy, design: .rounded))
                                .foregroundStyle(Color.white)
                                .shadow(color: .black.opacity(0.65), radius: 4, y: 1)
                                .lineLimit(2)
                            if let m360 = game.m360Metadata {
                                Text(m360.badgeSummary)
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundStyle(BladesTheme.accent(for: .games))
                                    .lineLimit(1)
                            }
                            Text(saveBadge ?? "v\(game.version) • \(game.titleKey)")
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .foregroundStyle(saveBadge != nil ? BladesTheme.accent(for: .home) : Color.white.opacity(0.80))
                                .lineLimit(1)
                        }
                    }

                    if isFront {
                        HStack(spacing: 8) {
                            #if os(iOS)
                            if !game.source.isReadyToLaunch {
                                compactCardButton(
                                    "Import Game (.m360)",
                                    icon: "opticaldisc.fill",
                                    tint: BladesTheme.accent(for: .games),
                                    isPrimary: true
                                ) {
                                    viewModel.triggerM360Import(context: .games(gameID: game.gameID))
                                }
                            } else {
                                compactCardButton(
                                    "Play",
                                    icon: "play.fill",
                                    tint: BladesTheme.accent(for: .games),
                                    isPrimary: true
                                ) {
                                    viewModel.launchGame(game, saveState: nil)
                                }
                            }
                            #else
                            compactCardButton(
                                GamesBladeView.isEmbeddedModule(game) ? "Play" : "Launch Solo",
                                icon: "play.fill",
                                tint: BladesTheme.accent(for: .games),
                                isPrimary: true
                            ) {
                                viewModel.launchGame(game, saveState: nil)
                            }
                            #endif

                            if let latest = game.saveStates.first {
                                compactCardButton(
                                    "Resume",
                                    icon: "arrow.uturn.forward.circle.fill",
                                    tint: BladesTheme.accent(for: .saveStates),
                                    isPrimary: false
                                ) {
                                    viewModel.launchGame(game, saveState: latest)
                                }
                            } else {
                                #if os(macOS)
                                compactCardButton(
                                    "Split Screen",
                                    icon: "rectangle.split.2x2.fill",
                                    tint: BladesTheme.accent(for: .splitScreen),
                                    isPrimary: false
                                ) {
                                    viewModel.selectBlade(.splitScreen)
                                }
                                #endif
                            }

                            compactCardButton(
                                "Game Settings",
                                icon: "gearshape.fill",
                                tint: BladesTheme.accent(for: .settings),
                                isPrimary: false
                            ) {
                                viewModel.openGameSettings(for: game)
                            }
                        }
                    }
                }
            }
        } else {
            let accent = BladesTheme.accent(for: .games)
            glossyCard(accent: accent, isFront: isFront, width: width, height: height) {
                VStack(alignment: .leading, spacing: isCompact ? 6 : 10) {
                    HStack {
                        cardBadge("M360 LIBRARY", icon: "opticaldisc.fill", tint: accent)
                        Spacer()
                        Image(systemName: "opticaldisc.fill")
                            .font(.system(size: isCompact ? 20 : 26, weight: .bold))
                            .foregroundStyle(accent.opacity(0.92))
                    }

                    Spacer(minLength: 0)

                    Text("Import Game (.m360)")
                        .font(.system(size: isCompact ? 15 : 19, weight: .heavy, design: .rounded))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)

                    Text("Select any .m360 archive — Metal360 auto-routes it by Title ID to the matching game.")
                        .font(.system(size: isCompact ? 11 : 12))
                        .foregroundStyle(Color.white.opacity(0.76))
                        .lineLimit(2)

                    if isFront {
                        HStack(spacing: 6) {
                            compactCardButton(
                                viewModel.isImporting ? "Importing…" : "Import Game (.m360)",
                                icon: "opticaldisc.fill",
                                tint: accent,
                                isPrimary: true
                            ) {
                                viewModel.triggerM360Import(context: .games(gameID: nil))
                            }
                            compactCardButton(
                                "Link In-Place",
                                icon: "link",
                                tint: accent,
                                isPrimary: false
                            ) {
                                viewModel.triggerM360LinkImport(context: .games(gameID: nil))
                            }
                            #if os(iOS)
                            compactCardButton(
                                "From URL…",
                                icon: "network",
                                tint: accent,
                                isPrimary: false
                            ) {
                                viewModel.triggerURLDownload()
                            }
                            #endif
                        }
                    }
                }
            }
        }
    }

    // MARK: - Channel 2: Save States

    @ViewBuilder
    private func saveStatesChannelCard(
        index: Int,
        isFront: Bool,
        width: CGFloat,
        height: CGFloat,
        isCompact: Bool
    ) -> some View {
        let all = viewModel.allSaveStates
        if !all.isEmpty && index < all.count {
            let pair = all[index]
            let save = pair.save
            let accent = BladesTheme.accent(for: .saveStates)
            glossyCard(accent: accent, isFront: isFront, width: width, height: height) {
                VStack(alignment: .leading, spacing: isCompact ? 6 : 10) {
                    HStack {
                        cardBadge(pair.game.displayName.uppercased(), icon: "tray.full.fill", tint: accent)
                        Spacer()
                        Text(save.formattedSize)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(0.75))
                    }

                    Spacer(minLength: 0)

                    Text(save.name)
                        .font(.system(size: isCompact ? 16 : 20, weight: .heavy, design: .rounded))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)

                    Text("\(save.sceneLabel.map { "\($0) • " } ?? "")\(save.modifiedAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.74))
                        .lineLimit(1)

                    if isFront {
                        HStack(spacing: 8) {
                            compactCardButton("Resume", icon: "play.fill", tint: accent, isPrimary: true) {
                                viewModel.launchGame(pair.game, saveState: save)
                            }
                            Button(role: .destructive) {
                                viewModel.deleteSaveState(save)
                            } label: {
                                Image(systemName: "trash.fill")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(Color.red.opacity(0.9))
                                    .padding(7)
                                    .background(Circle().fill(Color.red.opacity(0.18)))
                            }
                            .buttonStyle(.plain)
                            .help("Delete snapshot")
                        }
                    }
                }
            }
        } else if all.isEmpty && index == 0 {
            standardFeatureCard(
                accent: BladesTheme.accent(for: .saveStates),
                badge: ".REXSP SNAPSHOTS",
                icon: "tray",
                title: "No Save States Yet",
                subtitle: "Drop .rexsp snapshots into Metal360/Savepoints/ or import them from Files.",
                actionTitle: "Import .rexsp",
                actionIcon: "square.and.arrow.down",
                isFront: isFront,
                width: width,
                height: height,
                isCompact: isCompact
            ) {
                viewModel.triggerSaveImport(
                    context: .saveStates(gameID: viewModel.selectedGame?.gameID, titleKey: viewModel.selectedGame?.titleKey)
                )
            }
        } else {
            standardFeatureCard(
                accent: BladesTheme.accent(for: .saveStates),
                badge: "IMPORT",
                icon: "square.and.arrow.down.on.square.fill",
                title: "Import .rexsp / Profile",
                subtitle: "Import savepoint snapshots or profile save folders via the Files app.",
                actionTitle: viewModel.isImporting ? "Importing…" : "Import Save",
                actionIcon: "folder.badge.plus",
                isFront: isFront,
                width: width,
                height: height,
                isCompact: isCompact
            ) {
                viewModel.triggerSaveImport(
                    context: .saveStates(gameID: viewModel.selectedGame?.gameID, titleKey: viewModel.selectedGame?.titleKey)
                )
            }
        }
    }

    // MARK: - Channel 3: Split Screen

    @ViewBuilder
    private func splitScreenChannelCard(
        index: Int,
        isFront: Bool,
        width: CGFloat,
        height: CGFloat,
        isCompact: Bool
    ) -> some View {
        let accent = BladesTheme.accent(for: .splitScreen)
        #if os(macOS)
        switch index {
        case 0:
            standardFeatureCard(
                accent: BladesTheme.accent(for: .games),
                badge: "1 PLAYER",
                icon: "person.fill",
                title: "Solo (1 Copy)",
                subtitle: "Launch \(viewModel.selectedGame?.displayName ?? "selected title") as a single fullscreen or windowed instance.",
                actionTitle: "Launch Solo",
                actionIcon: "play.fill",
                isFront: isFront,
                width: width,
                height: height,
                isCompact: isCompact
            ) {
                viewModel.launchSelectedSolo(saveState: nil)
            }
        case 1, 2, 3:
            let copies = index + 1 // 2, 3, 4
            glossyCard(accent: accent, isFront: isFront, width: width, height: height) {
                VStack(alignment: .leading, spacing: isCompact ? 6 : 10) {
                    HStack {
                        cardBadge("\(copies)-PLAYER LOCAL", icon: "rectangle.split.2x2.fill", tint: accent)
                        Spacer()
                        miniSplitGrid(copies: copies, tint: accent)
                    }
                    Spacer(minLength: 0)
                    Text("\(copies) Copies Split Screen")
                        .font(.system(size: isCompact ? 16 : 20, weight: .heavy, design: .rounded))
                        .foregroundStyle(Color.white)
                    Text("Isolated controller claims & LAN port offsets • Audio: \(viewModel.settings.splitScreen.audioMode.displayName)")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.75))
                        .lineLimit(2)
                    if isFront {
                        compactCardButton("Launch \(copies)P", icon: "play.fill", tint: accent, isPrimary: true) {
                            viewModel.settings.splitScreen.copies = copies
                            viewModel.launchSelectedSplitScreen()
                        }
                    }
                }
            }
        default:
            glossyCard(accent: accent, isFront: isFront, width: width, height: height) {
                VStack(alignment: .leading, spacing: isCompact ? 6 : 10) {
                    cardBadge("AUDIO ROUTING", icon: "speaker.wave.2.fill", tint: accent)
                    Spacer(minLength: 0)
                    Text("Split Screen Audio")
                        .font(.system(size: isCompact ? 16 : 20, weight: .heavy, design: .rounded))
                        .foregroundStyle(Color.white)
                    Text(viewModel.settings.splitScreen.audioMode.detail)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.75))
                        .lineLimit(2)
                    if isFront {
                        HStack(spacing: 6) {
                            ForEach(SplitScreenAudioMode.allCases) { mode in
                                let active = viewModel.settings.splitScreen.audioMode == mode
                                compactCardButton(mode.displayName, icon: active ? "checkmark.circle.fill" : "circle", tint: accent, isPrimary: active) {
                                    viewModel.settings.splitScreen.audioMode = mode
                                }
                            }
                        }
                    }
                }
            }
        }
        #else
        if index == 0 {
            standardFeatureCard(
                accent: accent,
                badge: "SINGLE-COPY MODE",
                icon: "iphone.landscape",
                title: "iOS Console Mode",
                subtitle: "iOS runs one active Metal360 title per process for full GPU & memory headroom.",
                actionTitle: "Play Selected Title",
                actionIcon: "play.fill",
                isFront: isFront,
                width: width,
                height: height,
                isCompact: isCompact
            ) {
                viewModel.launchSelectedSolo(saveState: nil)
            }
        } else {
            standardFeatureCard(
                accent: BladesTheme.accent(for: .games),
                badge: "INPUT",
                icon: "gamecontroller.fill",
                title: "Controller & Touch Play",
                subtitle: "Pair any Bluetooth/MFi controller or customize the on-screen virtual gamepad.",
                actionTitle: "Touch Studio",
                actionIcon: "dpad.fill",
                isFront: isFront,
                width: width,
                height: height,
                isCompact: isCompact
            ) {
                viewModel.showTouchGamepadEditor = true
            }
        }
        #endif
    }

    // MARK: - Channel 4: Settings

    @ViewBuilder
    private func settingsChannelCard(
        index: Int,
        isFront: Bool,
        width: CGFloat,
        height: CGFloat,
        isCompact: Bool
    ) -> some View {
        let accent = BladesTheme.accent(for: .settings)
        switch index {
        case 0:
            // Performance & Thermal
            glossyCard(accent: accent, isFront: isFront, width: width, height: height) {
                VStack(alignment: .leading, spacing: isCompact ? 6 : 10) {
                    HStack {
                        cardBadge("THERMAL & CPU", icon: "cpu", tint: accent)
                        Spacer()
                        Text(viewModel.settings.performanceProfile.displayName)
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .foregroundStyle(accent)
                    }
                    Spacer(minLength: 0)
                    Text("Performance Mode")
                        .font(.system(size: isCompact ? 16 : 20, weight: .heavy, design: .rounded))
                        .foregroundStyle(Color.white)
                    Text(viewModel.settings.performanceProfile.detail)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.76))
                        .lineLimit(2)
                    if isFront {
                        HStack(spacing: 6) {
                            ForEach(PerformanceProfile.allCases) { profile in
                                let active = viewModel.settings.performanceProfile == profile
                                Button {
                                    viewModel.settings.performanceProfile = profile
                                } label: {
                                    Text(profile == .quiet ? "Quiet" : profile.displayName)
                                        .font(.system(size: 10, weight: .bold, design: .rounded))
                                        .foregroundStyle(active ? Color.black : Color.white)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 6)
                                        .background(Capsule().fill(active ? accent : Color.white.opacity(0.14)))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }

        case 1:
            // Display & Video
            glossyCard(accent: Color(red: 0.24, green: 0.72, blue: 0.96), isFront: isFront, width: width, height: height) {
                let tint = Color(red: 0.24, green: 0.72, blue: 0.96)
                VStack(alignment: .leading, spacing: isCompact ? 6 : 9) {
                    HStack {
                        cardBadge("DISPLAY & VIDEO", icon: "display", tint: tint)
                        Spacer()
                        Text(String(format: "%.2gx", viewModel.settings.video.renderScale))
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(tint)
                    }
                    Spacer(minLength: 0)
                    Text("Render & Sync")
                        .font(.system(size: isCompact ? 16 : 20, weight: .heavy, design: .rounded))
                        .foregroundStyle(Color.white)
                    if isFront {
                        HStack(spacing: 6) {
                            compactTogglePill("VSync", isOn: $viewModel.settings.video.vsync, tint: tint)
                            compactTogglePill("FPS", isOn: $viewModel.settings.video.showFPS, tint: tint)
                            compactTogglePill("Fullscreen", isOn: $viewModel.settings.video.fullscreen, tint: tint)
                        }
                        HStack(spacing: 5) {
                            ForEach([0.75, 1.0, 1.5, 2.0], id: \.self) { scale in
                                let active = abs(viewModel.settings.video.renderScale - scale) < 0.01
                                Button {
                                    viewModel.settings.video.renderScale = scale
                                } label: {
                                    Text(String(format: "%.2gx", scale))
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundStyle(active ? Color.black : Color.white)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .background(Capsule().fill(active ? tint : Color.white.opacity(0.14)))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    } else {
                        Text("Configure VSync, Show FPS Counter, fullscreen defaults, and Metal render scale.")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.white.opacity(0.74))
                            .lineLimit(2)
                    }
                }
            }

        case 2:
            // Touch Gamepad Layout
            let tint = Color(red: 0.20, green: 0.78, blue: 0.86)
            glossyCard(accent: tint, isFront: isFront, width: width, height: height) {
                VStack(alignment: .leading, spacing: isCompact ? 6 : 9) {
                    cardBadge("VIRTUAL GAMEPAD", icon: "hand.tap.fill", tint: tint)
                    Spacer(minLength: 0)
                    Text("Touch Gamepad Layout")
                        .font(.system(size: isCompact ? 15 : 19, weight: .heavy, design: .rounded))
                        .foregroundStyle(Color.white)
                    if isFront {
                        HStack(spacing: 6) {
                            compactTogglePill("Auto-Hide", isOn: $viewModel.settings.touchPad.autoHideWithHardwareController, tint: tint)
                            compactTogglePill("Haptics", isOn: $viewModel.settings.touchPad.hapticFeedbackEnabled, tint: tint)
                        }
                        HStack(spacing: 6) {
                            compactCardButton("Edit Layout", icon: "slider.horizontal.below.rectangle", tint: tint, isPrimary: true) {
                                viewModel.showTouchGamepadEditor = true
                            }
                            compactCardButton(
                                viewModel.settings.touchPad.thumbstickMode.displayName,
                                icon: "circle.circle",
                                tint: tint,
                                isPrimary: false
                            ) {
                                viewModel.settings.touchPad.thumbstickMode =
                                    viewModel.settings.touchPad.thumbstickMode == .floating ? .fixed : .floating
                            }
                        }
                    } else {
                        Text("Customize virtual sticks, face buttons, auto-hide, and haptics.")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.white.opacity(0.74))
                            .lineLimit(2)
                    }
                }
            }

        case 3:
            // Diagnostics & iCloud Log Export
            let hasFailure = viewModel.failureReport != nil
            let tint = hasFailure ? Color.orange : accent
            glossyCard(accent: tint, isFront: isFront, width: width, height: height) {
                VStack(alignment: .leading, spacing: isCompact ? 6 : 9) {
                    cardBadge(hasFailure ? "CRASH / ERROR LOG" : "ICLOUD LOGS", icon: "stethoscope", tint: tint)
                    Spacer(minLength: 0)
                    Text("Diagnostics & Export")
                        .font(.system(size: isCompact ? 16 : 19, weight: .heavy, design: .rounded))
                        .foregroundStyle(Color.white)
                    Text("Export Metal360/Logs/ straight to iCloud Drive or inspect live session output.")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.76))
                        .lineLimit(2)
                    if isFront {
                        HStack(spacing: 8) {
                            DiagnosticExportControls(viewModel: viewModel, title: "Save to iCloud")
                            compactCardButton("View", icon: "doc.text.magnifyingglass", tint: tint, isPrimary: false) {
                                viewModel.showDiagnosticsSheet = true
                            }
                        }
                    }
                }
            }

        default:
            // Library & Storage
            standardFeatureCard(
                accent: BladesTheme.accent(for: .games),
                badge: "STORAGE",
                icon: "opticaldisc.fill",
                title: "Library & .m360 Files",
                subtitle: "Rescan Metal360 folders or import .m360 archives from Files.",
                actionTitle: "Import .m360",
                actionIcon: "opticaldisc.fill",
                isFront: isFront,
                width: width,
                height: height,
                isCompact: isCompact
            ) {
                #if os(iOS)
                viewModel.triggerM360Import(context: .games(gameID: nil))
                #else
                viewModel.refreshLibrary()
                #endif
            }
        }
    }

    // MARK: - Reusable Card Subcomponents

    private func standardFeatureCard(
        accent: Color,
        badge: String,
        icon: String,
        title: String,
        subtitle: String,
        actionTitle: String,
        actionIcon: String,
        isFront: Bool,
        width: CGFloat,
        height: CGFloat,
        isCompact: Bool,
        action: @escaping () -> Void
    ) -> some View {
        glossyCard(accent: accent, isFront: isFront, width: width, height: height) {
            VStack(alignment: .leading, spacing: isCompact ? 6 : 10) {
                HStack {
                    cardBadge(badge, icon: icon, tint: accent)
                    Spacer()
                    Image(systemName: icon)
                        .font(.system(size: isCompact ? 20 : 26, weight: .bold))
                        .foregroundStyle(accent.opacity(0.92))
                }

                Spacer(minLength: 0)

                Text(title)
                    .font(.system(size: isCompact ? 16 : 20, weight: .heavy, design: .rounded))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)

                Text(subtitle)
                    .font(.system(size: isCompact ? 11 : 12))
                    .foregroundStyle(Color.white.opacity(0.76))
                    .lineLimit(2)

                if isFront {
                    compactCardButton(actionTitle, icon: actionIcon, tint: accent, isPrimary: true, action: action)
                }
            }
        }
    }

    private func cardBadge(_ text: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .bold))
            Text(text)
                .font(.system(size: 9, weight: .black, design: .monospaced))
                .tracking(0.6)
                .lineLimit(1)
        }
        .foregroundStyle(Color.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(Color.black.opacity(0.45)))
        .overlay(Capsule().strokeBorder(tint.opacity(0.6), lineWidth: 1))
    }

    private func readinessPill(for game: GameEntry) -> some View {
        let ready = game.source.isReadyToLaunch
        let color: Color = ready ? BladesTheme.accent(for: .home) : .orange
        let label: String
        switch game.source {
        case .macOSBundle: label = "Ready"
        case .iOSModule(_, _, _, let imported): label = imported ? "Ready" : "Import Assets"
        }
        return HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(Color.white)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.black.opacity(0.50)))
    }

    @ViewBuilder
    private func gameMiniEmblem(for game: GameEntry, size: CGFloat) -> some View {
        #if os(macOS)
        if case .macOSBundle(_, _, let iconURL) = game.source,
           let iconURL,
           let nsImage = NSImage(contentsOf: iconURL) {
            Image(nsImage: nsImage)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .shadow(color: .black.opacity(0.4), radius: 6, y: 3)
        } else {
            discEmblem(size: size)
        }
        #else
        discEmblem(size: size)
        #endif
    }

    private func discEmblem(size: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.black.opacity(0.38))
            Image(systemName: "opticaldisc.fill")
                .font(.system(size: size * 0.55, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.92))
        }
        .frame(width: size, height: size)
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
    }

    private func gameSettingsIconButton(for game: GameEntry) -> some View {
        Button {
            viewModel.openGameSettings(for: game)
        } label: {
            Image(systemName: "gearshape.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Color.white)
                .frame(width: 32, height: 32)
                .background(Circle().fill(Color.black.opacity(0.56)))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.28), lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(NXETouchButtonStyle())
        .help("Game Settings for \(game.displayName)")
        .accessibilityLabel("Game Settings for \(game.displayName)")
    }

    private func compactCardButton(
        _ title: String,
        icon: String,
        tint: Color,
        isPrimary: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .bold))
                Text(title)
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .lineLimit(1)
            }
            .foregroundStyle(isPrimary ? Color.black : Color.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minHeight: 34)
            .background(Capsule().fill(isPrimary ? tint : Color.white.opacity(0.18)))
            .overlay(Capsule().strokeBorder(isPrimary ? Color.white.opacity(0.35) : Color.white.opacity(0.24), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(NXETouchButtonStyle())
    }

    private func compactTogglePill(_ title: String, isOn: Binding<Bool>, tint: Color) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isOn.wrappedValue ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 10, weight: .bold))
                Text(title)
                    .font(.system(size: 10, weight: .bold, design: .rounded))
            }
            .foregroundStyle(isOn.wrappedValue ? Color.black : Color.white.opacity(0.9))
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(isOn.wrappedValue ? tint : Color.white.opacity(0.14)))
        }
        .buttonStyle(NXETouchButtonStyle())
    }

    private func miniSplitGrid(copies: Int, tint: Color) -> some View {
        VStack(spacing: 2) {
            HStack(spacing: 2) {
                RoundedRectangle(cornerRadius: 2).fill(tint).frame(width: 14, height: 9)
                RoundedRectangle(cornerRadius: 2).fill(tint).frame(width: 14, height: 9)
            }
            if copies > 2 {
                HStack(spacing: 2) {
                    RoundedRectangle(cornerRadius: 2).fill(tint).frame(width: 14, height: 9)
                    RoundedRectangle(cornerRadius: 2).fill(copies >= 4 ? tint : Color.white.opacity(0.14)).frame(width: 14, height: 9)
                }
            }
        }
        .padding(4)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.38)))
    }

    // MARK: - Bottom Console Prompts on the Silver Floor

    private func bottomFloorBar(isCompactHeight: Bool) -> some View {
        HStack(spacing: isCompactHeight ? 12 : 18) {
            consolePrompt("A", label: "Select", color: Color(red: 0.24, green: 0.74, blue: 0.22))
            consolePrompt("B", label: "Back", color: Color(red: 0.86, green: 0.26, blue: 0.24))
            consolePrompt("Y", label: "Logs", color: Color(red: 0.90, green: 0.64, blue: 0.12))

            if !isCompactHeight {
                Text("↕ Channels   ↔ Cards")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.black.opacity(0.55))
            }

            Spacer()

            if let error = viewModel.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.orange.opacity(0.92)))
                    .lineLimit(1)
            } else if let status = viewModel.statusMessage {
                Text(status)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.black.opacity(0.70))
                    .lineLimit(1)
            }
        }
    }

    private func consolePrompt(_ button: String, label: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Text(button)
                .font(.system(size: 10, weight: .black, design: .rounded))
                .foregroundStyle(Color.white)
                .frame(width: 19, height: 19)
                .background(
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [color.opacity(0.95), color.opacity(0.72)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                )
                .overlay(Circle().strokeBorder(Color.white.opacity(0.65), lineWidth: 1))
                .shadow(color: Color.black.opacity(0.28), radius: 2, y: 1)

            Text(label)
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(Color.black.opacity(0.78))
        }
    }
}
