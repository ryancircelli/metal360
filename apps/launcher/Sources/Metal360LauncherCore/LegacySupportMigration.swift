// SPDX-License-Identifier: 0BSD

import Foundation

/// One-time move of old slug-named support folders and settings keys onto canonical title ids.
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

    /// Moves each legacy folder under `supportRoot` into its title-id folder. Returns one log line per move.
    @discardableResult
    public static func migrateSupportFolders(in supportRoot: URL, fileManager fm: FileManager = .default) -> [String] {
        var log: [String] = []
        for (slug, id) in titleIDBySlug.sorted(by: { $0.key < $1.key }) {
            let src = supportRoot.appendingPathComponent(slug, isDirectory: true)
            let dst = supportRoot.appendingPathComponent(id, isDirectory: true)
            guard isRealDirectory(src, fm) else { continue }
            if !fm.fileExists(atPath: dst.path) {
                if (try? fm.moveItem(at: src, to: dst)) != nil { log.append("support: renamed \(slug) -> \(id)") }
                continue
            }
            let moved = merge(src, into: dst, fm)
            if (try? fm.contentsOfDirectory(atPath: src.path))?.isEmpty == true { try? fm.removeItem(at: src) }
            log.append("support: merged \(slug) -> \(id) (\(moved) files)")
        }
        return log
    }

    private static func isRealDirectory(_ url: URL, _ fm: FileManager) -> Bool {
        guard let type = (try? fm.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType else { return false }
        return type == .typeDirectory   // a symlink reports .typeSymbolicLink and is skipped
    }

    /// Moves files missing at `dst`; never overwrites, never follows symlinks (they are left in place).
    private static func merge(_ src: URL, into dst: URL, _ fm: FileManager) -> Int {
        var moved = 0
        for name in (try? fm.contentsOfDirectory(atPath: src.path)) ?? [] {
            let s = src.appendingPathComponent(name), d = dst.appendingPathComponent(name)
            guard let type = (try? fm.attributesOfItem(atPath: s.path))?[.type] as? FileAttributeType else { continue }
            if type == .typeSymbolicLink { continue }
            if type == .typeDirectory {
                if !fm.fileExists(atPath: d.path) {
                    if (try? fm.moveItem(at: s, to: d)) != nil { moved += 1 }
                } else if isRealDirectory(d, fm) {
                    moved += merge(s, into: d, fm)
                    if (try? fm.contentsOfDirectory(atPath: s.path))?.isEmpty == true { try? fm.removeItem(at: s) }
                }
            } else if !fm.fileExists(atPath: d.path), (try? fm.moveItem(at: s, to: d)) != nil {
                moved += 1
            }
        }
        return moved
    }
}
