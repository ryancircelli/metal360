// SPDX-License-Identifier: 0BSD

import Combine
#if canImport(Darwin)
import Darwin
#endif
import Foundation
import GameController
import Metal360LauncherCore
import SwiftUI

/// Central observable state and `GCController` / Keyboard / Touch navigation coordinator.
@MainActor
public final class BladesLauncherViewModel: ObservableObject {
    private static let settingsDefaultsKey = "io.metal360.blades.launcherSettings.v1"

    @Published public var selectedBlade: BladeTab = .home
    @Published public var games: [GameEntry] = []
    @Published public var selectedGameIndex: Int = 0
    @Published public var selectedSaveStateIndex: Int = 0
    @Published public var homeCardIndex: Int = 0
    @Published public var gamesCardIndex: Int = 0
    @Published public var saveStatesCardIndex: Int = 0
    @Published public var splitScreenCardIndex: Int = 0
    @Published public var settingsCardIndex: Int = 0
    @Published public var settings: LauncherSettings {
        didSet { persistSettings() }
    }

    @Published public var isControllerConnected: Bool = false
    @Published public var connectedControllerName: String?
    @Published public var statusMessage: String?
    @Published public var errorMessage: String?
    @Published public var showTouchGamepadEditor: Bool = false
    @Published public var lastLaunchSpec: LaunchSpec?
    /// Full-screen in-game host is presented (iOS embedded titles).
    @Published public var isGameHostPresented: Bool = false
    /// Manual in-game touch overlay override from the host pill (`nil` = auto-hide rule).
    @Published public var touchOverlayOverride: Bool?
    /// A Files import is linking or copying data into Documents/Metal360/.
    @Published public var isImporting: Bool = false
    /// Active native iOS `UIDocumentPickerViewController` sheet mode (`.folder` or `.saveFiles`).
    @Published public var activeDocumentPicker: IOSDocumentPickerMode?
    /// Destination routing for the active document picker presentation.
    public var activeImportContext: Metal360ImportContext = .games(gameID: nil)
    /// Previous-run crash or current launch failure, surfaced on the Home & Diagnostics cards.
    @Published public var failureReport: DiagnosticFailureReport?
    /// Diagnostics sheet opened from the header button or Y button.
    @Published public var showDiagnosticsSheet: Bool = false
    /// Per-game settings sheet target (`nil` when dismissed).
    @Published public var gameSettingsTarget: GameEntry?

    /// Title id this app is dedicated to (`Metal360StandaloneTitleID`), or `nil` for the multi-game launcher.
    public let standaloneTitleID: String?
    /// The standalone game was already auto-launched (or the player returned to the menu); never auto-launch twice.
    @Published public private(set) var hasAutoLaunchedStandalone: Bool = false

    /// Per-launch diagnostic log store (`Documents/Metal360/Logs/`), when configured.
    public let diagnostics: DiagnosticLogStore?

    /// Weak/dynamic `rexhid` touch bridge (no-op without embedded engine dylibs).
    public let runtimeBridge: Metal360RuntimeBridge
    /// Embedded title lifecycle (iOS).
    public let gameSession: IOSGameSessionController
    /// TV / external display routing for the game host (TV Mode).
    public lazy var externalDisplay = ExternalDisplayManager()
    /// `P1`...`P4` physical controller slots for couch co-op.
    public lazy var controllerSlots = MultiControllerSlotManager()
    private let iosLayoutOverride: Metal360IOSLayout?

    private let scanner: LauncherLibraryScanner
    private let specBuilder: LaunchSpecBuilder
    private let gameLauncher: any GameLaunching
    private var cancellables: Set<AnyCancellable> = []
    private var lastStickNavigationDate: Date = .distantPast
    private var hasLoggedFirstTouchInput: Bool = false
    private var rumbleRouter: RumbleHapticsRouter?
    private var hapticsEnabledForSession = false

    public init(
        scanner: LauncherLibraryScanner = LauncherLibraryScanner(),
        specBuilder: LaunchSpecBuilder = LaunchSpecBuilder(),
        gameLauncher: (any GameLaunching)? = nil,
        initialSettings: LauncherSettings? = nil,
        initialGames: [GameEntry]? = nil,
        runtimeBridge: Metal360RuntimeBridge = .shared,
        gameSession: IOSGameSessionController? = nil,
        iosLayout: Metal360IOSLayout? = nil,
        standaloneTitleID: String? = StandaloneMode.titleID(),
        diagnostics: DiagnosticLogStore? = DiagnosticLogStore.shared
    ) {
        self.standaloneTitleID = standaloneTitleID
        self.scanner = scanner
        self.specBuilder = specBuilder
        self.runtimeBridge = runtimeBridge
        self.diagnostics = diagnostics
        self.failureReport = diagnostics?.previousRunFailureReport()
        self.gameSession = gameSession ?? IOSGameSessionController(bridge: runtimeBridge, diagnostics: diagnostics)
        self.iosLayoutOverride = iosLayout
        if let gameLauncher {
            self.gameLauncher = gameLauncher
        } else {
            #if os(macOS)
            self.gameLauncher = MacOSProcessLauncher()
            #else
            self.gameLauncher = DryRunGameLauncher()
            #endif
        }
        self.settings = initialSettings ?? Self.loadPersistedSettings()

        if let initialGames {
            self.games = initialGames
        } else {
            refreshLibrary()
        }
        self.gameSession.onCleanInAppQuit = { [weak self] in
            self?.closeGameHost()
        }
        setupControllerObservers()
    }

    public var isStandalone: Bool { standaloneTitleID != nil }

    /// The one game of a standalone app (`nil` in the multi-game launcher or while its module is missing).
    public var standaloneGame: GameEntry? {
        guard let standaloneTitleID else { return nil }
        return games.first { $0.titleId?.uppercased() == standaloneTitleID }
    }

    /// Starts the standalone game once when its `.m360` is ready; otherwise the single-game Home screen stays up.
    public func autoLaunchStandaloneIfReady() {
        guard isStandalone else { return }
        refreshLibrary()
        guard StandaloneMode.shouldAutoLaunch(
            standaloneTitleID: standaloneTitleID,
            game: standaloneGame,
            alreadyAutoLaunched: hasAutoLaunchedStandalone,
            hostPresented: isGameHostPresented
        ), let game = standaloneGame else { return }
        hasAutoLaunchedStandalone = true
        diagnostics?.log("standalone auto-launch \(game.gameID)", category: "session")
        launchGame(game, saveState: nil)
    }

    public var selectedGame: GameEntry? {
        guard games.indices.contains(selectedGameIndex) else { return nil }
        return games[selectedGameIndex]
    }

    public var selectedGameSaveStates: [SaveStateEntry] {
        selectedGame?.saveStates ?? []
    }

    public var selectedSaveState: SaveStateEntry? {
        let saves = selectedGameSaveStates
        guard saves.indices.contains(selectedSaveStateIndex) else { return nil }
        return saves[selectedSaveStateIndex]
    }

    /// All `.rexsp` savepoints across discovered games, sorted newest first.
    public var allSaveStates: [(game: GameEntry, save: SaveStateEntry)] {
        games
            .flatMap { game in game.saveStates.map { (game: game, save: $0) } }
            .sorted { $0.save.modifiedAt > $1.save.modifiedAt }
    }

    /// Formatted physical RAM badge for the console status strip.
    public var systemMemoryLabel: String {
        let gb = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
        return "\(max(1, Int(gb.rounded()))) GB RAM"
    }

    /// Returns whether a game already has seeded/existing profile save data on disk.
    public func hasSeededCareerSave(for game: GameEntry) -> Bool {
        #if os(iOS)
        guard let layout = iosLayout else { return false }
        let supportDir = layout.supportURL(for: game.titleKey)
        let marker = supportDir.appendingPathComponent(SeedSupportInstaller.markerFileName)
        if FileManager.default.fileExists(atPath: marker.path) {
            return true
        }
        if let items = try? FileManager.default.contentsOfDirectory(atPath: supportDir.path) {
            return items.contains { !$0.hasPrefix(".") }
        }
        return false
        #else
        let supportDir = settings.applicationSupportDirectoryURL.appendingPathComponent(game.titleKey, isDirectory: true)
        if let items = try? FileManager.default.contentsOfDirectory(atPath: supportDir.path) {
            return items.contains { !$0.hasPrefix(".") }
        }
        return false
        #endif
    }

    /// Short human-readable career/save status line for hero cards.
    public func saveStatusBadge(for game: GameEntry) -> String? {
        if !game.saveStates.isEmpty {
            let count = game.saveStates.count
            return "\(count) Savepoint\(count == 1 ? "" : "s")"
        }
        if hasSeededCareerSave(for: game) {
            if game.gameID.lowercased().contains("nfsmw") || game.titleId == "454107D9" {
                return "41% Career Save Ready"
            }
            return "Saved Career Ready"
        }
        return nil
    }

    /// Triggers the primary Feather-safe `.m360` copy picker (`asCopy: true`) directly on `@MainActor`, or rescans on macOS.
    /// Automatically routes the picked `.m360` to all matching embedded modules by `title_id` / `game_id`.
    public func triggerM360Import(context: Metal360ImportContext = .games(gameID: nil)) {
        #if os(iOS)
        presentDocumentPicker(mode: .m360Copy, context: context)
        #else
        refreshLibrary()
        #endif
    }

    /// Triggers the in-place `.m360` Security-Scoped Bookmark picker (`asCopy: false`) directly on `@MainActor`.
    public func triggerM360LinkImport(context: Metal360ImportContext = .games(gameID: nil)) {
        #if os(iOS)
        presentDocumentPicker(mode: .m360Link, context: context)
        #else
        refreshLibrary()
        #endif
    }

    /// Triggers the native iOS `.rexsp` save-state picker (`[rexsp, .data]`) directly on `@MainActor`, or rescans on macOS.
    public func triggerSaveImport(context: Metal360ImportContext) {
        #if os(iOS)
        presentDocumentPicker(mode: .saveFiles, context: context)
        #else
        refreshLibrary()
        #endif
    }

    /// Returns whether a persistent Security-Scoped Bookmark is currently saved for `game`.
    public func hasBookmarkedAsset(for game: GameEntry) -> Bool {
        guard let layout = iosLayout else { return false }
        let store = IOSAssetBookmarkStore(
            bookmarksDirectory: layout.bookmarksRootURL,
            useUserDefaultsFallback: true
        )
        return store.hasBookmark(for: game.gameID)
    }

    /// Returns a locally copied `.m360` archive under `Documents/Metal360/Assets/`, if present.
    public func localCopiedAssetURL(for game: GameEntry) -> URL? {
        guard let layout = iosLayout else { return nil }
        let fm = FileManager.default
        for stem in IOSAssetResolver.preferredM360Stems(for: game.gameID) {
            let candidate = layout.assetsRootURL.appendingPathComponent("\(stem).m360", isDirectory: false)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    /// Clears the saved Security-Scoped Bookmark for `game` without ever deleting user files in iCloud Drive.
    public func unlinkAsset(for game: GameEntry) {
        guard let layout = iosLayout else { return }
        let store = IOSAssetBookmarkStore(
            bookmarksDirectory: layout.bookmarksRootURL,
            useUserDefaultsFallback: true
        )
        let hadBookmark = store.hasBookmark(for: game.gameID)
        store.removeBookmark(for: game.gameID)
        let localCopy = localCopiedAssetURL(for: game)
        diagnostics?.log(
            "unlink asset for \(game.gameID): hadBookmark=\(hadBookmark) localCopy=\(localCopy?.lastPathComponent ?? "none")",
            category: "assets"
        )
        refreshLibrary()
        errorMessage = nil
        if hadBookmark, let localCopy {
            statusMessage = "Unlinked \(game.displayName). Local copy remains at Files › Metal360/Assets/\(localCopy.lastPathComponent)."
        } else if hadBookmark {
            statusMessage = "Unlinked \(game.displayName) (your iCloud Drive file was not deleted)."
        } else if let localCopy {
            statusMessage = "No bookmark to clear for \(game.displayName). Local copy is at Files › Metal360/Assets/\(localCopy.lastPathComponent)."
        } else {
            statusMessage = "No linked file to clear for \(game.displayName)."
        }
    }

    /// Triggers the native iOS `.m360` add-on picker to tail-append merge a DLC/update into the selected game's `.m360`.
    public func triggerMergeM360(for game: GameEntry) {
        #if os(iOS)
        presentDocumentPicker(mode: .mergeM360, context: .games(gameID: game.gameID))
        #else
        statusMessage = "Use `metal360 merge-m360 <base.m360> <addon.m360>` or select a local .m360 on iOS."
        #endif
    }

    #if os(iOS)
    /// Presents `UIDocumentPickerViewController` directly on the topmost UIKit VC from the button tap,
    /// avoiding fragile SwiftUI `.onChange` bounces underneath `.fullScreenCover`.
    private func presentDocumentPicker(mode: IOSDocumentPickerMode, context: Metal360ImportContext) {
        let gameLabel: String
        switch context {
        case .games(let id):
            gameLabel = id ?? "auto"
        case .saveStates(let id, _):
            gameLabel = id ?? "auto"
        }
        diagnostics?.log("trigger mode=\(mode.rawValue) game=\(gameLabel)", category: "picker")
        activeImportContext = context
        activeDocumentPicker = nil
        IOSDocumentPickerPresenter.present(
            mode: mode,
            diagnostics: diagnostics,
            onPick: { [weak self] urls in
                guard let self else { return }
                // The picker accepts any data file (dynamic UTTypes on re-signed installs), so check the extension here.
                if mode != .saveFiles, let wrong = urls.first(where: { !Metal360ImportTypes.isM360Pick($0) }) {
                    self.diagnostics?.log("rejected non-.m360 pick \(wrong.lastPathComponent) mode=\(mode.rawValue)", category: "picker")
                    self.errorMessage = "'\(wrong.lastPathComponent)' is not a .m360 game archive."
                    return
                }
                if mode == .mergeM360 {
                    self.mergeAddonM360(urls, context: context)
                } else {
                    let folderMode: Metal360FolderImportMode =
                        (mode == .m360Link) ? .linkInPlace : .copyToLocal
                    self.importFromFiles(
                        .success(urls),
                        context: context,
                        folderMode: folderMode
                    )
                }
            },
            onCancel: {},
            onError: { [weak self] message in
                self?.errorMessage = message
            }
        )
    }

    /// Opens the "Download from URL" sheet (direct `.m360` link or a directory page listing them).
    public func triggerURLDownload() {
        guard let layout = iosLayout else {
            errorMessage = "Documents directory unavailable."
            return
        }
        M360URLDownloadSheetPresenter.present(viewModel: self, layout: layout, diagnostics: diagnostics)
    }
    #endif

    /// Preferred starting directory for the native iOS document picker.
    public func preferredPickerDirectoryURL(for mode: IOSDocumentPickerMode) -> URL? {
        guard let layout = iosLayout else { return nil }
        let candidate: URL
        switch mode {
        case .m360Copy, .m360Link, .mergeM360:
            candidate = layout.assetsRootURL
        case .saveFiles:
            candidate = layout.savepointsRootURL
        }
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : layout.documentsURL
    }

    /// Routes a Files import to the appropriate separated picker (`.m360` picker for games, `.rexsp` picker for save states).
    public func triggerFilesImport(context: Metal360ImportContext) {
        switch context {
        case .games:
            triggerM360Import(context: context)
        case .saveStates:
            triggerSaveImport(context: context)
        }
    }

    // MARK: - Library Discovery

    public func refreshLibrary() {
        #if os(macOS)
        games = scanner.scanMacOSLibrary(
            launchersDirectory: settings.launchersDirectoryURL,
            applicationSupportDirectory: settings.applicationSupportDirectoryURL
        )
        #else
        if let layout = iosLayout {
            for line in LegacySupportMigration.migrateSupportFolders(in: layout.supportRootURL) { NSLog("[migrate] %@", line) }
            games = scanner.scanIOSModules(
                modulesDirectory: layout.gameModulesURL,
                frameworksDirectory: layout.frameworksURL,
                documentsDirectory: layout.documentsURL,
                bundledDataDirectory: layout.bundledDataRootURL,
                gameDataDirectory: standaloneTitleID == nil ? nil : layout.gameDataURL,
                includeUniversalVMArchives: true
            )
        } else {
            games = []
        }
        #endif

        if let standaloneTitleID {
            games = games.filter { $0.titleId?.uppercased() == standaloneTitleID }
        }
        for game in games {
            guard let support = supportURL(for: game) else { continue }
            AchievementStore.shared.importEngineFile(
                titleKey: game.titleKey,
                at: AchievementStore.engineFileURL(supportDirectory: support, titleKey: game.titleKey))
        }
        clampSelections()
        #if os(iOS)
        statusMessage = games.isEmpty
            ? "No Metal360 titles in Files (Metal360/)"
            : "Loaded \(games.count) Metal360 title\(games.count == 1 ? "" : "s")"
        #else
        statusMessage = games.isEmpty
            ? "No Metal360 titles found in \(settings.launchersDirectoryPath)"
            : "Loaded \(games.count) Metal360 title\(games.count == 1 ? "" : "s")"
        #endif
        errorMessage = nil
    }

    public func clampSelections() {
        if games.isEmpty {
            selectedGameIndex = 0
            selectedSaveStateIndex = 0
            gamesCardIndex = 0
        } else {
            selectedGameIndex = min(max(selectedGameIndex, 0), games.count - 1)
            gamesCardIndex = min(max(gamesCardIndex, 0), games.count)
            let saveCount = games[selectedGameIndex].saveStates.count
            selectedSaveStateIndex = saveCount == 0 ? 0 : min(max(selectedSaveStateIndex, 0), saveCount - 1)
        }
        homeCardIndex = min(max(homeCardIndex, 0), max(0, cardCount(for: .home) - 1))
        saveStatesCardIndex = min(max(saveStatesCardIndex, 0), max(0, cardCount(for: .saveStates) - 1))
        splitScreenCardIndex = min(max(splitScreenCardIndex, 0), max(0, cardCount(for: .splitScreen) - 1))
        settingsCardIndex = min(max(settingsCardIndex, 0), max(0, cardCount(for: .settings) - 1))
    }

    // MARK: - Channel & 3D Carousel Navigation

    public func cardCount(for channel: BladeTab) -> Int {
        switch channel {
        case .home:
            return 5
        case .games:
            return games.count + 1
        case .saveStates:
            return max(1, allSaveStates.count) + 1
        case .splitScreen:
            #if os(macOS)
            return 5
            #else
            return 2
            #endif
        case .settings:
            return 5
        }
    }

    public var currentCardIndex: Int {
        get {
            switch selectedBlade {
            case .home: return homeCardIndex
            case .games: return gamesCardIndex
            case .saveStates: return saveStatesCardIndex
            case .splitScreen: return splitScreenCardIndex
            case .settings: return settingsCardIndex
            }
        }
        set {
            let maxIdx = max(0, cardCount(for: selectedBlade) - 1)
            let clamped = min(max(newValue, 0), maxIdx)
            switch selectedBlade {
            case .home:
                homeCardIndex = clamped
            case .games:
                gamesCardIndex = clamped
                if clamped < games.count {
                    selectedGameIndex = clamped
                    selectedSaveStateIndex = 0
                }
            case .saveStates:
                saveStatesCardIndex = clamped
                let all = allSaveStates
                if clamped < all.count {
                    let target = all[clamped]
                    if let gIdx = games.firstIndex(where: { $0.id == target.game.id }) {
                        selectedGameIndex = gIdx
                        if let sIdx = games[gIdx].saveStates.firstIndex(where: { $0.id == target.save.id }) {
                            selectedSaveStateIndex = sIdx
                        }
                    }
                }
            case .splitScreen:
                splitScreenCardIndex = clamped
            case .settings:
                settingsCardIndex = clamped
            }
        }
    }

    public func selectBlade(_ blade: BladeTab) {
        withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
            selectedBlade = blade
        }
    }

    public func previousBlade() {
        guard !isGameHostPresented else { return }
        selectBlade(selectedBlade.previous())
    }

    public func nextBlade() {
        guard !isGameHostPresented else { return }
        selectBlade(selectedBlade.next())
    }

    public func selectCard(at index: Int) {
        guard !isGameHostPresented else { return }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            currentCardIndex = index
        }
    }

    /// Touch-native carousel action: immediately selects `index` and invokes its primary action.
    public func activateCard(at index: Int) {
        guard !isGameHostPresented else { return }
        selectCard(at: index)
        activatePrimary()
    }

    public func moveSelection(delta: Int) {
        guard !isGameHostPresented else { return }
        let count = cardCount(for: selectedBlade)
        guard count > 0 else { return }
        let target = min(max(currentCardIndex + delta, 0), count - 1)
        if target != currentCardIndex {
            selectCard(at: target)
        }
    }

    public func activatePrimary() {
        guard !isGameHostPresented else { return }
        switch selectedBlade {
        case .home:
            switch homeCardIndex {
            case 0:
                if let game = selectedGame {
                    launchGame(game, saveState: nil)
                } else {
                    triggerFilesImport(context: .games(gameID: nil))
                }
            case 1:
                selectBlade(.games)
            case 2:
                showTouchGamepadEditor = true
            case 3:
                triggerFilesImport(context: .games(gameID: selectedGame?.gameID))
            default:
                showDiagnosticsSheet = true
            }
        case .games:
            if gamesCardIndex < games.count {
                selectedGameIndex = gamesCardIndex
                launchSelectedSolo(saveState: nil)
            } else {
                triggerFilesImport(context: .games(gameID: selectedGame?.gameID))
            }
        case .saveStates:
            let all = allSaveStates
            if !all.isEmpty && saveStatesCardIndex < all.count {
                let entry = all[saveStatesCardIndex]
                launchGame(entry.game, saveState: entry.save)
            } else {
                triggerFilesImport(
                    context: .saveStates(gameID: selectedGame?.gameID, titleKey: selectedGame?.titleKey)
                )
            }
        case .splitScreen:
            #if os(macOS)
            switch splitScreenCardIndex {
            case 0:
                launchSelectedSolo(saveState: nil)
            case 1:
                settings.splitScreen.copies = 2
                launchSelectedSplitScreen()
            case 2:
                settings.splitScreen.copies = 3
                launchSelectedSplitScreen()
            case 3:
                settings.splitScreen.copies = 4
                launchSelectedSplitScreen()
            default:
                settings.splitScreen.audioMode = settings.splitScreen.audioMode == .firstCopyOnly ? .allCopies : .firstCopyOnly
            }
            #else
            if splitScreenCardIndex == 0 {
                launchSelectedSolo(saveState: nil)
            } else {
                showTouchGamepadEditor = true
            }
            #endif
        case .settings:
            switch settingsCardIndex {
            case 0:
                let profiles = PerformanceProfile.allCases
                if let idx = profiles.firstIndex(of: settings.performanceProfile) {
                    settings.performanceProfile = profiles[(idx + 1) % profiles.count]
                }
            case 1:
                settings.video.vsync.toggle()
            case 2:
                showTouchGamepadEditor = true
            case 3:
                showDiagnosticsSheet = true
            default:
                #if os(iOS)
                triggerFilesImport(context: .games(gameID: selectedGame?.gameID))
                #else
                refreshLibrary()
                #endif
            }
        }
    }

    public func handleBack() {
        guard !isGameHostPresented else { return }
        if gameSettingsTarget != nil {
            gameSettingsTarget = nil
        } else if showDiagnosticsSheet {
            showDiagnosticsSheet = false
        } else if showTouchGamepadEditor {
            showTouchGamepadEditor = false
        } else if selectedBlade != .home {
            selectBlade(.home)
        } else if homeCardIndex != 0 {
            selectCard(at: 0)
        }
    }

    // MARK: - Per-Game Settings & Shader Cache

    /// Opens the per-game settings sheet for `game` (selecting it in the library if present).
    public func openGameSettings(for game: GameEntry) {
        guard !isGameHostPresented else { return }
        if let idx = games.firstIndex(where: { $0.id == game.id }) {
            selectedGameIndex = idx
        }
        gameSettingsTarget = game
    }

    /// Returns the live `GameEntry` matching `game.id` from the latest library scan, or `game` itself.
    public func liveGame(for game: GameEntry) -> GameEntry {
        games.first(where: { $0.id == game.id }) ?? game
    }

    /// Returns the stored per-game settings override for `game`.
    public func gameOverride(for game: GameEntry) -> PerGameSettingsOverride {
        settings.override(for: game)
    }

    /// Mutates the per-game override for `game`, removing the dictionary entry if all fields are reset to global (`nil`).
    public func updateGameOverride(for game: GameEntry, _ mutate: (inout PerGameSettingsOverride) -> Void) {
        var current = settings.override(for: game)
        mutate(&current)
        if current.isEmpty {
            settings.gameOverrides.removeValue(forKey: game.titleKey)
        } else {
            settings.gameOverrides[game.titleKey] = current
        }
    }

    /// Clears all per-game settings overrides for `game` back to global defaults.
    public func resetGameOverrides(for game: GameEntry) {
        settings.gameOverrides.removeValue(forKey: game.titleKey)
        statusMessage = "Reset \(game.displayName) to global defaults."
    }

    /// Returns the `<support>/cache` directory URL for `game` on the current platform.
    public func shaderCacheURL(for game: GameEntry) -> URL? {
        #if os(iOS)
        guard let layout = iosLayout else { return nil }
        return ShaderCacheManager.cacheDirectoryURL(supportURL: layout.supportURL(for: game.titleKey))
        #else
        let supportURL = settings.applicationSupportDirectoryURL.appendingPathComponent(game.titleKey, isDirectory: true)
        return ShaderCacheManager.cacheDirectoryURL(supportURL: supportURL)
        #endif
    }

    public func shaderCacheSizeBytes(for game: GameEntry) -> UInt64 {
        guard let cacheURL = shaderCacheURL(for: game) else { return 0 }
        return ShaderCacheManager.cacheSizeBytes(at: cacheURL)
    }

    public func shaderCacheStatus(for game: GameEntry) -> String {
        guard let cacheURL = shaderCacheURL(for: game) else { return "Not yet compiled" }
        return ShaderCacheManager.formattedCacheStatus(at: cacheURL)
    }

    /// Clears only `<support>/cache` contents for `game` (never touches saves or savepoints).
    @discardableResult
    public func clearShaderCache(for game: GameEntry) -> UInt64 {
        guard let cacheURL = shaderCacheURL(for: game) else {
            statusMessage = "Shader cache unavailable for \(game.displayName)."
            return 0
        }
        do {
            let freed = try ShaderCacheManager.clearCache(at: cacheURL)
            diagnostics?.log(
                "cleared shader cache for \(game.gameID) at \(cacheURL.path) freed=\(freed) bytes",
                category: "cache"
            )
            errorMessage = nil
            if freed > 0 {
                statusMessage = "Cleared \(M360ArchiveMetadata.formatByteCount(freed)) shader cache for \(game.displayName)."
            } else {
                statusMessage = "Shader cache for \(game.displayName) is already empty."
            }
            return freed
        } catch {
            errorMessage = "Could not clear shader cache: \(error.localizedDescription)"
            diagnostics?.log("failed to clear shader cache for \(game.gameID): \(error.localizedDescription)", category: "cache")
            return 0
        }
    }

    // MARK: - Launch Actions

    public func launchGame(_ game: GameEntry, saveState: SaveStateEntry?, forcePrecompileShaders: Bool = false) {
        if let idx = games.firstIndex(where: { $0.id == game.id }) {
            selectedGameIndex = idx
        }
        launchSelectedSolo(saveState: saveState, forcePrecompileShaders: forcePrecompileShaders)
    }

    public func launchSelectedSolo(saveState: SaveStateEntry?, forcePrecompileShaders: Bool = false) {
        guard let game = selectedGame else {
            errorMessage = "Select a Metal360 game first."
            return
        }
        if case .iOSModule = game.source {
            launchEmbeddedGame(game, saveState: saveState, forcePrecompileShaders: forcePrecompileShaders)
            return
        }
        do {
            let spec = try specBuilder.build(
                game: game,
                mode: .solo(saveState: saveState),
                settings: settings,
                forcePrecompileShaders: forcePrecompileShaders,
                loadSavepointURL: saveState?.fileURL
            )
            try gameLauncher.launch(spec)
            lastLaunchSpec = spec
            errorMessage = nil
            if forcePrecompileShaders {
                statusMessage = "Precompiling shaders & launching \(game.displayName)"
            } else if let saveState {
                statusMessage = "Launching \(game.displayName) from save state '\(saveState.name)'"
            } else {
                statusMessage = "Launching \(game.displayName) (Solo)"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func launchSelectedSplitScreen() {
        guard let game = selectedGame else {
            errorMessage = "Select a Metal360 game first."
            return
        }
        do {
            let spec = try specBuilder.build(
                game: game,
                mode: .splitScreen(settings.splitScreen),
                settings: settings
            )
            try gameLauncher.launch(spec)
            lastLaunchSpec = spec
            errorMessage = nil
            statusMessage = "Launching \(game.displayName) (\(settings.splitScreen.copies)-Player Split Screen, \(settings.splitScreen.audioMode.displayName))"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func deleteSaveState(_ entry: SaveStateEntry) {
        do {
            try FileManager.default.removeItem(at: entry.fileURL)
            refreshLibrary()
            statusMessage = "Removed save state '\(entry.name)'"
        } catch {
            errorMessage = "Could not delete save state: \(error.localizedDescription)"
        }
    }

    // MARK: - Embedded iOS Game Host

    /// Resolved on-device layout (`Bundle.main` + Documents) or the injected override.
    public var iosLayout: Metal360IOSLayout? {
        iosLayoutOverride ?? Metal360IOSLayout.current()
    }

    /// Enters the full-screen host for an embedded `libgame_<id>.dylib` title. When retail assets
    /// are still missing the host opens with a status banner instead of starting the engine.
    public func launchEmbeddedGame(
        _ game: GameEntry,
        saveState: SaveStateEntry?,
        forcePrecompileShaders: Bool = false
    ) {
        guard let layout = iosLayout else {
            errorMessage = "Documents directory unavailable."
            return
        }
        do {
            let plan = try IOSGameLaunchPlanner(layout: layout).plan(
                for: game,
                saveState: saveState,
                settings: settings,
                forcePrecompileShaders: forcePrecompileShaders,
                universalVMAvailable: runtimeBridge.bindUniversalVM(),
                loadSavepointURL: saveState?.fileURL
            )
            touchOverlayOverride = settings.effectiveTouchControlsOverride(for: game)
            hasLoggedFirstTouchInput = false
            installRumbleHaptics(for: game)
            let shouldConnectTouch = shouldShowInGameTouchOverlay
            if plan.isReady && shouldConnectTouch {
                let connected = runtimeBridge.setTouchConnected(true)
                diagnostics?.log(
                    "virtual pad connected=\(connected) (phase=pre-start, physicalController=\(isControllerConnected))",
                    category: "touch"
                )
            }
            try gameSession.start(
                plan,
                connectVirtualTouchPad: shouldConnectTouch,
                forcePrecompileShaders: forcePrecompileShaders
            )
            isGameHostPresented = true
            errorMessage = nil
            if plan.isReady {
                if forcePrecompileShaders {
                    statusMessage = "Precompiling shaders for \(game.displayName)…"
                } else {
                    statusMessage = saveState.map { "Playing \(game.displayName) from '\($0.name)'" } ?? "Playing \(game.displayName)"
                }
            } else {
                statusMessage = "Assets needed for \(game.displayName)"
            }
        } catch {
            errorMessage = error.localizedDescription
            diagnostics?.log("launch failed for \(game.gameID): \(error.localizedDescription)", category: "session")
            failureReport = diagnostics?.currentFailureReport(title: "\(game.displayName) failed to launch")
        }
    }

    // MARK: - Diagnostics

    /// Writes a combined `.txt` (latest.log + previous crash log + last-crash.txt) for export.
    public func makeDiagnosticExport() -> URL? {
        guard let diagnostics else { return nil }
        do {
            return try diagnostics.makeExportBundle()
        } catch {
            errorMessage = "Could not build diagnostics: \(error.localizedDescription)"
            return nil
        }
    }

    /// Report for the diagnostics sheet: the pending failure, or the tail of the current log.
    public var diagnosticsSnapshot: DiagnosticFailureReport? {
        failureReport ?? diagnostics?.currentFailureReport(title: "Current session log")
    }

    public func dismissFailureReport() {
        if failureReport?.crashMarker != nil {
            diagnostics?.acknowledgeCrash()
        }
        failureReport = nil
    }

    /// Whether the in-game touch overlay is shown (auto-hides with a physical controller).
    public var shouldShowInGameTouchOverlay: Bool {
        touchOverlayOverride ?? settings.touchPad.shouldDisplayOverlay(hardwareControllerConnected: isControllerConnected)
    }

    public func toggleInGameTouchOverlay() {
        let next = !shouldShowInGameTouchOverlay
        touchOverlayOverride = next
        syncVirtualTouchConnection(reason: "toggle")
    }

    /// Synchronizes `rex_touch_input_set_connected` with `shouldShowInGameTouchOverlay` and logs status.
    public func syncVirtualTouchConnection(reason: String) {
        let desired = shouldShowInGameTouchOverlay
        let applied = runtimeBridge.setTouchConnected(desired)
        rumbleRouter?.isEnabled = hapticsEnabledForSession && desired
        diagnostics?.log(
            "virtual pad connected=\(desired && applied) (requested=\(desired), applied=\(applied), reason=\(reason), physicalController=\(isControllerConnected))",
            category: "touch"
        )
    }

    /// Forwards every touch overlay change to `rex_touch_input_set` (Player 1).
    public func forwardTouchSnapshot(_ snapshot: VirtualGamepadSnapshot) {
        let forwarded = runtimeBridge.setTouchState(snapshot, active: true)
        if !hasLoggedFirstTouchInput {
            let hasNonNeutralInput = !snapshot.buttons.isEmpty
                || snapshot.leftTrigger > 0.05
                || snapshot.rightTrigger > 0.05
                || abs(snapshot.leftX) > 0.05
                || abs(snapshot.leftY) > 0.05
                || abs(snapshot.rightX) > 0.05
                || abs(snapshot.rightY) > 0.05
            if hasNonNeutralInput {
                hasLoggedFirstTouchInput = true
                diagnostics?.log(
                    String(
                        format: "first touch input forwarded buttons=0x%04X L=(%.2f,%.2f) R=(%.2f,%.2f) LT=%.2f RT=%.2f forwarded=%@",
                        snapshot.buttons.rawValue,
                        snapshot.leftX, snapshot.leftY,
                        snapshot.rightX, snapshot.rightY,
                        snapshot.leftTrigger, snapshot.rightTrigger,
                        forwarded ? "true" : "false"
                    ),
                    category: "touch"
                )
            }
        }
    }

    /// Routes engine rumble to iPhone haptics for the launching game (iOS hardware with a Taptic Engine only).
    /// Rumble plays only while the virtual pad is connected, so a physical controller never buzzes the phone.
    private func installRumbleHaptics(for game: GameEntry) {
        removeRumbleHaptics()
        #if os(iOS)
        guard runtimeBridge.supportsRumbleCallback, CoreHapticsRumbleOutput.isSupported else { return }
        let router = RumbleHapticsRouter(output: CoreHapticsRumbleOutput())
        rumbleRouter = router
        hapticsEnabledForSession = settings.effectiveHapticsEnabled(for: game)
        router.isEnabled = hapticsEnabledForSession && shouldShowInGameTouchOverlay
        runtimeBridge.setRumbleHandler { user, left, right in
            router.handle(userIndex: user, left: left, right: right)
        }
        #endif
    }

    private func removeRumbleHaptics() {
        runtimeBridge.setRumbleHandler(nil)
        rumbleRouter?.silence()
        rumbleRouter = nil
        hapticsEnabledForSession = false
    }

    /// Taps the virtual Guide button (opens/toggles the title's / runtime's guide overlay).
    public func pulseGuideButton() {
        let keepTouchConnected = shouldShowInGameTouchOverlay
        if !keepTouchConnected {
            runtimeBridge.setTouchConnected(true)
        }
        runtimeBridge.setTouchState(VirtualGamepadSnapshot(buttons: .guide), active: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            self.runtimeBridge.setTouchState(VirtualGamepadSnapshot(), active: keepTouchConnected)
            if !keepTouchConnected {
                self.runtimeBridge.setTouchConnected(self.shouldShowInGameTouchOverlay)
            }
        }
    }

    /// Leaves the host when no title is running (assets banner / finished / failed).
    public func closeGameHost() {
        guard !gameSession.isRunning else { return }
        switch gameSession.state {
        case .failed(let message):
            failureReport = diagnostics?.currentFailureReport(title: "Title failed: \(message)")
        case .finished(let gameID, let code) where code != 0:
            failureReport = diagnostics?.currentFailureReport(title: "\(gameID) exited with code \(code)")
        default:
            break
        }
        gameSession.dismiss()
        removeRumbleHaptics()
        hasAutoLaunchedStandalone = true
        isGameHostPresented = false
        touchOverlayOverride = nil
        hasLoggedFirstTouchInput = false
        refreshLibrary()
    }

    /// Quits a running title. When the engine exports `rex_ios_request_shutdown`, signals
    /// a clean in-app return to the 2008 NXE launcher (with a 5-second watchdog fallback to
    /// `_exit(0)`). Otherwise terminates cleanly via `_exit(0)`.
    public func quitRunningTitle() {
        runtimeBridge.clearTouchState()
        removeRumbleHaptics()
        if gameSession.isRunning {
            if gameSession.requestQuit() {
                statusMessage = "Returning to Launcher…"
                return
            }
            diagnostics?.log("rex_ios_request_shutdown unavailable; terminating via _exit(0)", category: "session")
            #if canImport(Darwin)
            fflush(stdout)
            fflush(stderr)
            Darwin._exit(0)
            #else
            exit(0)
            #endif
        }
        closeGameHost()
    }

    // MARK: - Files Import

    /// Links picked game folders in-place via persistent Security-Scoped Bookmarks (or copies `.rexsp` saves / local fallback) off the main thread.
    public func importFromFiles(
        _ result: Result<[URL], Error>,
        context: Metal360ImportContext,
        folderMode: Metal360FolderImportMode = .linkInPlace,
        discardSourcesOnFailure: Bool = false
    ) {
        let urls: [URL]
        switch result {
        case .success(let picked):
            urls = picked
        case .failure(let error):
            errorMessage = "Import cancelled: \(error.localizedDescription)"
            diagnostics?.log("fileImporter cancelled/failed: \(error.localizedDescription)", category: "import")
            return
        }
        guard !urls.isEmpty, let layout = iosLayout else { return }
        isImporting = true
        statusMessage = folderMode == .linkInPlace ? "Linking \(urls.first?.lastPathComponent ?? "folder")…" : "Importing \(urls.count) item\(urls.count == 1 ? "" : "s")…"
        let importer = Metal360DocumentImporter(layout: layout)
        let diag = diagnostics
        let requiredMarker: String? = {
            if case .games(let gameID) = context,
               let gameID,
               let manifestData = try? Data(contentsOf: layout.gameModulesURL.appendingPathComponent("\(gameID)/GameModule.json")),
               let manifest = try? JSONDecoder().decode(IOSGameModuleManifest.self, from: manifestData) {
                return manifest.requiredAssetMarker
            }
            return "default.xex"
        }()

        Task { [weak self] in
            let outcome: (results: [Metal360ImportResult], failure: String?) = await Task.detached(priority: .userInitiated) {
                var imported: [Metal360ImportResult] = []
                var failures: [String] = []
                for url in urls {
                    do {
                        let res = try importer.importItem(
                            at: url,
                            context: context,
                            folderMode: folderMode,
                            requiredMarker: requiredMarker,
                            useUserDefaultsBookmarkFallback: true,
                            diagnostics: diag
                        )
                        imported.append(res)
                    } catch {
                        failures.append(error.localizedDescription)
                        if discardSourcesOnFailure {
                            try? FileManager.default.removeItem(at: url)
                        }
                    }
                }
                return (imported, failures.first)
            }.value
            guard let self else { return }
            self.isImporting = false
            self.refreshLibrary()
            if let failure = outcome.failure {
                self.errorMessage = failure
            } else {
                if let matched = outcome.results.last?.matchedGameIDs, !matched.isEmpty {
                    self.focusOnImportedGame(matchedGameIDs: matched)
                }
                if let customStatus = outcome.results.last?.statusMessage {
                    self.errorMessage = nil
                    self.statusMessage = customStatus
                } else {
                    self.errorMessage = nil
                    self.statusMessage = "Imported \(outcome.results.count) item\(outcome.results.count == 1 ? "" : "s") into Metal360/"
                }
            }
        }
    }

    /// Switches library focus to the first embedded game matched by an `.m360` import.
    private func focusOnImportedGame(matchedGameIDs: [String]) {
        let lowered = Set(matchedGameIDs.map { $0.lowercased() })
        if let idx = games.firstIndex(where: { lowered.contains($0.gameID.lowercased()) }) {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                selectedGameIndex = idx
                gamesCardIndex = idx
                selectedSaveStateIndex = 0
            }
        }
    }

    /// Handles an incoming file URL from iOS "Share → Open in Metal360" / Files app (`.onOpenURL`).
    public func handleIncomingOpenURL(_ url: URL) {
        diagnostics?.log("url=\(url.path)", category: "openURL")
        guard let layout = iosLayout else {
            errorMessage = "Documents directory unavailable."
            return
        }
        isImporting = true
        statusMessage = "Opening \(url.lastPathComponent)…"
        let fallbackGameID = selectedGame?.gameID
        let importer = Metal360DocumentImporter(layout: layout)
        let diag = diagnostics

        Task { [weak self] in
            let outcome: Result<Metal360ImportResult, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    let res = try importer.importIncomingOpenURL(
                        url,
                        fallbackGameID: fallbackGameID,
                        useUserDefaultsBookmarkFallback: true,
                        diagnostics: diag
                    )
                    return .success(res.result)
                } catch {
                    diag?.log("openURL import failed for \(url.lastPathComponent): \(error.localizedDescription)", category: "openURL")
                    return .failure(error)
                }
            }.value
            guard let self else { return }
            self.isImporting = false
            self.refreshLibrary()
            switch outcome {
            case .success(let res):
                if !res.matchedGameIDs.isEmpty {
                    self.focusOnImportedGame(matchedGameIDs: res.matchedGameIDs)
                }
                self.errorMessage = nil
                self.statusMessage = res.statusMessage ?? "Imported \(url.lastPathComponent)"
            case .failure(let error):
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// Crash-safe tail-append in-place merge of a picked add-on `.m360` into the target game's linked `.m360`.
    public func mergeAddonM360(_ urls: [URL], context: Metal360ImportContext) {
        guard let addonURL = urls.first, let layout = iosLayout else { return }
        guard case .games(let targetID) = context,
              let gameID = targetID ?? selectedGame?.gameID
        else {
            errorMessage = "Select a game backed by an .m360 archive before merging."
            return
        }
        let resolvedBase = IOSAssetResolver.resolveDetailed(
            gameID: gameID,
            requiredMarker: nil,
            documentsAssetsURL: layout.assetsURL(for: gameID),
            documentsDirectory: layout.documentsURL,
            bundledAssetsURL: layout.bundledDataURL(for: gameID),
            bookmarksDirectory: layout.bookmarksRootURL,
            useUserDefaultsBookmarkFallback: true
        )
        guard let baseURL = resolvedBase.url, IOSAssetResolver.isM360File(baseURL) else {
            errorMessage = "Game '\(gameID)' is not linked to an .m360 archive yet."
            return
        }

        isImporting = true
        statusMessage = "Merging \(addonURL.lastPathComponent) into \(baseURL.lastPathComponent)…"
        let baseScopedRoot = resolvedBase.securityScopedRootURL
        let diag = diagnostics

        Task { [weak self] in
            let outcome: Result<M360ArchiveMetadata, Error> = await Task.detached(priority: .userInitiated) {
                let baseScoped = baseScopedRoot?.startAccessingSecurityScopedResource() ?? false
                let addonScoped = addonURL.startAccessingSecurityScopedResource()
                defer {
                    if addonScoped { addonURL.stopAccessingSecurityScopedResource() }
                    if baseScoped { baseScopedRoot?.stopAccessingSecurityScopedResource() }
                }
                do {
                    let merged = try M360ArchiveMerger.merge(addonURL: addonURL, into: baseURL)
                    diag?.log("merged \(addonURL.lastPathComponent) into \(baseURL.lastPathComponent): \(merged.badgeSummary)", category: "m360")
                    return .success(merged)
                } catch {
                    diag?.log("merge failed (\(addonURL.lastPathComponent) -> \(baseURL.lastPathComponent)): \(error.localizedDescription)", category: "m360")
                    return .failure(error)
                }
            }.value
            guard let self else { return }
            self.isImporting = false
            self.refreshLibrary()
            switch outcome {
            case .success(let meta):
                self.errorMessage = nil
                self.statusMessage = "Merged \(addonURL.lastPathComponent) • \(meta.badgeSummary)"
            case .failure(let error):
                self.errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - GCController Integration

    private func setupControllerObservers() {
        NotificationCenter.default.publisher(for: .GCControllerDidConnect)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshConnectedControllers()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .GCControllerDidDisconnect)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshConnectedControllers()
            }
            .store(in: &cancellables)

        refreshConnectedControllers()
    }

    public func refreshConnectedControllers() {
        let allControllers = GCController.controllers()
        let controllers = allControllers.filter {
            $0.extendedGamepad != nil || $0.microGamepad != nil
        }
        isControllerConnected = !controllers.isEmpty
        connectedControllerName = controllers.first?.vendorName ?? (controllers.isEmpty ? nil : "Game Controller")
        diagnostics?.log(
            "physical controllers=\(controllers.count) (raw GCController=\(allControllers.count), names=[\(controllers.compactMap(\.vendorName).joined(separator: ", "))])",
            category: "touch"
        )

        for controller in controllers {
            bindController(controller)
        }
    }

    private func bindController(_ controller: GCController) {
        if let pad = controller.extendedGamepad {
            pad.leftShoulder.pressedChangedHandler = { [weak self] _, _, pressed in
                guard pressed else { return }
                Task { @MainActor in self?.previousBlade() }
            }
            pad.rightShoulder.pressedChangedHandler = { [weak self] _, _, pressed in
                guard pressed else { return }
                Task { @MainActor in self?.nextBlade() }
            }
            pad.dpad.up.pressedChangedHandler = { [weak self] _, _, pressed in
                guard pressed else { return }
                Task { @MainActor in self?.previousBlade() }
            }
            pad.dpad.down.pressedChangedHandler = { [weak self] _, _, pressed in
                guard pressed else { return }
                Task { @MainActor in self?.nextBlade() }
            }
            pad.dpad.left.pressedChangedHandler = { [weak self] _, _, pressed in
                guard pressed else { return }
                Task { @MainActor in self?.moveSelection(delta: -1) }
            }
            pad.dpad.right.pressedChangedHandler = { [weak self] _, _, pressed in
                guard pressed else { return }
                Task { @MainActor in self?.moveSelection(delta: 1) }
            }
            pad.leftThumbstick.valueChangedHandler = { [weak self] _, xValue, yValue in
                Task { @MainActor in
                    self?.handleThumbstickNavigation(x: xValue, y: yValue)
                }
            }
            pad.buttonA.pressedChangedHandler = { [weak self] _, _, pressed in
                guard pressed else { return }
                Task { @MainActor in self?.activatePrimary() }
            }
            pad.buttonB.pressedChangedHandler = { [weak self] _, _, pressed in
                guard pressed else { return }
                Task { @MainActor in self?.handleBack() }
            }
            pad.buttonY.pressedChangedHandler = { [weak self] _, _, pressed in
                guard pressed else { return }
                Task { @MainActor in
                    guard let self, !self.isGameHostPresented else { return }
                    self.showDiagnosticsSheet.toggle()
                }
            }
        } else if let micro = controller.microGamepad {
            micro.dpad.up.pressedChangedHandler = { [weak self] _, _, pressed in
                guard pressed else { return }
                Task { @MainActor in self?.previousBlade() }
            }
            micro.dpad.down.pressedChangedHandler = { [weak self] _, _, pressed in
                guard pressed else { return }
                Task { @MainActor in self?.nextBlade() }
            }
            micro.dpad.left.pressedChangedHandler = { [weak self] _, _, pressed in
                guard pressed else { return }
                Task { @MainActor in self?.moveSelection(delta: -1) }
            }
            micro.dpad.right.pressedChangedHandler = { [weak self] _, _, pressed in
                guard pressed else { return }
                Task { @MainActor in self?.moveSelection(delta: 1) }
            }
            micro.buttonA.pressedChangedHandler = { [weak self] _, _, pressed in
                guard pressed else { return }
                Task { @MainActor in self?.activatePrimary() }
            }
            micro.buttonX.pressedChangedHandler = { [weak self] _, _, pressed in
                guard pressed else { return }
                Task { @MainActor in self?.handleBack() }
            }
        }
    }

    private func handleThumbstickNavigation(x: Float, y: Float) {
        let now = Date()
        guard now.timeIntervalSince(lastStickNavigationDate) > 0.22 else { return }
        if abs(y) >= abs(x) {
            if y > 0.65 {
                lastStickNavigationDate = now
                previousBlade()
            } else if y < -0.65 {
                lastStickNavigationDate = now
                nextBlade()
            }
        } else {
            if x < -0.65 {
                lastStickNavigationDate = now
                moveSelection(delta: -1)
            } else if x > 0.65 {
                lastStickNavigationDate = now
                moveSelection(delta: 1)
            }
        }
    }

    // MARK: - Persistence

    private func persistSettings() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: Self.settingsDefaultsKey)
        }
    }

    private static func loadPersistedSettings() -> LauncherSettings {
        guard let data = UserDefaults.standard.data(forKey: settingsDefaultsKey),
              let decoded = try? JSONDecoder().decode(LauncherSettings.self, from: data)
        else {
            return LauncherSettings()
        }
        return decoded
    }
}
