// SPDX-License-Identifier: 0BSD

import Foundation

/// Single-game ("standalone") app mode, produced by `pack_ios_game_ipa.py --standalone`.
///
/// A standalone app carries `Metal360StandaloneTitleID` in its Info.plist. It shows only that title, starts
/// straight into the game when its `.m360` is available, and otherwise offers a single-game Home screen.
/// The multi-game launcher has no such key and is unaffected.
public enum StandaloneMode {
    public static let infoDictionaryKey = "Metal360StandaloneTitleID"

    /// The standalone title id of `bundle` (canonical via `TitleID.parse`), or `nil` for the multi-game launcher.
    public static func titleID(bundle: Bundle = .main) -> String? {
        titleID(rawValue: bundle.object(forInfoDictionaryKey: infoDictionaryKey) as? String)
    }

    public static func titleID(rawValue: String?) -> String? {
        rawValue.flatMap { TitleID.parse($0) }
    }

    /// Auto-launch straight into the game once per process: only when the title's `.m360` is ready and the
    /// player has not already been in (or returned from) the game, so "back to menu" stays on the Home screen.
    public static func shouldAutoLaunch(
        standaloneTitleID: String?,
        game: GameEntry?,
        alreadyAutoLaunched: Bool,
        hostPresented: Bool
    ) -> Bool {
        guard let standaloneTitleID, let game, !alreadyAutoLaunched, !hostPresented else { return false }
        return game.titleId?.uppercased() == standaloneTitleID && game.source.isReadyToLaunch
    }
}
