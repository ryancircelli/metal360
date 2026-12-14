// SPDX-License-Identifier: 0BSD

import Foundation

/// The canonical Xbox 360 title id: 8 upper-case hex digits (`415608C3`).
///
/// Wherever a game is named (folders, files, settings keys) the title id is the one identifier; a human-readable
/// suffix is allowed for organisation and ignored: `415608C3`, `415608c3 [Call of Duty Black Ops II]`,
/// `415608C3 - Black Ops II` and `415608C3 [Name].m360` all parse to `"415608C3"`.
public enum TitleID {
    /// The title id at the start of `text` (a name or file name), or `nil` when it does not start with one.
    public static func parse(_ text: String) -> String? {
        let trimmed = Array(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard trimmed.count >= 8, trimmed[0..<8].allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        if trimmed.count > 8, trimmed[8].isASCII, trimmed[8].isLetter || trimmed[8].isNumber { return nil }
        return String(trimmed[0..<8]).uppercased()
    }
}
