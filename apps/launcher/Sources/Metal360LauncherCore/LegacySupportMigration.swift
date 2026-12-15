// SPDX-License-Identifier: 0BSD

import Foundation

/// Maps old slug-named settings keys onto canonical title ids.
public enum LegacySupportMigration {
    public static let titleIDBySlug: [String: String] = {
        let groups: [(String, [String])] = [
            ("415608C3", ["bo2-360-nx", "bo2", "bo2-plain", "bo2mp"]),
            ("454107D9", ["nfsmw-360", "nfsmw"]),
            ("4D5307E6", ["halo3-360", "halo3"]),
            ("4D5309C9", ["fh1-360", "fh1"]),
            ("41560855", ["bo1-360", "bo1", "bo1mp"]),
            ("4D5307D5", ["gears-360", "gears"]),
            ("425307D5", ["fallout3-360", "fallout3"]),
            ("454108CE", ["me2-360", "me2"]),
            ("555307D4", ["ac1-360", "ac1"]),
            ("45410903", ["nfshp-360", "nfshp"]),
            ("45410961", ["nfsmw2012-360", "nfsmw2012"]),
        ]
        return Dictionary(uniqueKeysWithValues: groups.flatMap { id, slugs in slugs.map { ($0, id) } })
    }()

    /// Re-keys slug entries to title ids; an existing canonical entry always wins.
    public static func normalizeKeys<V>(_ dict: [String: V]) -> [String: V] {
        var out = dict.filter { titleIDBySlug[$0.key] == nil }
        for (key, value) in dict {
            if let id = titleIDBySlug[key], out[id] == nil, dict[id] == nil { out[id] = value }
        }
        return out
    }
}
