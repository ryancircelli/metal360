// SPDX-License-Identifier: 0BSD

import CoreGraphics
import Foundation
import Metal360LauncherCore
import XCTest

final class TouchLayoutStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var store: TouchLayoutStore!

    private let peggleID = "58410954"
    private let halo3ID = "4D5307E6"
    private let bo2ID = "415608C3"
    private let forzaID = "4D530910"
    private let canvas = CGSize(width: 874, height: 402)

    override func setUp() {
        super.setUp()
        suiteName = "TouchLayoutStoreTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        store = TouchLayoutStore(defaults: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        store = nil
        defaults = nil
        super.tearDown()
    }

    // MARK: - Backward-compatible JSON decoding

    func testBackwardCompatibleDecodeOfOldGlobalOnlyJSON() throws {
        // Older global-only payload missing newer fields (gyro, hiddenControls, placements, preset).
        let oldJSON = #"{"scale":1.25,"opacity":0.78}"#
        defaults.set(Data(oldJSON.utf8), forKey: TouchLayoutStore.globalKey)

        let loaded = store.load(titleKey: halo3ID)
        XCTAssertEqual(loaded.preset, .standardXbox)
        XCTAssertEqual(loaded.scale, 1.25, accuracy: 1e-9)
        XCTAssertEqual(loaded.opacity, 0.78, accuracy: 1e-9)
        XCTAssertTrue(loaded.placements.isEmpty)
        XCTAssertTrue(loaded.hiddenControls.isEmpty)
        XCTAssertTrue(loaded.autoHideWhenControllerConnected)
        XCTAssertEqual(loaded.gyroMode, .off)
        XCTAssertEqual(loaded.gyroSensitivity, 1.0, accuracy: 1e-9)
        XCTAssertFalse(loaded.gyroInvertY)
    }

    func testDecodeToleratesUnknownEnumValuesAndClampsOutOfRangeFields() throws {
        let json = """
        {
            "preset": "futureExperimentalLayout",
            "gyroMode": "futureMotionMode",
            "scale": 9.5,
            "opacity": -0.5,
            "gyroSensitivity": 42.0,
            "placements": {
                "leftStick": { "x": -0.4, "y": 1.8 }
            }
        }
        """
        defaults.set(Data(json.utf8), forKey: TouchLayoutStore.globalKey)

        let loaded = store.load()
        XCTAssertEqual(loaded.preset, .standardXbox)
        XCTAssertEqual(loaded.gyroMode, .off)
        XCTAssertEqual(loaded.scale, TouchLayoutProfile.scaleRange.upperBound)
        XCTAssertEqual(loaded.opacity, TouchLayoutProfile.opacityRange.lowerBound)
        XCTAssertEqual(loaded.gyroSensitivity, GyroAimProcessor.sensitivityRange.upperBound)
        XCTAssertEqual(
            loaded.placements[TouchControlCluster.leftStick.rawValue],
            TouchControlPlacement(x: 0.0, y: 1.0)
        )
    }

    func testDecodeLegacyTouchPadLayoutJSON() throws {
        var legacy = TouchPadLayout(
            opacity: 0.48,
            controlScale: 1.2,
            autoHideWithHardwareController: false
        )
        legacy.setOffset(NormalizedOffset(x: 0.05, y: -0.04), for: .faceButtons)
        let data = try JSONEncoder().encode(legacy)
        defaults.set(data, forKey: TouchLayoutStore.globalKey)

        let loaded = store.load(titleKey: bo2ID)
        XCTAssertEqual(loaded.preset, .standardXbox)
        XCTAssertEqual(loaded.opacity, 0.48, accuracy: 1e-9)
        XCTAssertEqual(loaded.scale, 1.2, accuracy: 1e-9)
        XCTAssertFalse(loaded.autoHideWhenControllerConnected)
        let baseFace = MultiTouchGamepadGeometry.baseAnchor(for: .faceButtons)
        XCTAssertEqual(loaded.placement(for: .faceButtons).x, baseFace.x + 0.05, accuracy: 1e-9)
        XCTAssertEqual(loaded.placement(for: .faceButtons).y, baseFace.y - 0.04, accuracy: 1e-9)
    }

    // MARK: - Per-game isolation & canonical keys

    func testPerGameOverrideDoesNotAffectOtherGamesOrGlobalDefault() {
        var global = TouchLayoutProfile.preset(.standardXbox)
        global.opacity = 0.55
        store.save(global)

        var peggle = TouchLayoutProfile.preset(.arcadeOneHanded)
        peggle.setPlacement(TouchControlPlacement(x: 0.76, y: 0.69), for: .leftStick)
        store.save(peggle, titleKey: peggleID)

        // Peggle loads its saved Arcade / 1-Handed profile.
        XCTAssertTrue(store.hasOverride(titleKey: peggleID))
        XCTAssertEqual(store.load(titleKey: peggleID), peggle)

        // Halo 3 and BO2 inherit Global Default untouched.
        XCTAssertFalse(store.hasOverride(titleKey: halo3ID))
        XCTAssertFalse(store.hasOverride(titleKey: bo2ID))
        XCTAssertEqual(store.load(titleKey: halo3ID), global)
        XCTAssertEqual(store.load(titleKey: bo2ID), global)
        XCTAssertEqual(store.loadGlobal(), global)
        XCTAssertEqual(store.overriddenTitleKeys(), [peggleID])
    }

    func testCanonicalTitleKeyNormalizesCaseWhitespaceAndSuffix() {
        let custom = TouchLayoutProfile.preset(.racing)
        store.save(custom, titleKey: "  415608c3 [Call of Duty Black Ops II]  ")

        XCTAssertEqual(TouchLayoutStore.canonicalTitleKey("415608c3"), bo2ID)
        XCTAssertEqual(TouchLayoutStore.canonicalTitleKey("415608C3 - BO2"), bo2ID)
        XCTAssertEqual(TouchLayoutStore.canonicalTitleKey("   "), nil)
        XCTAssertEqual(TouchLayoutStore.canonicalTitleKey("peggle-demo"), "peggle-demo")

        XCTAssertTrue(store.hasOverride(titleKey: bo2ID))
        XCTAssertEqual(store.load(titleKey: bo2ID), custom)
        XCTAssertEqual(store.load(titleKey: "415608c3"), custom)
        XCTAssertEqual(store.overriddenTitleKeys(), [bo2ID])
    }

    func testEmptyTitleKeyFallsBackToGlobalWithoutCreatingBlankOverride() {
        let minimal = TouchLayoutProfile.preset(.minimal)
        store.save(minimal, titleKey: "   ")

        XCTAssertTrue(store.overriddenTitleKeys().isEmpty)
        XCTAssertTrue(store.hasGlobal())
        XCTAssertEqual(store.loadGlobal(), minimal)
        XCTAssertFalse(store.hasOverride(titleKey: "   "))
    }

    func testLegacyLowercaseRawKeyReadsAndCleansUpOnSaveOrRemove() throws {
        let legacyOverride = TouchLayoutProfile.preset(.minimal)
        let data = try JSONEncoder().encode(legacyOverride)
        defaults.set(data, forKey: "\(TouchLayoutStore.titleKeyPrefix)415608c3")

        XCTAssertTrue(store.hasOverride(titleKey: "415608c3"))
        XCTAssertEqual(store.load(titleKey: "415608c3"), legacyOverride)

        store.removeOverride(titleKey: "415608c3")
        XCTAssertFalse(store.hasOverride(titleKey: "415608c3"))
        XCTAssertNil(defaults.data(forKey: "\(TouchLayoutStore.titleKeyPrefix)415608c3"))
    }

    // MARK: - Resetting & switching games

    func testResetOverrideFallsBackToGlobalAndTracksFutureGlobalUpdates() {
        var global = TouchLayoutProfile.preset(.minimal)
        global.opacity = 0.45
        store.save(global)

        let peggle = TouchLayoutProfile.preset(.arcadeOneHanded)
        store.save(peggle, titleKey: peggleID)
        XCTAssertEqual(store.load(titleKey: peggleID), peggle)

        let afterReset = store.resetOverride(titleKey: peggleID)
        XCTAssertFalse(store.hasOverride(titleKey: peggleID))
        XCTAssertEqual(afterReset, global)
        XCTAssertEqual(store.load(titleKey: peggleID), global)

        // Updating Global Default now automatically applies to Peggle as well.
        let updatedGlobal = TouchLayoutProfile.preset(.standardXbox)
        store.save(updatedGlobal)
        XCTAssertEqual(store.load(titleKey: peggleID), updatedGlobal)
    }

    func testSwitchingActiveGameLoadsExactPresetAndPlacements() {
        let global = TouchLayoutProfile.preset(.standardXbox)
        store.save(global)

        var peggle = TouchLayoutProfile.preset(.arcadeOneHanded)
        peggle.setPlacement(TouchControlPlacement(x: 0.78, y: 0.74), for: .leftStick)
        store.save(peggle, titleKey: peggleID)

        var forza = TouchLayoutProfile.preset(.racing)
        forza.setPlacement(TouchControlPlacement(x: 0.90, y: 0.76), for: .rightShoulders)
        store.save(forza, titleKey: forzaID)

        var bo2 = TouchLayoutProfile.preset(.standardXbox)
        bo2.gyroMode = .whileAiming
        bo2.gyroSensitivity = 1.6
        store.save(bo2, titleKey: bo2ID)

        let sequence: [(String, TouchLayoutProfile)] = [
            (peggleID, peggle),
            (halo3ID, global),
            (forzaID, forza),
            (bo2ID, bo2),
            (peggleID, peggle),
            (halo3ID, global),
        ]

        for (titleKey, expected) in sequence {
            let loaded = store.load(titleKey: titleKey)
            XCTAssertEqual(loaded, expected, "Mismatch when switching to \(titleKey)")
        }
    }

    // MARK: - Racing preset geometry

    func testRacingPresetHasOversizedTriggersSteeringStickAndNonOverlappingControls() {
        let racing = TouchLayoutProfile.preset(.racing)
        XCTAssertEqual(racing.preset, .racing)
        XCTAssertGreaterThan(racing.scale, 1.0)
        XCTAssertTrue(racing.isClusterVisible(.leftStick))
        XCTAssertTrue(racing.isClusterVisible(.leftShoulders))
        XCTAssertTrue(racing.isClusterVisible(.rightShoulders))
        XCTAssertTrue(racing.isClusterVisible(.faceButtons))
        XCTAssertFalse(racing.isClusterVisible(.dpad))
        XCTAssertFalse(racing.isClusterVisible(.rightStick))

        let geom = racing.geometry(canvasSize: canvas)
        XCTAssertEqual(Set(geom.faceButtons.map(\.label)), ["A", "B", "X", "Y"])
        XCTAssertEqual(Set(geom.allCapsules.map(\.label)), ["LT", "RT", "M360", "START"])

        // Ensure LT does not overlap Left Stick, and RT does not overlap any face button.
        let leftStickRect = CGRect(
            x: geom.leftStickCenter.x - geom.stickOuterRadius,
            y: geom.leftStickCenter.y - geom.stickOuterRadius,
            width: geom.stickOuterRadius * 2,
            height: geom.stickOuterRadius * 2
        )
        XCTAssertFalse(geom.leftTrigger.visualRect.intersects(leftStickRect))
        for button in geom.faceButtons {
            let buttonRect = CGRect(
                x: button.center.x - button.visualRadius,
                y: button.center.y - button.visualRadius,
                width: button.visualRadius * 2,
                height: button.visualRadius * 2
            )
            XCTAssertFalse(geom.rightTrigger.visualRect.intersects(buttonRect), "RT overlaps \(button.label)")
        }
    }

    // MARK: - Editor state machine

    func testEditorDefaultsToThisGameAndSavesPerGameOverrideOnly() {
        var profile = store.load(titleKey: peggleID)
        var editor = TouchLayoutEditorState(titleKey: peggleID, currentProfile: profile, store: store)

        XCTAssertEqual(editor.scope, .thisGame)
        XCTAssertFalse(editor.isUsingPerGameOverride(currentProfile: profile))

        profile.apply(preset: .arcadeOneHanded)
        XCTAssertTrue(editor.isUsingPerGameOverride(currentProfile: profile))
        editor.commit(currentProfile: profile, store: store)

        XCTAssertTrue(store.hasOverride(titleKey: peggleID))
        XCTAssertEqual(store.load(titleKey: peggleID).preset, .arcadeOneHanded)
        XCTAssertFalse(store.hasOverride(titleKey: halo3ID))
        XCTAssertEqual(store.load(titleKey: halo3ID).preset, .standardXbox)
    }

    func testEditorNoOpDoneDoesNotCreateSpuriousPerGameOverride() {
        let profile = store.load(titleKey: halo3ID)
        var editor = TouchLayoutEditorState(titleKey: halo3ID, currentProfile: profile, store: store)

        editor.commit(currentProfile: profile, store: store)

        XCTAssertFalse(store.hasOverride(titleKey: halo3ID))
        XCTAssertTrue(store.overriddenTitleKeys().isEmpty)
    }

    func testEditorResetToDefaultInThisGameClearsOverrideAndRestoresGlobal() {
        var global = TouchLayoutProfile.preset(.minimal)
        global.opacity = 0.5
        store.save(global)

        let peggle = TouchLayoutProfile.preset(.arcadeOneHanded)
        store.save(peggle, titleKey: peggleID)

        var profile = store.load(titleKey: peggleID)
        var editor = TouchLayoutEditorState(titleKey: peggleID, currentProfile: profile, store: store)
        XCTAssertTrue(editor.canResetToDefault(currentProfile: profile, store: store))

        editor.resetToDefault(currentProfile: &profile, store: store)
        XCTAssertEqual(profile, global)
        XCTAssertFalse(store.hasOverride(titleKey: peggleID))
        XCTAssertFalse(editor.canResetToDefault(currentProfile: profile, store: store))

        // Committing after reset must keep Peggle inheriting Global Default.
        editor.commit(currentProfile: profile, store: store)
        XCTAssertFalse(store.hasOverride(titleKey: peggleID))
        XCTAssertEqual(store.load(titleKey: peggleID), global)
    }

    func testEditorSwitchingScopeToGlobalEditsGlobalWithoutWipingGameOverride() {
        let peggle = TouchLayoutProfile.preset(.arcadeOneHanded)
        store.save(peggle, titleKey: peggleID)

        var profile = store.load(titleKey: peggleID)
        var editor = TouchLayoutEditorState(titleKey: peggleID, currentProfile: profile, store: store)

        // No unsaved edits yet -> switching to Global Default loads the current global layout.
        editor.selectScope(.globalDefault, currentProfile: &profile, store: store)
        XCTAssertEqual(editor.scope, .globalDefault)
        XCTAssertEqual(profile.preset, .standardXbox)

        profile.opacity = 0.42
        editor.commit(currentProfile: profile, store: store)

        // Global Default updated; Peggle retains its Arcade 1-Handed override.
        XCTAssertEqual(store.loadGlobal().opacity, 0.42, accuracy: 1e-9)
        XCTAssertEqual(store.load(titleKey: halo3ID).opacity, 0.42, accuracy: 1e-9)
        XCTAssertEqual(store.load(titleKey: peggleID), peggle)
    }

    func testEditorWithoutTitleKeyDefaultsToGlobalAndCanResetGlobal() {
        var savedGlobal = TouchLayoutProfile.preset(.minimal)
        savedGlobal.opacity = 0.8
        store.save(savedGlobal)

        var profile = store.loadGlobal()
        var editor = TouchLayoutEditorState(titleKey: nil, currentProfile: profile, store: store)
        XCTAssertEqual(editor.scope, .globalDefault)
        XCTAssertTrue(editor.canResetToDefault(currentProfile: profile, store: store))

        editor.resetToDefault(currentProfile: &profile, store: store)
        XCTAssertEqual(profile, TouchLayoutProfile.preset(.standardXbox))
        XCTAssertFalse(store.hasGlobal())

        editor.commit(currentProfile: profile, store: store)
        XCTAssertFalse(store.hasGlobal())
    }
}
