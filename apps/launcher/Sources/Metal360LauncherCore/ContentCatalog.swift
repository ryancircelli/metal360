// SPDX-License-Identifier: 0BSD

import Foundation

/// Offline catalog of Title Updates and DLC per title id (bundled `content-catalog.json`).
public struct ContentCatalog: Equatable, Sendable {
    public struct DLC: Equatable, Decodable, Sendable {
        public let id: String
        public let name: String
        public let contentIds: [String]
        public let requiresTU: Int?
        public let category: String
    }

    public struct TitleUpdate: Equatable, Decodable, Sendable {
        public let latestVersion: Int?
        public let recommendedVersion: Int?
        public let notes: String
    }

    public struct Title: Equatable, Decodable, Sendable {
        public let titleId: String
        public let name: String
        public let titleUpdate: TitleUpdate
        public let dlcs: [DLC]
    }

    private struct File: Decodable { let titles: [String: Title] }

    public let titles: [String: Title]

    public init(titles: [String: Title]) { self.titles = titles }

    public static func decode(_ data: Data) throws -> ContentCatalog {
        let file = try JSONDecoder().decode(File.self, from: data)
        return ContentCatalog(titles: Dictionary(uniqueKeysWithValues: file.titles.map { ($0.key.uppercased(), $0.value) }))
    }

    /// The catalog shipped inside the module bundle; `nil` if the resource is missing or malformed, and always
    /// `nil` in the App Store build (which ships without it), so the library starts empty.
    public static let bundled: ContentCatalog? = {
        guard AppStoreCompliance.allowsBundledCatalogAndCoverArt,
              let url = Bundle.module.url(forResource: "content-catalog", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? decode(data)
    }()

    public func audit(titleID: String, summary: M360ArchiveSummary) -> TitleContentAudit? {
        guard let title = titles[titleID.trimmingCharacters(in: .whitespaces).uppercased()] else { return nil }
        return TitleContentAudit(title: title, summary: summary)
    }
}

public enum TitleUpdateStatus: Equatable, Sendable {
    case upToDate, outdated, missing, notNeeded, unknown
}

/// Installed vs missing Title Update and DLC for one title, computed from an inspected `.m360`.
public struct TitleContentAudit: Equatable, Sendable {
    public struct InstalledDLC: Equatable, Sendable {
        public let dlc: ContentCatalog.DLC
        public let size: UInt64
    }

    public let titleName: String
    public let status: TitleUpdateStatus
    public let installedVersion: Int?
    public let latestVersion: Int?
    public let installed: [InstalledDLC]
    public let missing: [ContentCatalog.DLC]
    public let warning: String?

    public init(title: ContentCatalog.Title, summary: M360ArchiveSummary) {
        func norm(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        var installed: [InstalledDLC] = []
        var missing: [ContentCatalog.DLC] = []
        for dlc in title.dlcs {
            let ids = Set(dlc.contentIds.map { $0.uppercased() })
            if let pkg = summary.dlcs.first(where: { ids.contains($0.name.uppercased()) || norm($0.name) == norm(dlc.name) }) {
                installed.append(InstalledDLC(dlc: dlc, size: pkg.size))
            } else {
                missing.append(dlc)
            }
        }
        let label = summary.updateLabel
        let hasUpdate = label != nil
        let version = label.flatMap { Int($0.filter(\.isNumber)) }
        let target = title.titleUpdate.recommendedVersion ?? title.titleUpdate.latestVersion
        let required = installed.compactMap(\.dlc.requiresTU).max()
        var status: TitleUpdateStatus
        if title.titleUpdate.latestVersion == 0 {
            status = .notNeeded
        } else if !hasUpdate {
            status = (target != nil || required != nil) ? .missing : .unknown
        } else if let version, let target {
            status = version < target ? .outdated : .upToDate
        } else {
            status = .unknown
        }
        var warning: String?
        if let required, !hasUpdate || (version.map { $0 < required } ?? false) {
            let who = installed.first { $0.dlc.requiresTU == required }?.dlc.name ?? "Installed DLC"
            warning = "Missing TU\(required) — Required for \(who) DLC"
            if hasUpdate, status != .missing { status = .outdated }
        }
        self.titleName = title.name
        self.status = status
        self.installedVersion = version
        self.latestVersion = title.titleUpdate.latestVersion
        self.installed = installed
        self.missing = missing
        self.warning = warning
    }

    /// Badge text, e.g. `TU2 · Latest`, `TU2 installed · TU18 available`, `Missing TU2 — Required for Peggle Nights DLC`.
    public var badgeText: String {
        if let warning { return warning }
        let tu = installedVersion.map { "TU\($0)" } ?? "TU"
        switch status {
        case .upToDate: return "\(tu) · Latest"
        case .outdated: return "\(tu) installed · TU\(latestVersion ?? 0) available"
        case .missing: return latestVersion.map { "No Title Update · TU\($0) available" } ?? "No Title Update installed"
        case .notNeeded: return "No Title Update needed"
        case .unknown: return installedVersion == nil && latestVersion == nil ? "Title Update status unknown" : "\(tu) installed"
        }
    }

    public var dlcCountLine: String { "\(installed.count) of \(installed.count + missing.count) DLCs installed" }
}
