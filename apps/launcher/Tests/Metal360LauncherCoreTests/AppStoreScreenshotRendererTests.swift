// SPDX-License-Identifier: 0BSD

import Foundation
import Metal360BladesUI
import Metal360LauncherCore
import SwiftUI
import XCTest

#if os(iOS)
import ImageIO
import UIKit
import UniformTypeIdentifiers
#endif

/// Target Apple App Store Connect screenshot format (portrait RGB PNG, no alpha channel).
enum AppStoreDeviceSpec: String, CaseIterable, Sendable {
    case iPhone69 = "iphone-6.9"
    case iPad13 = "ipad-13"

    var pixelWidth: Int {
        switch self {
        case .iPhone69: return 1320
        case .iPad13: return 2064
        }
    }

    var pixelHeight: Int {
        switch self {
        case .iPhone69: return 2868
        case .iPad13: return 2752
        }
    }

    var displayScale: CGFloat {
        switch self {
        case .iPhone69: return 3.0
        case .iPad13: return 2.0
        }
    }

    var displayTitle: String {
        switch self {
        case .iPhone69: return "iPhone 6.9\""
        case .iPad13: return "iPad 13\""
        }
    }
}

/// Clean-room App Store slide specification aligned with `docs/app-store/LISTING.md`.
struct AppStoreSlideSpec: Equatable, Sendable {
    let index: Int
    let slug: String
    let headline: String
    let subtitle: String
    let eyebrow: String
    let isLandscapeDevice: Bool

    var fileName: String {
        String(format: "%02d-%@.png", index, slug)
    }

    var wordCount: Int {
        headline.split(whereSeparator: \.isWhitespace).count
    }
}

/// Deterministic clean-room fixtures and slide lineup (zero commercial titles, logos, or real title IDs).
enum CleanRoomAppStoreCatalog {
    static let slides: [AppStoreSlideSpec] = [
        AppStoreSlideSpec(
            index: 1,
            slug: "library-import",
            headline: "Bring your own games",
            subtitle: "Zero-JIT Metal engine · Import your own .m360 archives",
            eyebrow: "METAL360 · CLEAN-ROOM ENGINE",
            isLandscapeDevice: false
        ),
        AppStoreSlideSpec(
            index: 2,
            slug: "game-settings",
            headline: "Sharper and smoother",
            subtitle: "MetalFX spatial upscaling · 2× Frame Generation · 120 Hz",
            eyebrow: "METAL360 · APPLE SILICON GPU",
            isLandscapeDevice: false
        ),
        AppStoreSlideSpec(
            index: 3,
            slug: "touch-controls",
            headline: "Controls you can move",
            subtitle: "Drag-to-place layouts · Per-game presets · Optional gyro aim",
            eyebrow: "METAL360 · TOUCH STUDIO",
            isLandscapeDevice: true
        ),
        AppStoreSlideSpec(
            index: 4,
            slug: "quick-resume-saves",
            headline: "Pick up where you left off",
            subtitle: "Instant Quick Resume · One-tap Save Backup (.zip)",
            eyebrow: "METAL360 · LIBRARY & SAVES",
            isLandscapeDevice: false
        ),
        AppStoreSlideSpec(
            index: 5,
            slug: "tv-controllers",
            headline: "Big screen, your controller",
            subtitle: "TV Mode over HDMI & AirPlay · Up to 4 wireless players",
            eyebrow: "METAL360 · TV MODE & CO-OP",
            isLandscapeDevice: false
        ),
    ]

    /// Synthetic clean-room homebrew titles (placeholder IDs `00000001`–`00000003`, zero retail metadata).
    static func makeHomebrewGames(in root: URL) -> [GameEntry] {
        let now = Date(timeIntervalSinceNow: -120)
        let cubeSaveURL = root.appendingPathComponent("Support/00000001/SaveStates/slot1.rexsp")
        let cubeSave2URL = root.appendingPathComponent("Support/00000001/SaveStates/shaders.rexsp")
        let synthSaveURL = root.appendingPathComponent("Support/00000002/SaveStates/audio.rexsp")

        let cubeArchiveURL = root.appendingPathComponent("Assets/cube_demo.m360")
        let synthArchiveURL = root.appendingPathComponent("Assets/synth_test.m360")
        let benchArchiveURL = root.appendingPathComponent("Assets/shader_bench.m360")

        return [
            GameEntry(
                gameID: "cube",
                titleId: "00000001",
                displayName: "Cube Demo",
                bundleIdentifier: "io.metal360.homebrew.cube-demo",
                version: "1.0",
                buildStamp: ["Engine": "Zero-JIT VM", "Renderer": "MetalFX"],
                source: .iOSModule(
                    manifestURL: root.appendingPathComponent("cube_demo.json"),
                    dylibURL: root.appendingPathComponent("cube_demo.dylib"),
                    assetsURL: cubeArchiveURL,
                    assetsImported: true
                ),
                saveStates: [
                    SaveStateEntry(
                        gameID: "cube",
                        titleKey: "00000001",
                        name: "S1",
                        fileURL: cubeSaveURL,
                        sizeBytes: 1_248_000,
                        modifiedAt: now,
                        sceneLabel: "Wireframe Room"
                    ),
                    SaveStateEntry(
                        gameID: "cube",
                        titleKey: "00000001",
                        name: "Bench",
                        fileURL: cubeSave2URL,
                        sizeBytes: 984_000,
                        modifiedAt: now.addingTimeInterval(-3600),
                        sceneLabel: "Shader Grid"
                    ),
                ],
                m360Metadata: M360ArchiveMetadata(
                    gameID: "cube",
                    titleID: "00000001",
                    displayName: "Cube Demo",
                    totalSize: 14_800_000,
                    entryCount: 24
                ),
                universalVMOnly: true
            ),
            GameEntry(
                gameID: "synth",
                titleId: "00000002",
                displayName: "Synth Test",
                bundleIdentifier: "io.metal360.homebrew.synth-test",
                version: "1.2",
                buildStamp: ["Engine": "Zero-JIT VM", "Audio": "48 kHz"],
                source: .iOSModule(
                    manifestURL: root.appendingPathComponent("synth_test.json"),
                    dylibURL: root.appendingPathComponent("synth_test.dylib"),
                    assetsURL: synthArchiveURL,
                    assetsImported: true
                ),
                saveStates: [
                    SaveStateEntry(
                        gameID: "synth",
                        titleKey: "00000002",
                        name: "Patch A",
                        fileURL: synthSaveURL,
                        sizeBytes: 512_000,
                        modifiedAt: now.addingTimeInterval(-7200),
                        sceneLabel: "Tone Sweep"
                    ),
                ],
                m360Metadata: M360ArchiveMetadata(
                    gameID: "synth",
                    titleID: "00000002",
                    displayName: "Synth Test",
                    totalSize: 6_400_000,
                    entryCount: 16
                ),
                universalVMOnly: true
            ),
            GameEntry(
                gameID: "bench",
                titleId: "00000003",
                displayName: "Shader Bench",
                bundleIdentifier: "io.metal360.homebrew.shader-bench",
                version: "0.9",
                buildStamp: ["Engine": "Zero-JIT VM", "Target": "120 Hz"],
                source: .iOSModule(
                    manifestURL: root.appendingPathComponent("shader_bench.json"),
                    dylibURL: root.appendingPathComponent("shader_bench.dylib"),
                    assetsURL: benchArchiveURL,
                    assetsImported: true
                ),
                saveStates: [],
                m360Metadata: M360ArchiveMetadata(
                    gameID: "bench",
                    titleID: "00000003",
                    displayName: "Shader Bench",
                    totalSize: 9_200_000,
                    entryCount: 18
                ),
                universalVMOnly: true
            ),
        ]
    }
}

final class AppStoreScreenshotRendererTests: XCTestCase {
    func testScreenshotPlanSpecsAndCleanRoomCopy() {
        XCTAssertEqual(AppStoreDeviceSpec.iPhone69.pixelWidth, 1320)
        XCTAssertEqual(AppStoreDeviceSpec.iPhone69.pixelHeight, 2868)
        XCTAssertEqual(AppStoreDeviceSpec.iPad13.pixelWidth, 2064)
        XCTAssertEqual(AppStoreDeviceSpec.iPad13.pixelHeight, 2752)

        let slides = CleanRoomAppStoreCatalog.slides
        XCTAssertEqual(slides.count, 5)
        for slide in slides {
            XCTAssertLessThanOrEqual(slide.wordCount, 6, "Caption too long: \(slide.headline)")
            XCTAssertTrue(AppStoreCompliance.trademarkHits(in: slide.headline).isEmpty, slide.headline)
            XCTAssertTrue(AppStoreCompliance.trademarkHits(in: slide.subtitle).isEmpty, slide.subtitle)
            XCTAssertTrue(AppStoreCompliance.trademarkHits(in: slide.eyebrow).isEmpty, slide.eyebrow)
        }

        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("metal360-spec-check", isDirectory: true)
        let games = CleanRoomAppStoreCatalog.makeHomebrewGames(in: tempRoot)
        XCTAssertEqual(games.map(\.displayName), ["Cube Demo", "Synth Test", "Shader Bench"])
        XCTAssertEqual(games.compactMap(\.titleId), ["00000001", "00000002", "00000003"])
        for game in games {
            XCTAssertTrue(AppStoreCompliance.trademarkHits(in: game.displayName).isEmpty, game.displayName)
            XCTAssertTrue(game.isUniversalVMOnly)
        }
    }

    @MainActor
    func testRenderAppStoreScreenshotsIfRequested() throws {
        let env = ProcessInfo.processInfo.environment
        guard let outputDirPath = env["METAL360_SCREENSHOT_OUT"] ?? env["TEST_RUNNER_METAL360_SCREENSHOT_OUT"],
              !outputDirPath.isEmpty
        else {
            return
        }

        #if os(iOS)
        let rawDevices = env["METAL360_SCREENSHOT_DEVICES"] ?? env["TEST_RUNNER_METAL360_SCREENSHOT_DEVICES"] ?? ""
        let requestedDevices: [AppStoreDeviceSpec]
        if rawDevices.isEmpty {
            requestedDevices = AppStoreDeviceSpec.allCases
        } else {
            requestedDevices = rawDevices
                .split(separator: ",")
                .compactMap { AppStoreDeviceSpec(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        XCTAssertFalse(requestedDevices.isEmpty, "No valid device specs in \(rawDevices)")

        let outputRoot = URL(fileURLWithPath: outputDirPath, isDirectory: true)
        try FileManager.default.createDirectory(at: outputRoot, withIntermediateDirectories: true)

        let fixtureRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("metal360-appstore-fixtures-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: fixtureRoot) }
        let fixture = try CleanRoomFixtureWorkspace.create(at: fixtureRoot)

        for device in requestedDevices {
            let deviceDir = outputRoot.appendingPathComponent(device.rawValue, isDirectory: true)
            try FileManager.default.createDirectory(at: deviceDir, withIntermediateDirectories: true)

            for slide in CleanRoomAppStoreCatalog.slides {
                let image = AppStoreSlideRenderer.renderSlide(
                    slide: slide,
                    device: device,
                    fixture: fixture
                )
                XCTAssertEqual(Int(image.size.width * image.scale), device.pixelWidth, "\(device.rawValue)/\(slide.fileName) width")
                XCTAssertEqual(Int(image.size.height * image.scale), device.pixelHeight, "\(device.rawValue)/\(slide.fileName) height")

                let outURL = deviceDir.appendingPathComponent(slide.fileName)
                try AppStoreSlideRenderer.writeOpaqueRGBPNG(image, to: outURL)
            }
        }
        #else
        XCTFail("App Store screenshot rendering requires an iOS Simulator destination.")
        #endif
    }
}

#if os(iOS)
// MARK: - Clean-Room Workspace & ViewModel Fixtures

@MainActor
private struct CleanRoomFixtureWorkspace {
    let rootURL: URL
    let layout: Metal360IOSLayout
    let games: [GameEntry]
    let touchStore: TouchLayoutStore

    static func create(at root: URL) throws -> CleanRoomFixtureWorkspace {
        let fm = FileManager.default
        let appBundle = root.appendingPathComponent("AppBundle", isDirectory: true)
        let docs = root.appendingPathComponent("Documents", isDirectory: true)
        try fm.createDirectory(at: appBundle, withIntermediateDirectories: true)
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)

        let layout = Metal360IOSLayout(appBundleURL: appBundle, documentsURL: docs)
        try layout.ensureDocumentDirectories(fileManager: fm)

        let games = CleanRoomAppStoreCatalog.makeHomebrewGames(in: layout.metal360RootURL)

        // Seed synthetic clean-room shader cache & save bytes for Cube Demo (00000001) so storage rows are realistic.
        let cubeSupport = layout.supportURL(for: "00000001")
        let cacheDir = cubeSupport.appendingPathComponent("cache", isDirectory: true)
        let contentDir = cubeSupport.appendingPathComponent("content", isDirectory: true)
        try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: contentDir, withIntermediateDirectories: true)
        try Data(repeating: 0x36, count: 184_320).write(to: cacheDir.appendingPathComponent("cube_demo.metallib"))
        try Data(repeating: 0x4D, count: 65_536).write(to: contentDir.appendingPathComponent("profile.sav"))

        // Seed a valid Quick Resume entry for Cube Demo so the real QuickResumeBannerView renders live.
        let quickResume = QuickResumeStore(supportRoot: layout.supportRootURL)
        _ = quickResume.capture(
            titleKey: "00000001",
            gameID: "cube",
            displayName: "Cube Demo",
            now: Date(timeIntervalSinceNow: -120)
        ) { pendingURL in
            do {
                try Data(repeating: 0x52, count: 4096).write(to: pendingURL)
                return .success(())
            } catch {
                return .failure(.io(error.localizedDescription))
            }
        }

        // Reset shared filter/sort state so library snapshots are deterministic.
        LibraryMetadataStore.shared.filter = .all
        LibraryMetadataStore.shared.sortOrder = .alphabetical

        let suiteName = "io.metal360.screenshot-fixtures.\(UUID().uuidString)"
        let isolatedDefaults = UserDefaults(suiteName: suiteName) ?? .standard
        let touchStore = TouchLayoutStore(defaults: isolatedDefaults)
        var customProfile = TouchLayoutProfile()
        customProfile.opacity = 0.80
        customProfile.scale = 1.0
        customProfile.autoHideWhenControllerConnected = true
        customProfile.gyroMode = GyroAimMode.off
        touchStore.save(customProfile, titleKey: "00000001")

        return CleanRoomFixtureWorkspace(rootURL: root, layout: layout, games: games, touchStore: touchStore)
    }

    func makeEmptyLibraryViewModel() -> BladesLauncherViewModel {
        var settings = LauncherSettings()
        settings.upscaleMode = .metalFX
        settings.frameGeneration = true
        settings.metalRenderScale = .s075
        settings.guestRefreshRate = .hz120
        settings.quickResumeEnabled = true

        let vm = BladesLauncherViewModel(
            initialSettings: settings,
            initialGames: [],
            iosLayout: layout,
            standaloneTitleID: nil,
            diagnostics: nil
        )
        vm.selectedBlade = .home
        vm.homeCardIndex = 0
        vm.isControllerConnected = false
        vm.failureReport = nil
        vm.statusMessage = nil
        vm.errorMessage = nil
        return vm
    }

    func makePopulatedLibraryViewModel() -> BladesLauncherViewModel {
        var settings = LauncherSettings()
        settings.upscaleMode = .metalFX
        settings.frameGeneration = true
        settings.metalRenderScale = .s075
        settings.guestRefreshRate = .hz120
        settings.video.showFPS = true
        settings.video.precompileShadersBeforePlay = true
        settings.quickResumeEnabled = true
        settings.gameOverrides["00000001"] = PerGameSettingsOverride(
            showFPS: true,
            precompileShadersBeforePlay: true,
            renderScale: 1.0,
            hapticsEnabled: true,
            frameGeneration: true,
            upscaleMode: .metalFX,
            metalRenderScale: .s075,
            executionMode: .universalVM,
            guestRefreshRate: .hz120
        )

        let vm = BladesLauncherViewModel(
            initialSettings: settings,
            initialGames: games,
            iosLayout: layout,
            standaloneTitleID: nil,
            diagnostics: nil
        )
        vm.selectedBlade = .games
        vm.selectedGameIndex = 0
        vm.gamesCardIndex = 0
        vm.failureReport = nil
        vm.statusMessage = nil
        vm.errorMessage = nil
        return vm
    }

    func makeTVAndControllersState() -> (ExternalDisplayManager, MultiControllerSlotManager) {
        let display = ExternalDisplayManager(tvModeEnabled: true, observe: false)
        var tvState = ExternalDisplayState(tvModeEnabled: true)
        tvState.connect(name: "Living Room TV", pixelSize: CGSize(width: 1920, height: 1080), scale: 1)
        display.setPreviewState(tvState)

        let pads = MultiControllerSlotManager(observe: false)
        var assigner = ControllerSlotAssigner()
        assigner.connect(id: "pad-1", name: "Wireless Controller", kind: .generic, batteryLevel: 0.85)
        assigner.connect(id: "pad-2", name: "Wireless Pad 2", kind: .generic, batteryLevel: 0.62)
        pads.setPreviewAssigner(assigner)

        return (display, pads)
    }
}

// MARK: - Clean-Room Procedural Homebrew Viewport (for Slide 3 Touch Controls Editor)

private struct CleanRoomCubeDemoViewport: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.04, green: 0.06, blue: 0.10),
                    Color(red: 0.06, green: 0.11, blue: 0.16),
                    Color(red: 0.03, green: 0.05, blue: 0.08),
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            // Procedural retro-vector horizon grid + isometric clean-room wireframe cube.
            Canvas { ctx, size in
                let horizonY = size.height * 0.56
                let cx = size.width * 0.5
                let gridColor = Color(red: 0.24, green: 0.86, blue: 0.44)

                // Subtle radial core glow behind wireframe cube
                let glowRect = CGRect(x: cx - size.height * 0.38, y: size.height * 0.08, width: size.height * 0.76, height: size.height * 0.76)
                ctx.fill(
                    Path(ellipseIn: glowRect),
                    with: .radialGradient(
                        Gradient(colors: [gridColor.opacity(0.24), gridColor.opacity(0.04), .clear]),
                        center: CGPoint(x: cx, y: size.height * 0.44),
                        startRadius: 8,
                        endRadius: size.height * 0.38
                    )
                )

                // Perspective floor grid lines
                var floorPath = Path()
                for i in 0...7 {
                    let t = CGFloat(i) / 7.0
                    let y = horizonY + pow(t, 1.55) * (size.height - horizonY)
                    floorPath.move(to: CGPoint(x: 0, y: y))
                    floorPath.addLine(to: CGPoint(x: size.width, y: y))
                }
                for i in -8...8 {
                    let topX = cx + CGFloat(i) * (size.width * 0.045)
                    let botX = cx + CGFloat(i) * (size.width * 0.16)
                    floorPath.move(to: CGPoint(x: topX, y: horizonY))
                    floorPath.addLine(to: CGPoint(x: botX, y: size.height))
                }
                ctx.stroke(floorPath, with: .color(gridColor.opacity(0.22)), lineWidth: 1.0)

                // Horizon accent line
                var hLine = Path()
                hLine.move(to: CGPoint(x: 0, y: horizonY))
                hLine.addLine(to: CGPoint(x: size.width, y: horizonY))
                ctx.stroke(hLine, with: .color(gridColor.opacity(0.50)), lineWidth: 1.5)

                // Procedural 3D rotated wireframe cube (8 vertices, 12 edges)
                let cubeRadius = min(size.width, size.height) * 0.22
                let cubeCenter = CGPoint(x: cx, y: size.height * 0.43)
                let rawVerts: [(Double, Double, Double)] = [
                    (-1, -1, -1), (1, -1, -1), (1, 1, -1), (-1, 1, -1),
                    (-1, -1, 1), (1, -1, 1), (1, 1, 1), (-1, 1, 1),
                ]
                let yaw = 0.62
                let pitch = 0.42
                let cy = cos(yaw), sy = sin(yaw)
                let cp = cos(pitch), sp = sin(pitch)

                let projected: [CGPoint] = rawVerts.map { (x, y, z) in
                    let rx = x * cy - z * sy
                    let rz = x * sy + z * cy
                    let ry = y * cp - rz * sp
                    let pz = y * sp + rz * cp + 4.2
                    let scale = (3.4 / pz) * Double(cubeRadius)
                    return CGPoint(x: cubeCenter.x + CGFloat(rx * scale), y: cubeCenter.y - CGFloat(ry * scale))
                }

                let edges: [(Int, Int)] = [
                    (0, 1), (1, 2), (2, 3), (3, 0),
                    (4, 5), (5, 6), (6, 7), (7, 4),
                    (0, 4), (1, 5), (2, 6), (3, 7),
                ]

                var wire = Path()
                for (a, b) in edges {
                    wire.move(to: projected[a])
                    wire.addLine(to: projected[b])
                }
                ctx.stroke(wire, with: .color(gridColor.opacity(0.35)), style: StrokeStyle(lineWidth: 6.0, lineCap: .round, lineJoin: .round))
                ctx.stroke(wire, with: .color(Color(red: 0.62, green: 0.98, blue: 0.74)), style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
            }

            // Minimal clean-room telemetry pill at top-left of viewport
            VStack {
                HStack {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(BladesTheme.accent(for: .home))
                            .frame(width: 7, height: 7)
                        Text("CUBE DEMO · 60 FPS · METALFX")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(0.88))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.black.opacity(0.55)))
                    .overlay(Capsule().strokeBorder(BladesTheme.accent(for: .home).opacity(0.45), lineWidth: 1))
                    Spacer()
                }
                .padding(.top, 14)
                .padding(.leading, 18)
                Spacer()
            }
        }
    }
}

/// Slide 3 screen: real `IOSMultiTouchGamepadView` + real `TouchLayoutEditorView` over the clean-room Cube Demo viewport.
private struct TouchControlsScreenshotScreen: View {
    let fixture: CleanRoomFixtureWorkspace
    @State private var profile: TouchLayoutProfile

    init(fixture: CleanRoomFixtureWorkspace) {
        self.fixture = fixture
        let loaded = fixture.touchStore.load(titleKey: "00000001", fallback: TouchLayoutProfile())
        self._profile = State(initialValue: loaded)
    }

    var body: some View {
        ZStack {
            CleanRoomCubeDemoViewport()
                .ignoresSafeArea()

            IOSMultiTouchGamepadView(
                layout: profile.applied(to: TouchPadLayout(opacity: profile.opacity, controlScale: profile.scale)),
                hiddenControls: profile.hiddenControls,
                placements: profile.placements,
                gyro: GyroAimProcessor(),
                onSnapshotChange: { _ in }
            )

            TouchLayoutEditorView(
                profile: $profile,
                titleKey: "00000001",
                gameDisplayName: "Cube Demo",
                fallback: TouchLayoutProfile(),
                store: fixture.touchStore,
                onDone: {}
            )
        }
        .preferredColorScheme(.dark)
    }
}

/// Slide 4 screen: real `GamesBladeView` (which includes `QuickResumeBannerView`) + Save Backup section.
private struct QuickResumeAndSavesScreenshotScreen: View {
    @ObservedObject var viewModel: BladesLauncherViewModel
    let isCompact: Bool
    private let accent = BladesTheme.accent(for: .settings)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: isCompact ? 10 : 16) {
                    GamesBladeView(viewModel: viewModel)

                    BladeCard(accent: accent, isHighlighted: true) {
                        VStack(alignment: .leading, spacing: isCompact ? 7 : 10) {
                            Label("Save Backup", systemImage: "externaldrive.badge.timemachine")
                                .font(.system(size: 15, weight: .bold, design: .rounded))
                                .foregroundStyle(BladesTheme.textPrimary)
                            Text("Pack saves, profiles, and savepoints into one compact .zip (shader caches skipped) to restore on any device.")
                                .font(.system(size: 12))
                                .foregroundStyle(BladesTheme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 10) {
                                    BladeActionButton("Export Saves (.zip)", systemImage: "square.and.arrow.up", accent: accent) {}
                                        .fixedSize(horizontal: true, vertical: false)
                                    BladeActionButton("Restore Backup", systemImage: "square.and.arrow.down", accent: accent, isPrimary: false) {}
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                                VStack(alignment: .leading, spacing: 8) {
                                    BladeActionButton("Export Saves (.zip)", systemImage: "square.and.arrow.up", accent: accent) {}
                                    BladeActionButton("Restore Backup", systemImage: "square.and.arrow.down", accent: accent, isPrimary: false) {}
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, isCompact ? 4 : 12)
            }
            .background(BladesTheme.canvasBackground.ignoresSafeArea())
            .navigationTitle("Library & Saves")
            .navigationBarTitleDisplayMode(.inline)
        }
        .preferredColorScheme(.dark)
    }
}

/// Slide 5 screen: real `TVModeAndControllersView` + System Link & Local Transfer cards.
private struct TVAndControllersScreenshotScreen: View {
    let display: ExternalDisplayManager
    let pads: MultiControllerSlotManager
    private let accent = BladesTheme.accent(for: .splitScreen)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    TVModeAndControllersView(display: display, pads: pads)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(BladesTheme.cardBorder, lineWidth: 1)
                        )

                    BladeCard(accent: BladesTheme.accent(for: .games)) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Label("Play With Friends (System Link)", systemImage: "person.2.wave.2.fill")
                                    .font(.system(size: 15, weight: .bold, design: .rounded))
                                    .foregroundStyle(BladesTheme.textPrimary)
                                Spacer()
                                BladeActionButton("Set Up", systemImage: "person.2.fill", accent: BladesTheme.accent(for: .games)) {}
                            }
                            Text("Connect nearby Metal360 devices over local Wi-Fi for multiplayer sessions, or point to a relay server you run yourself.")
                                .font(.system(size: 12))
                                .foregroundStyle(BladesTheme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    BladeCard(accent: BladesTheme.accent(for: .saveStates)) {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Wi-Fi Archive Transfer", systemImage: "wifi")
                                .font(.system(size: 15, weight: .bold, design: .rounded))
                                .foregroundStyle(BladesTheme.textPrimary)
                            Text("Send .m360 archives straight from your Mac over your local network with PIN protection — everything stays on your device.")
                                .font(.system(size: 12))
                                .foregroundStyle(BladesTheme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 10) {
                                Label("No accounts", systemImage: "checkmark.shield.fill")
                                Label("No tracking", systemImage: "lock.fill")
                                Label("Data Not Collected", systemImage: "hand.raised.fill")
                            }
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .foregroundStyle(BladesTheme.accent(for: .home))
                            .padding(.top, 2)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(BladesTheme.canvasBackground.ignoresSafeArea())
            .navigationTitle("TV Mode & Controllers")
            .navigationBarTitleDisplayMode(.inline)
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Live UIKit/SwiftUI Screen Snapshotter & App Store Marketing Slide Compositor

@MainActor
private enum AppStoreSlideRenderer {
    /// Captures a real SwiftUI view via an offscreen `UIWindow` + `UIHostingController`, preserving
    /// genuine iOS `NavigationStack`, `ScrollView`, segmented controls, toggles, materials, and `UIViewRepresentable`.
    static func snapshotSwiftUIView<V: View>(
        _ rootView: V,
        pointSize: CGSize,
        scale: CGFloat,
        horizontalSizeClass: UIUserInterfaceSizeClass,
        safeAreaInsets: UIEdgeInsets
    ) -> UIImage {
        let host = UIHostingController(rootView: rootView.preferredColorScheme(.dark))
        host.overrideUserInterfaceStyle = .dark
        host.traitOverrides.horizontalSizeClass = horizontalSizeClass
        host.traitOverrides.displayScale = scale
        host.additionalSafeAreaInsets = safeAreaInsets
        host.view.backgroundColor = UIColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 1.0)

        let window = UIWindow(frame: CGRect(origin: .zero, size: pointSize))
        window.overrideUserInterfaceStyle = .dark
        window.backgroundColor = host.view.backgroundColor
        window.rootViewController = host
        window.makeKeyAndVisible()

        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        // Run brief main-loop ticks so `.onAppear`, `@State` updates, and UIViewRepresentable draw passes settle.
        RunLoop.main.run(until: Date().addingTimeInterval(0.18))
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: pointSize, format: format)
        let layerImage = renderer.image { ctx in
            host.view.layer.render(in: ctx.cgContext)
        }

        window.isHidden = true
        window.rootViewController = nil

        // If the headless XCTest host produced a flat image from CALayer rendering, fall back to SwiftUI ImageRenderer.
        if !isImageVisuallyEmpty(layerImage) {
            return layerImage
        }
        let swiftUIRenderer = ImageRenderer(
            content: rootView
                .preferredColorScheme(.dark)
                .frame(width: pointSize.width, height: pointSize.height)
                .background(BladesTheme.canvasBackground)
        )
        swiftUIRenderer.scale = scale
        if let rendered = swiftUIRenderer.uiImage {
            return rendered
        }
        return layerImage
    }

    private static func isImageVisuallyEmpty(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage,
              let data = cg.dataProvider?.data,
              let ptr = CFDataGetBytePtr(data)
        else { return true }
        let width = cg.width
        let height = cg.height
        let bpr = cg.bytesPerRow
        let bpp = max(1, cg.bitsPerPixel / 8)
        var colors = Set<UInt32>()
        let stepY = max(1, height / 24)
        let stepX = max(1, width / 24)
        var y = stepY
        while y < height - stepY {
            var x = stepX
            while x < width - stepX {
                let off = y * bpr + x * bpp
                let r = UInt32(ptr[off])
                let g = UInt32(ptr[off + min(1, bpp - 1)])
                let b = UInt32(ptr[off + min(2, bpp - 1)])
                colors.insert((r << 16) | (g << 8) | b)
                if colors.count >= 8 { return false }
                x += stepX
            }
            y += stepY
        }
        return true
    }

    static func renderAppScreen(
        slide: AppStoreSlideSpec,
        device: AppStoreDeviceSpec,
        fixture: CleanRoomFixtureWorkspace
    ) -> UIImage {
        let isIPad = (device == .iPad13)
        let sizeClass: UIUserInterfaceSizeClass = (isIPad || slide.isLandscapeDevice) ? .regular : .compact

        let pointSize: CGSize
        let safeInsets: UIEdgeInsets
        if slide.isLandscapeDevice {
            if isIPad {
                pointSize = CGSize(width: 900, height: 675)
                safeInsets = UIEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
            } else {
                pointSize = CGSize(width: 852, height: 393)
                safeInsets = UIEdgeInsets(top: 10, left: 48, bottom: 16, right: 24)
            }
        } else {
            if isIPad {
                pointSize = CGSize(width: 806, height: 1034)
                safeInsets = UIEdgeInsets(top: 28, left: 0, bottom: 18, right: 0)
            } else {
                pointSize = CGSize(width: 440, height: 952)
                safeInsets = UIEdgeInsets(top: 54, left: 0, bottom: 26, right: 0)
            }
        }

        switch slide.index {
        case 1:
            let vm = fixture.makeEmptyLibraryViewModel()
            vm.isControllerConnected = false
            vm.connectedControllerName = nil
            // NXEConsoleHomeView is pure SwiftUI with 3D perspective carousel cards; ImageRenderer preserves
            // exact .rotation3DEffect projections cleanly in headless test execution.
            let padded = NXEConsoleHomeView(viewModel: vm)
                .padding(.top, isIPad ? 26 : 52)
                .padding(.bottom, isIPad ? 18 : 26)
                .frame(width: pointSize.width, height: pointSize.height)
                .background(BladesTheme.canvasBackground)
                .preferredColorScheme(.dark)
            let renderer = ImageRenderer(content: padded)
            renderer.scale = device.displayScale
            if let rendered = renderer.uiImage {
                return rendered
            }
            return snapshotSwiftUIView(
                NXEConsoleHomeView(viewModel: vm),
                pointSize: pointSize,
                scale: device.displayScale,
                horizontalSizeClass: sizeClass,
                safeAreaInsets: safeInsets
            )

        case 2:
            let vm = fixture.makePopulatedLibraryViewModel()
            let cubeDemo = fixture.games[0]
            let navSafeInsets = UIEdgeInsets(top: isIPad ? 18 : 34, left: 0, bottom: isIPad ? 18 : 24, right: 0)
            return snapshotSwiftUIView(
                GameSettingsView(viewModel: vm, game: cubeDemo)
                    .tint(BladesTheme.accent(for: .games)),
                pointSize: pointSize,
                scale: device.displayScale,
                horizontalSizeClass: sizeClass,
                safeAreaInsets: navSafeInsets
            )

        case 3:
            return snapshotSwiftUIView(
                TouchControlsScreenshotScreen(fixture: fixture),
                pointSize: pointSize,
                scale: device.displayScale,
                horizontalSizeClass: sizeClass,
                safeAreaInsets: safeInsets
            )

        case 4:
            let vm = fixture.makePopulatedLibraryViewModel()
            let navSafeInsets = UIEdgeInsets(top: isIPad ? 18 : 26, left: 0, bottom: isIPad ? 18 : 26, right: 0)
            let targetSize = isIPad ? pointSize : CGSize(width: 440, height: 992)
            return snapshotSwiftUIView(
                QuickResumeAndSavesScreenshotScreen(viewModel: vm, isCompact: !isIPad),
                pointSize: targetSize,
                scale: device.displayScale,
                horizontalSizeClass: sizeClass,
                safeAreaInsets: navSafeInsets
            )

        default:
            let (display, pads) = fixture.makeTVAndControllersState()
            let navSafeInsets = UIEdgeInsets(top: isIPad ? 18 : 34, left: 0, bottom: isIPad ? 18 : 24, right: 0)
            return snapshotSwiftUIView(
                TVAndControllersScreenshotScreen(display: display, pads: pads),
                pointSize: pointSize,
                scale: device.displayScale,
                horizontalSizeClass: sizeClass,
                safeAreaInsets: navSafeInsets
            )
        }
    }

    /// Renders a supplementary touch-studio card deck for the lower half of iPhone's landscape Slide 3.
    static func renderTouchStudioFeatureDeck(scale: CGFloat) -> UIImage {
        let deck = VStack(spacing: 14) {
            BladeCard(accent: BladesTheme.accent(for: .games), isHighlighted: true) {
                HStack(spacing: 14) {
                    Image(systemName: "hand.draw.fill")
                        .font(.system(size: 26, weight: .bold))
                        .foregroundStyle(BladesTheme.accent(for: .games))
                        .frame(width: 46, height: 46)
                        .background(RoundedRectangle(cornerRadius: 12).fill(BladesTheme.accent(for: .games).opacity(0.16)))
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Drag-to-Place Control Clusters")
                            .font(.system(size: 16, weight: .bold, design: .rounded))
                            .foregroundStyle(BladesTheme.textPrimary)
                        Text("Reposition sticks, triggers, D-pad, and ABXY with live opacity & scale sliders. Save a custom layout per game.")
                            .font(.system(size: 12.5))
                            .foregroundStyle(BladesTheme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
            }

            HStack(spacing: 12) {
                touchFeatureTile(
                    icon: "steeringwheel",
                    title: "Built-In Presets",
                    detail: "Switch between Standard and Racing layouts in one tap.",
                    accent: BladesTheme.accent(for: .splitScreen)
                )
                touchFeatureTile(
                    icon: "gyroscope",
                    title: "Gyro Aiming",
                    detail: "Optional motion aiming with adjustable sensitivity & invert-Y.",
                    accent: BladesTheme.accent(for: .saveStates)
                )
            }

            HStack(spacing: 12) {
                touchFeatureTile(
                    icon: "gamecontroller.fill",
                    title: "Auto-Hide Controls",
                    detail: "Touch overlay hides automatically when a controller connects.",
                    accent: BladesTheme.accent(for: .home)
                )
                touchFeatureTile(
                    icon: "waveform.path",
                    title: "Taptic Feedback",
                    detail: "Crisp button haptics and optional game rumble haptics.",
                    accent: BladesTheme.accent(for: .settings)
                )
            }
        }
        .padding(14)
        .background(Color(red: 0.047, green: 0.062, blue: 0.088))

        return snapshotSwiftUIView(
            deck,
            pointSize: CGSize(width: 408, height: 496),
            scale: scale,
            horizontalSizeClass: .compact,
            safeAreaInsets: .zero
        )
    }

    private static func touchFeatureTile(icon: String, title: String, detail: String, accent: Color) -> some View {
        BladeCard(accent: accent) {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(accent)
                    .frame(width: 36, height: 36)
                    .background(RoundedRectangle(cornerRadius: 10).fill(accent.opacity(0.16)))
                Text(title)
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(BladesTheme.textPrimary)
                    .lineLimit(1)
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(BladesTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }

    static func renderSlide(
        slide: AppStoreSlideSpec,
        device: AppStoreDeviceSpec,
        fixture: CleanRoomFixtureWorkspace
    ) -> UIImage {
        let appScreen = renderAppScreen(slide: slide, device: device, fixture: fixture)
        let width = CGFloat(device.pixelWidth)
        let height = CGFloat(device.pixelHeight)
        let canvasSize = CGSize(width: width, height: height)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: canvasSize, format: format)

        return renderer.image { ctx in
            let cg = ctx.cgContext
            cg.interpolationQuality = .high

            drawStudioBackdrop(in: cg, size: canvasSize, slideIndex: slide.index)
            let headerBottomY = drawMarketingHeader(in: cg, size: canvasSize, slide: slide, device: device)

            if slide.isLandscapeDevice {
                if device == .iPad13 {
                    let bezelW = width * 0.905
                    let bezelH = bezelW * (675.0 / 900.0) + 64
                    let bezelRect = CGRect(
                        x: (width - bezelW) * 0.5,
                        y: headerBottomY + 64,
                        width: bezelW,
                        height: bezelH
                    )
                    drawIPadBezel(in: cg, frame: bezelRect, screenImage: appScreen, isLandscape: true)
                    drawLandscapeFooterPills(
                        in: cg,
                        canvasWidth: width,
                        topY: bezelRect.maxY + 72,
                        items: [
                            ("Drag-to-Place Clusters", "Save custom layouts per game"),
                            ("Standard & Racing Presets", "One-tap layout switching"),
                            ("Auto-Hide & Gyro Aim", "Seamless controller handoff"),
                        ]
                    )
                } else {
                    // iPhone 6.9" landscape touch-editor hero + crisp real BladeCard feature deck beneath.
                    let bezelW = width * 0.935
                    let bezelH = bezelW * (393.0 / 852.0) + 46
                    let bezelRect = CGRect(
                        x: (width - bezelW) * 0.5,
                        y: headerBottomY + 56,
                        width: bezelW,
                        height: bezelH
                    )
                    drawIPhoneBezel(in: cg, frame: bezelRect, screenImage: appScreen, isLandscape: true)

                    let deckImage = renderTouchStudioFeatureDeck(scale: 3.0)
                    let deckW = width * 0.93
                    let deckH = min(deckW * (deckImage.size.height / deckImage.size.width), height - bezelRect.maxY - 116)
                    let deckRect = CGRect(
                        x: (width - deckW) * 0.5,
                        y: bezelRect.maxY + 52,
                        width: deckW,
                        height: deckH
                    )
                    let deckPath = UIBezierPath(roundedRect: deckRect, cornerRadius: 42)
                    cg.saveGState()
                    deckPath.addClip()
                    deckImage.draw(in: deckRect)
                    cg.restoreGState()
                    cg.setStrokeColor(UIColor.white.withAlphaComponent(0.10).cgColor)
                    cg.setLineWidth(2)
                    cg.addPath(deckPath.cgPath)
                    cg.strokePath()
                }
            } else {
                if device == .iPhone69 {
                    let bezelW: CGFloat = 1042
                    let bezelH: CGFloat = 2196
                    let bezelRect = CGRect(
                        x: (width - bezelW) * 0.5,
                        y: max(headerBottomY + 48, height - bezelH - 86),
                        width: bezelW,
                        height: bezelH
                    )
                    drawIPhoneBezel(in: cg, frame: bezelRect, screenImage: appScreen, isLandscape: false)
                } else {
                    let bezelW: CGFloat = 1680
                    let bezelH: CGFloat = 2136
                    let bezelRect = CGRect(
                        x: (width - bezelW) * 0.5,
                        y: max(headerBottomY + 46, height - bezelH - 76),
                        width: bezelW,
                        height: bezelH
                    )
                    drawIPadBezel(in: cg, frame: bezelRect, screenImage: appScreen, isLandscape: false)
                }
            }
        }
    }

    // MARK: - Studio Backdrop & Header

    private static func drawStudioBackdrop(in cg: CGContext, size: CGSize, slideIndex: Int) {
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        // Dark anodized metal vertical gradient
        let bgColors = [
            UIColor(red: 0.035, green: 0.047, blue: 0.068, alpha: 1).cgColor,
            UIColor(red: 0.058, green: 0.075, blue: 0.106, alpha: 1).cgColor,
            UIColor(red: 0.032, green: 0.042, blue: 0.062, alpha: 1).cgColor,
        ] as CFArray
        if let gradient = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 0.48, 1.0]) {
            cg.drawLinearGradient(
                gradient,
                start: CGPoint(x: size.width * 0.5, y: 0),
                end: CGPoint(x: size.width * 0.5, y: size.height),
                options: []
            )
        }

        // Signature Metal360 emerald top studio glow
        let emeraldColors = [
            UIColor(red: 0.22, green: 0.86, blue: 0.36, alpha: 0.25).cgColor,
            UIColor(red: 0.12, green: 0.62, blue: 0.36, alpha: 0.08).cgColor,
            UIColor.clear.cgColor,
        ] as CFArray
        if let glow = CGGradient(colorsSpace: colorSpace, colors: emeraldColors, locations: [0.0, 0.45, 1.0]) {
            let center = CGPoint(x: size.width * 0.5, y: size.height * 0.14)
            cg.drawRadialGradient(
                glow,
                startCenter: center,
                startRadius: 0,
                endCenter: center,
                endRadius: size.width * 0.85,
                options: []
            )
        }

        // Subtle secondary studio accent glow near bottom
        let secondaryAccent: UIColor = switch slideIndex {
        case 2: UIColor(red: 0.18, green: 0.64, blue: 0.96, alpha: 0.16)
        case 3: UIColor(red: 0.54, green: 0.42, blue: 0.96, alpha: 0.16)
        case 5: UIColor(red: 0.94, green: 0.58, blue: 0.20, alpha: 0.15)
        default: UIColor(red: 0.18, green: 0.78, blue: 0.48, alpha: 0.14)
        }
        let lowColors = [secondaryAccent.cgColor, UIColor.clear.cgColor] as CFArray
        if let lowGlow = CGGradient(colorsSpace: colorSpace, colors: lowColors, locations: [0.0, 1.0]) {
            let center = CGPoint(x: size.width * 0.5, y: size.height * 0.88)
            cg.drawRadialGradient(
                lowGlow,
                startCenter: center,
                startRadius: 0,
                endCenter: center,
                endRadius: size.width * 0.75,
                options: []
            )
        }

        // Precision subtle anodized horizontal hairline rules
        cg.saveGState()
        cg.setStrokeColor(UIColor.white.withAlphaComponent(0.028).cgColor)
        cg.setLineWidth(1.0)
        let step: CGFloat = 96
        var y: CGFloat = step
        while y < size.height {
            cg.move(to: CGPoint(x: 0, y: y))
            cg.addLine(to: CGPoint(x: size.width, y: y))
            y += step
        }
        cg.strokePath()
        cg.restoreGState()
    }

    private static func drawMarketingHeader(
        in cg: CGContext,
        size: CGSize,
        slide: AppStoreSlideSpec,
        device: AppStoreDeviceSpec
    ) -> CGFloat {
        let isIPad = (device == .iPad13)
        let topPad: CGFloat = isIPad ? 104 : 118

        // Eyebrow pill with emerald dot
        let eyebrowFont = roundedFont(size: isIPad ? 26 : 24, weight: .black)
        let eyebrowAttrs: [NSAttributedString.Key: Any] = [
            .font: eyebrowFont,
            .foregroundColor: UIColor(red: 0.46, green: 0.94, blue: 0.54, alpha: 0.96),
            .kern: 2.2,
        ]
        let eyebrowSize = (slide.eyebrow as NSString).size(withAttributes: eyebrowAttrs)
        let dotSize: CGFloat = isIPad ? 14 : 13
        let pillPadX: CGFloat = isIPad ? 32 : 28
        let pillPadY: CGFloat = isIPad ? 14 : 13
        let pillW = eyebrowSize.width + dotSize + 16 + pillPadX * 2
        let pillH = eyebrowSize.height + pillPadY * 2
        let pillRect = CGRect(x: (size.width - pillW) * 0.5, y: topPad, width: pillW, height: pillH)

        let pillPath = UIBezierPath(roundedRect: pillRect, cornerRadius: pillH * 0.5)
        cg.saveGState()
        cg.setFillColor(UIColor(red: 0.08, green: 0.14, blue: 0.12, alpha: 0.85).cgColor)
        cg.addPath(pillPath.cgPath)
        cg.fillPath()
        cg.setStrokeColor(UIColor(red: 0.34, green: 0.88, blue: 0.44, alpha: 0.52).cgColor)
        cg.setLineWidth(2.0)
        cg.addPath(pillPath.cgPath)
        cg.strokePath()

        let dotRect = CGRect(
            x: pillRect.minX + pillPadX,
            y: pillRect.midY - dotSize * 0.5,
            width: dotSize,
            height: dotSize
        )
        cg.setFillColor(UIColor(red: 0.36, green: 0.92, blue: 0.44, alpha: 1.0).cgColor)
        cg.fillEllipse(in: dotRect)

        (slide.eyebrow as NSString).draw(
            at: CGPoint(x: dotRect.maxX + 16, y: pillRect.midY - eyebrowSize.height * 0.5),
            withAttributes: eyebrowAttrs
        )
        cg.restoreGState()

        // Bold headline
        let headlineFont = roundedFont(size: isIPad ? 102 : 84, weight: .heavy)
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineHeightMultiple = 1.04
        let headlineAttrs: [NSAttributedString.Key: Any] = [
            .font: headlineFont,
            .foregroundColor: UIColor.white,
            .paragraphStyle: para,
        ]
        let maxTextW = size.width - (isIPad ? 180 : 120)
        let headlineBounds = (slide.headline as NSString).boundingRect(
            with: CGSize(width: maxTextW, height: 320),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: headlineAttrs,
            context: nil
        )
        let headlineRect = CGRect(
            x: (size.width - maxTextW) * 0.5,
            y: pillRect.maxY + (isIPad ? 32 : 34),
            width: maxTextW,
            height: ceil(headlineBounds.height)
        )
        (slide.headline as NSString).draw(in: headlineRect, withAttributes: headlineAttrs)

        // Subtitle
        let subFont = UIFont.systemFont(ofSize: isIPad ? 40 : 34, weight: .medium)
        let subPara = NSMutableParagraphStyle()
        subPara.alignment = .center
        subPara.lineHeightMultiple = 1.15
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: subFont,
            .foregroundColor: UIColor.white.withAlphaComponent(0.74),
            .paragraphStyle: subPara,
        ]
        let subBounds = (slide.subtitle as NSString).boundingRect(
            with: CGSize(width: maxTextW, height: 180),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: subAttrs,
            context: nil
        )
        let subRect = CGRect(
            x: (size.width - maxTextW) * 0.5,
            y: headlineRect.maxY + (isIPad ? 18 : 20),
            width: maxTextW,
            height: ceil(subBounds.height)
        )
        (slide.subtitle as NSString).draw(in: subRect, withAttributes: subAttrs)

        return subRect.maxY
    }

    // MARK: - Precision Hardware Bezel Frames

    private static func drawIPhoneBezel(
        in cg: CGContext,
        frame: CGRect,
        screenImage: UIImage,
        isLandscape: Bool
    ) {
        let outerRadius: CGFloat = isLandscape ? 92 : 144
        let bezelThickness: CGFloat = isLandscape ? 20 : 28
        let screenRect = frame.insetBy(dx: bezelThickness, dy: bezelThickness)
        let screenRadius = max(24, outerRadius - bezelThickness)

        // Studio drop shadow behind titanium chassis
        cg.saveGState()
        cg.setShadow(
            offset: CGSize(width: 0, height: 34),
            blur: 76,
            color: UIColor.black.withAlphaComponent(0.72).cgColor
        )
        let outerPath = UIBezierPath(roundedRect: frame, cornerRadius: outerRadius)
        cg.setFillColor(UIColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1).cgColor)
        cg.addPath(outerPath.cgPath)
        cg.fillPath()
        cg.restoreGState()

        // Brushed dark titanium outer metallic rim
        cg.saveGState()
        cg.setStrokeColor(UIColor(red: 0.34, green: 0.39, blue: 0.46, alpha: 0.85).cgColor)
        cg.setLineWidth(6.0)
        cg.addPath(UIBezierPath(roundedRect: frame.insetBy(dx: 3, dy: 3), cornerRadius: outerRadius - 3).cgPath)
        cg.strokePath()
        cg.setStrokeColor(UIColor(red: 0.36, green: 0.90, blue: 0.46, alpha: 0.24).cgColor)
        cg.setLineWidth(2.0)
        cg.addPath(UIBezierPath(roundedRect: frame.insetBy(dx: 1, dy: 1), cornerRadius: outerRadius - 1).cgPath)
        cg.strokePath()
        cg.restoreGState()

        // Inner black glass bezel
        let innerGlassPath = UIBezierPath(roundedRect: frame.insetBy(dx: 8, dy: 8), cornerRadius: outerRadius - 8)
        cg.saveGState()
        cg.setFillColor(UIColor(red: 0.02, green: 0.02, blue: 0.03, alpha: 1).cgColor)
        cg.addPath(innerGlassPath.cgPath)
        cg.fillPath()
        cg.restoreGState()

        // Live rendered SwiftUI app screen clipped to exact OLED corner radius
        let screenPath = UIBezierPath(roundedRect: screenRect, cornerRadius: screenRadius)
        cg.saveGState()
        screenPath.addClip()
        screenImage.draw(in: screenRect)

        if isLandscape {
            // Dynamic Island along left edge in landscape
            let islandW: CGFloat = 24
            let islandH: CGFloat = 114
            let islandRect = CGRect(
                x: screenRect.minX + 16,
                y: screenRect.midY - islandH * 0.5,
                width: islandW,
                height: islandH
            )
            cg.setFillColor(UIColor.black.cgColor)
            cg.addPath(UIBezierPath(roundedRect: islandRect, cornerRadius: islandW * 0.5).cgPath)
            cg.fillPath()

            // Home indicator along bottom edge
            let homeW: CGFloat = 196
            let homeH: CGFloat = 6
            let homeRect = CGRect(
                x: screenRect.midX - homeW * 0.5,
                y: screenRect.maxY - 14,
                width: homeW,
                height: homeH
            )
            cg.setFillColor(UIColor.white.withAlphaComponent(0.52).cgColor)
            cg.addPath(UIBezierPath(roundedRect: homeRect, cornerRadius: 3).cgPath)
            cg.fillPath()
        } else {
            drawMinimalStatusBar(in: cg, screenRect: screenRect, isIPad: false)

            // Dynamic Island capsule centered in top safe area
            let islandW: CGFloat = 228
            let islandH: CGFloat = 58
            let islandRect = CGRect(
                x: screenRect.midX - islandW * 0.5,
                y: screenRect.minY + 24,
                width: islandW,
                height: islandH
            )
            cg.setFillColor(UIColor.black.cgColor)
            cg.addPath(UIBezierPath(roundedRect: islandRect, cornerRadius: islandH * 0.5).cgPath)
            cg.fillPath()

            // Subtle camera lens reflection inside Dynamic Island
            let lensRect = CGRect(x: islandRect.maxX - 42, y: islandRect.midY - 11, width: 22, height: 22)
            cg.setFillColor(UIColor(red: 0.10, green: 0.14, blue: 0.24, alpha: 0.85).cgColor)
            cg.fillEllipse(in: lensRect)

            // Home indicator pill at bottom
            let homeW: CGFloat = 310
            let homeH: CGFloat = 10
            let homeRect = CGRect(
                x: screenRect.midX - homeW * 0.5,
                y: screenRect.maxY - 26,
                width: homeW,
                height: homeH
            )
            cg.setFillColor(UIColor.white.withAlphaComponent(0.55).cgColor)
            cg.addPath(UIBezierPath(roundedRect: homeRect, cornerRadius: 5).cgPath)
            cg.fillPath()
        }
        cg.restoreGState()

        // Crisp subtle inner bezel hairline around OLED screen
        cg.saveGState()
        cg.setStrokeColor(UIColor.white.withAlphaComponent(0.10).cgColor)
        cg.setLineWidth(1.5)
        cg.addPath(screenPath.cgPath)
        cg.strokePath()
        cg.restoreGState()
    }

    private static func drawIPadBezel(
        in cg: CGContext,
        frame: CGRect,
        screenImage: UIImage,
        isLandscape: Bool
    ) {
        let outerRadius: CGFloat = 72
        let bezelThickness: CGFloat = 34
        let screenRect = frame.insetBy(dx: bezelThickness, dy: bezelThickness)
        let screenRadius = outerRadius - bezelThickness

        // Studio shadow
        cg.saveGState()
        cg.setShadow(
            offset: CGSize(width: 0, height: 34),
            blur: 80,
            color: UIColor.black.withAlphaComponent(0.72).cgColor
        )
        let outerPath = UIBezierPath(roundedRect: frame, cornerRadius: outerRadius)
        cg.setFillColor(UIColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1).cgColor)
        cg.addPath(outerPath.cgPath)
        cg.fillPath()
        cg.restoreGState()

        // Anodized aluminum outer rim
        cg.saveGState()
        cg.setStrokeColor(UIColor(red: 0.34, green: 0.39, blue: 0.46, alpha: 0.82).cgColor)
        cg.setLineWidth(6.0)
        cg.addPath(UIBezierPath(roundedRect: frame.insetBy(dx: 3, dy: 3), cornerRadius: outerRadius - 3).cgPath)
        cg.strokePath()
        cg.setStrokeColor(UIColor(red: 0.36, green: 0.90, blue: 0.46, alpha: 0.22).cgColor)
        cg.setLineWidth(2.0)
        cg.addPath(UIBezierPath(roundedRect: frame.insetBy(dx: 1, dy: 1), cornerRadius: outerRadius - 1).cgPath)
        cg.strokePath()
        cg.restoreGState()

        // Black bezel glass
        let glassPath = UIBezierPath(roundedRect: frame.insetBy(dx: 8, dy: 8), cornerRadius: outerRadius - 8)
        cg.saveGState()
        cg.setFillColor(UIColor(red: 0.02, green: 0.02, blue: 0.03, alpha: 1).cgColor)
        cg.addPath(glassPath.cgPath)
        cg.fillPath()
        cg.restoreGState()

        // Subtle front camera dot centered in top bezel
        let camRect = CGRect(x: frame.midX - 6, y: frame.minY + 14, width: 12, height: 12)
        cg.setFillColor(UIColor(red: 0.14, green: 0.18, blue: 0.28, alpha: 0.85).cgColor)
        cg.fillEllipse(in: camRect)

        // Screen content
        let screenPath = UIBezierPath(roundedRect: screenRect, cornerRadius: screenRadius)
        cg.saveGState()
        screenPath.addClip()
        screenImage.draw(in: screenRect)

        if !isLandscape {
            drawMinimalStatusBar(in: cg, screenRect: screenRect, isIPad: true)
        }

        // Home indicator pill
        let homeW: CGFloat = isLandscape ? 360 : 320
        let homeH: CGFloat = 8
        let homeRect = CGRect(
            x: screenRect.midX - homeW * 0.5,
            y: screenRect.maxY - 22,
            width: homeW,
            height: homeH
        )
        cg.setFillColor(UIColor.white.withAlphaComponent(0.50).cgColor)
        cg.addPath(UIBezierPath(roundedRect: homeRect, cornerRadius: 4).cgPath)
        cg.fillPath()
        cg.restoreGState()

        cg.saveGState()
        cg.setStrokeColor(UIColor.white.withAlphaComponent(0.10).cgColor)
        cg.setLineWidth(1.5)
        cg.addPath(screenPath.cgPath)
        cg.strokePath()
        cg.restoreGState()
    }

    private static func drawMinimalStatusBar(in cg: CGContext, screenRect: CGRect, isIPad: Bool) {
        let fontSize: CGFloat = isIPad ? 24 : 30
        let topY = screenRect.minY + (isIPad ? 14 : 36)
        let leftX = screenRect.minX + (isIPad ? 42 : 76)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: UIColor.white.withAlphaComponent(0.92),
        ]
        ("9:41" as NSString).draw(at: CGPoint(x: leftX, y: topY), withAttributes: attrs)

        // Clean vector battery icon at top-right (zero personal data)
        let battW: CGFloat = isIPad ? 44 : 52
        let battH: CGFloat = isIPad ? 22 : 26
        let battRect = CGRect(
            x: screenRect.maxX - (isIPad ? 44 : 76) - battW,
            y: topY + (fontSize - battH) * 0.5 + 2,
            width: battW,
            height: battH
        )
        cg.saveGState()
        cg.setStrokeColor(UIColor.white.withAlphaComponent(0.85).cgColor)
        cg.setLineWidth(2.5)
        cg.addPath(UIBezierPath(roundedRect: battRect, cornerRadius: 6).cgPath)
        cg.strokePath()
        let fillRect = battRect.insetBy(dx: 4, dy: 4)
        cg.setFillColor(UIColor.white.withAlphaComponent(0.92).cgColor)
        cg.addPath(UIBezierPath(roundedRect: fillRect, cornerRadius: 3).cgPath)
        cg.fillPath()
        let nub = CGRect(x: battRect.maxX + 2.5, y: battRect.midY - 5, width: 3.5, height: 10)
        cg.fill(nub)
        cg.restoreGState()
    }

    private static func drawLandscapeFooterPills(
        in cg: CGContext,
        canvasWidth: CGFloat,
        topY: CGFloat,
        items: [(title: String, detail: String)]
    ) {
        let margin: CGFloat = 100
        let gap: CGFloat = 28
        let cardW = (canvasWidth - margin * 2 - gap * CGFloat(items.count - 1)) / CGFloat(items.count)
        let cardH: CGFloat = 178

        for (idx, item) in items.enumerated() {
            let rect = CGRect(x: margin + CGFloat(idx) * (cardW + gap), y: topY, width: cardW, height: cardH)
            let path = UIBezierPath(roundedRect: rect, cornerRadius: 28)

            cg.saveGState()
            cg.setFillColor(UIColor(red: 0.10, green: 0.12, blue: 0.16, alpha: 0.88).cgColor)
            cg.addPath(path.cgPath)
            cg.fillPath()
            cg.setStrokeColor(UIColor(red: 0.34, green: 0.86, blue: 0.44, alpha: 0.34).cgColor)
            cg.setLineWidth(2.0)
            cg.addPath(path.cgPath)
            cg.strokePath()
            cg.restoreGState()

            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: roundedFont(size: 32, weight: .bold),
                .foregroundColor: UIColor.white,
            ]
            let detailAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 24, weight: .medium),
                .foregroundColor: UIColor.white.withAlphaComponent(0.70),
            ]
            (item.title as NSString).draw(
                in: CGRect(x: rect.minX + 30, y: rect.minY + 34, width: rect.width - 60, height: 48),
                withAttributes: titleAttrs
            )
            (item.detail as NSString).draw(
                in: CGRect(x: rect.minX + 30, y: rect.minY + 92, width: rect.width - 60, height: 64),
                withAttributes: detailAttrs
            )
        }
    }

    private static func roundedFont(size: CGFloat, weight: UIFont.Weight) -> UIFont {
        let base = UIFont.systemFont(ofSize: size, weight: weight)
        if let desc = base.fontDescriptor.withDesign(.rounded) {
            return UIFont(descriptor: desc, size: size)
        }
        return base
    }

    /// Writes an opaque sRGB PNG with no alpha channel (App Store Connect requirement).
    static func writeOpaqueRGBPNG(_ image: UIImage, to url: URL) throws {
        guard let cgSource = image.cgImage else {
            throw NSError(domain: "AppStoreSlideRenderer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing CGImage"])
        }
        let width = cgSource.width
        let height = cgSource.height
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
        guard let rgbCtx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw NSError(domain: "AppStoreSlideRenderer", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to create RGB CGContext"])
        }
        rgbCtx.draw(cgSource, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let opaqueCG = rgbCtx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else {
            throw NSError(domain: "AppStoreSlideRenderer", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG destination"])
        }
        let options: [CFString: Any] = [kCGImagePropertyHasAlpha: false]
        CGImageDestinationAddImage(dest, opaqueCG, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "AppStoreSlideRenderer", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG"])
        }
    }
}
#endif
