// SPDX-License-Identifier: 0BSD

import Foundation

/// One unlocked Xbox 360 achievement.
public struct UnlockedAchievement: Codable, Equatable, Identifiable, Sendable {
    public var id: UInt32
    public var name: String
    public var detail: String
    public var gamerscore: UInt32
    public var unlockedAt: Date

    public init(id: UInt32, name: String, detail: String, gamerscore: UInt32, unlockedAt: Date = Date()) {
        self.id = id
        self.name = name
        self.detail = detail
        self.gamerscore = gamerscore
        self.unlockedAt = unlockedAt
    }
}

/// Tracks unlocked achievements per `titleKey`, persists them as JSON, and queues HUD toasts.
/// Mutate on the main thread (it drives SwiftUI).
public final class AchievementStore: ObservableObject {
    /// Process-wide store used by the in-game HUD and the per-game sheet.
    public static let shared = AchievementStore(fileURL: AchievementStore.defaultFileURL())

    @Published public private(set) var unlocked: [String: [UnlockedAchievement]] = [:]
    /// Toast currently on screen (`nil` when idle).
    @Published public private(set) var currentToast: UnlockedAchievement?
    /// Toasts waiting behind `currentToast`.
    public private(set) var toastQueue: [UnlockedAchievement] = []

    private let fileURL: URL?

    public init(fileURL: URL?) {
        self.fileURL = fileURL
        if let fileURL, let data = try? Data(contentsOf: fileURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            unlocked = (try? decoder.decode([String: [UnlockedAchievement]].self, from: data)) ?? [:]
        }
    }

    public static func defaultFileURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Metal360", isDirectory: true)
            .appendingPathComponent("achievements.json")
    }

    public func achievements(for titleKey: String) -> [UnlockedAchievement] {
        (unlocked[titleKey] ?? []).sorted { $0.unlockedAt > $1.unlockedAt }
    }

    /// Total Gamerscore (`G`) for one game.
    public func gamerscore(for titleKey: String) -> UInt32 {
        (unlocked[titleKey] ?? []).reduce(0) { $0 &+ $1.gamerscore }
    }

    /// Records a live unlock and queues a toast. Returns `false` (and stays silent) for a duplicate.
    @discardableResult
    public func recordUnlock(titleKey: String, _ achievement: UnlockedAchievement) -> Bool {
        guard insert(titleKey: titleKey, achievement) else { return false }
        toastQueue.append(achievement)
        if currentToast == nil { advanceToast() }
        save()
        return true
    }

    /// Shows the next queued toast, or clears the current one when the queue is empty.
    public func advanceToast() {
        currentToast = toastQueue.isEmpty ? nil : toastQueue.removeFirst()
    }

    /// The engine's per-title file: `<user_data_root>/achievements/<TITLE_ID>.json` (8 upper-case hex digits).
    public static func engineFileURL(supportDirectory: URL, titleKey: String) -> URL {
        supportDirectory.appendingPathComponent("achievements", isDirectory: true)
            .appendingPathComponent("\(titleKey.uppercased()).json")
    }

    /// Merges the engine's achievements file without toasting. Schema (version 1):
    /// `{"schema_version":1,"title_id":"58410889","achievements":[{"id","title_id","label","description","gamerscore",
    /// "unlocked_at_utc","unlocked_at_filetime","is_secret"}]}`. Every listed entry is unlocked, so `is_secret` is not used.
    @discardableResult
    public func importEngineFile(titleKey: String, at url: URL) -> Int {
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["achievements"] as? [[String: Any]]
        else { return 0 }
        let iso = ISO8601DateFormatter()
        var added = 0
        for row in rows {
            guard let id = (row["id"] as? NSNumber)?.uint32Value, id != 0 else { continue }
            let stamp = (row["unlocked_at_filetime"] as? NSNumber).map { Self.date(fromFiletime: $0.uint64Value) }
                ?? (row["unlocked_at_utc"] as? String).flatMap { iso.date(from: $0) }
                ?? Date()
            let item = UnlockedAchievement(
                id: id,
                name: row["label"] as? String ?? "Achievement \(id)",
                detail: row["description"] as? String ?? "",
                gamerscore: (row["gamerscore"] as? NSNumber)?.uint32Value ?? 0,
                unlockedAt: stamp)
            if insert(titleKey: titleKey, item) { added += 1 }
        }
        if added > 0 { save() }
        return added
    }

    /// Windows FILETIME (100 ns ticks since 1601-01-01 UTC) to `Date`.
    static func date(fromFiletime ticks: UInt64) -> Date {
        Date(timeIntervalSince1970: Double(ticks) / 10_000_000 - 11_644_473_600)
    }

    private func insert(titleKey: String, _ achievement: UnlockedAchievement) -> Bool {
        var list = unlocked[titleKey] ?? []
        guard !list.contains(where: { $0.id == achievement.id }) else { return false }
        list.append(achievement)
        unlocked[titleKey] = list
        return true
    }

    private func save() {
        guard let fileURL else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(unlocked) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}
