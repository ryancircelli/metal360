// SPDX-License-Identifier: 0BSD

import CryptoKit
import Foundation

// MARK: - Schema Types

/// Functional category shown in the launcher's Per-Game Patches sheet.
public enum GamePatchCategory: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case framerate = "framerate"
    case visuals = "visuals"
    case qol = "qol"
    case audio = "audio"

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .framerate: return "Framerate"
        case .visuals: return "Visuals"
        case .qol: return "Quality of Life"
        case .audio: return "Audio"
        }
    }

    public var systemImage: String {
        switch self {
        case .framerate: return "gauge.with.needle"
        case .visuals: return "eye.fill"
        case .qol: return "sparkles"
        case .audio: return "speaker.wave.2.fill"
        }
    }
}

/// Typed big-endian / raw-byte payload written to guest virtual memory when a patch is active.
public enum GamePatchWriteValue: Equatable, Hashable, Codable, Sendable {
    case be8(UInt8)
    case be16(UInt16)
    case be32(UInt32)
    case be64(UInt64)
    case f32(Float)
    case f64(Double)
    case bytes([UInt8])

    /// TOML sub-table name under `[[patch.<tableKey>]]`.
    public var tableKey: String {
        switch self {
        case .be8: return "be8"
        case .be16: return "be16"
        case .be32: return "be32"
        case .be64: return "be64"
        case .f32: return "f32"
        case .f64: return "f64"
        case .bytes: return "bytes"
        }
    }

    /// Number of bytes written in guest virtual memory.
    public var byteWidth: Int {
        switch self {
        case .be8: return 1
        case .be16: return 2
        case .be32: return 4
        case .be64: return 8
        case .f32: return 4
        case .f64: return 8
        case .bytes(let raw): return raw.count
        }
    }

    /// Formatted TOML `value` literal for deterministic serialization.
    public var tomlLiteral: String {
        switch self {
        case .be8(let v):
            return String(format: "0x%02X", v)
        case .be16(let v):
            return String(format: "0x%04X", v)
        case .be32(let v):
            return String(format: "0x%08X", v)
        case .be64(let v):
            return String(format: "0x%016llX", v)
        case .f32(let v):
            return Self.formatFloat(Double(v))
        case .f64(let v):
            return Self.formatFloat(v)
        case .bytes(let raw):
            let hex = raw.map { String(format: "%02X", $0) }.joined()
            return "\"\(hex)\""
        }
    }

    private static func formatFloat(_ value: Double) -> String {
        let formatted = String(value)
        if formatted.contains(".") || formatted.contains("e") || formatted.contains("E") {
            return formatted
        }
        return "\(formatted).0"
    }
}

/// Valid guest virtual address ranges for declarative XEX / module patches.
public enum GamePatchAddressBounds {
    /// Standard Xbox 360 main XEX executable virtual address range.
    public static let mainExecutableRange: ClosedRange<UInt32> = 0x8200_0000...0x8FFF_FFFF
    /// Standard Xbox 360 auxiliary loadable XEX module / DLL range.
    public static let moduleRange: ClosedRange<UInt32> = 0x9000_0000...0x9FFF_FFFF

    /// Returns `true` when `[address, address + byteWidth - 1]` fits completely inside either the main
    /// executable range or the auxiliary module range without wrapping or straddling regions.
    public static func isValid(address: UInt32, byteWidth: Int) -> Bool {
        guard byteWidth > 0 else { return false }
        let start = UInt64(address)
        let end = start + UInt64(byteWidth) - 1
        guard end <= UInt64(UInt32.max) else { return false }
        let end32 = UInt32(end)
        let inMain = mainExecutableRange.contains(address) && mainExecutableRange.contains(end32)
        let inModule = moduleRange.contains(address) && moduleRange.contains(end32)
        return inMain || inModule
    }
}

/// One validated guest-memory write operation inside a `[[patch]]`.
public struct GamePatchWrite: Equatable, Hashable, Codable, Sendable {
    public let address: UInt32
    public let value: GamePatchWriteValue

    public init(address: UInt32, value: GamePatchWriteValue) {
        self.address = address
        self.value = value
    }
}

/// One toggleable patch entry defined by a `[[patch]]` table.
public struct GamePatchEntry: Identifiable, Equatable, Hashable, Codable, Sendable {
    public var id: String { name }
    public let name: String
    public let author: String
    public let category: GamePatchCategory
    public let description: String
    public let defaultEnabled: Bool
    public let writes: [GamePatchWrite]

    public init(
        name: String,
        author: String = "Community",
        category: GamePatchCategory = .qol,
        description: String = "",
        defaultEnabled: Bool = false,
        writes: [GamePatchWrite]
    ) {
        self.name = name
        self.author = author
        self.category = category
        self.description = description
        self.defaultEnabled = defaultEnabled
        self.writes = writes
    }
}

/// A fully validated clean-room `.patch.toml` document bound to one canonical `title_id` and `xex_sha256`.
public struct GamePatchDocument: Equatable, Hashable, Codable, Sendable {
    public let titleName: String
    /// Canonical 8-character uppercase hex title identifier (for example `"454107D9"`).
    public let titleID: String
    /// Canonical 64-character lowercase hex SHA-256 digest of the target XEX binary.
    public let xexSha256: String
    public let patches: [GamePatchEntry]
    public let sourceFileName: String?

    public init(
        titleName: String,
        titleID: String,
        xexSha256: String,
        patches: [GamePatchEntry],
        sourceFileName: String? = nil
    ) {
        self.titleName = titleName
        self.titleID = titleID
        self.xexSha256 = xexSha256
        self.patches = patches
        self.sourceFileName = sourceFileName
    }

    /// Parses and strictly validates a `.patch.toml` document.
    public static func parse(toml: String, sourceFileName: String? = nil) throws -> GamePatchDocument {
        try GamePatchTOMLParser.parse(toml: toml, sourceFileName: sourceFileName)
    }

    /// Parses and strictly validates a `.patch.toml` file from disk.
    public static func parse(contentsOf url: URL) throws -> GamePatchDocument {
        let text = try String(contentsOf: url, encoding: .utf8)
        return try parse(toml: text, sourceFileName: url.lastPathComponent)
    }

    /// Serializes this document to canonical `.patch.toml` text.
    /// When `overrideEnabled` is provided, every emitted `[[patch]]` writes `is_enabled = <overrideEnabled>`.
    public func serializedTOML(overrideEnabled: Bool? = nil) -> String {
        var lines: [String] = [
            "title_name = \(GamePatchTOMLParser.quoteString(titleName))",
            "title_id = \(GamePatchTOMLParser.quoteString(titleID))",
            "xex_sha256 = \(GamePatchTOMLParser.quoteString(xexSha256))",
        ]

        for patch in patches {
            lines.append("")
            lines.append("[[patch]]")
            lines.append("name = \(GamePatchTOMLParser.quoteString(patch.name))")
            lines.append("author = \(GamePatchTOMLParser.quoteString(patch.author))")
            lines.append("category = \(GamePatchTOMLParser.quoteString(patch.category.rawValue))")
            lines.append("description = \(GamePatchTOMLParser.quoteString(patch.description))")
            let enabledFlag = overrideEnabled ?? patch.defaultEnabled
            lines.append("is_enabled = \(enabledFlag ? "true" : "false")")

            for write in patch.writes {
                lines.append("")
                lines.append("[[patch.\(write.value.tableKey)]]")
                lines.append(String(format: "address = 0x%08X", write.address))
                lines.append("value = \(write.value.tomlLiteral)")
            }
        }

        return lines.joined(separator: "\n") + "\n"
    }
}

// MARK: - Errors

/// Detailed parse and validation errors returned for malformed `.patch.toml` files.
public enum GamePatchParseError: Error, Equatable, LocalizedError, Sendable {
    case invalidSyntax(line: Int, detail: String)
    case missingRequiredField(field: String, context: String)
    case invalidTitleID(String, line: Int?)
    case invalidXexSha256(String, line: Int?)
    case invalidCategory(String, line: Int)
    case invalidAddress(String, line: Int)
    case addressOutOfBounds(address: UInt32, byteWidth: Int, line: Int)
    case invalidValue(type: String, raw: String, line: Int)
    case duplicatePatchName(String, line: Int)
    case duplicateKey(key: String, line: Int)
    case unsupportedTable(String, line: Int)
    case writeBeforePatch(table: String, line: Int)
    case emptyPatch(name: String)
    case noPatchesDefined

    public var errorDescription: String? {
        switch self {
        case .invalidSyntax(let line, let detail):
            return "Line \(line): \(detail)"
        case .missingRequiredField(let field, let context):
            return "Missing required field '\(field)' in \(context)."
        case .invalidTitleID(let raw, let line):
            let prefix = line.map { "Line \($0): " } ?? ""
            return "\(prefix)Invalid title_id '\(raw)'. Expected exactly 8 hexadecimal characters (e.g. \"454107D9\")."
        case .invalidXexSha256(let raw, let line):
            let prefix = line.map { "Line \($0): " } ?? ""
            return "\(prefix)Invalid xex_sha256 '\(raw)'. Expected exactly 64 hexadecimal characters."
        case .invalidCategory(let raw, let line):
            return "Line \(line): Invalid patch category '\(raw)'. Allowed values: framerate, visuals, qol, audio."
        case .invalidAddress(let raw, let line):
            return "Line \(line): Invalid guest address '\(raw)'. Expected a 32-bit unsigned integer (e.g. 0x82001234)."
        case .addressOutOfBounds(let address, let byteWidth, let line):
            return String(
                format: "Line %d: Guest address 0x%08X (%d byte(s)) is outside valid executable/module ranges (0x82000000..0x8FFFFFFF or 0x90000000..0x9FFFFFFF).",
                line,
                address,
                byteWidth
            )
        case .invalidValue(let type, let raw, let line):
            return "Line \(line): Invalid \(type) value '\(raw)'."
        case .duplicatePatchName(let name, let line):
            return "Line \(line): Duplicate patch name '\(name)' in the same patch document."
        case .duplicateKey(let key, let line):
            return "Line \(line): Duplicate key '\(key)' in the same table."
        case .unsupportedTable(let table, let line):
            return "Line \(line): Unsupported table header '\(table)'."
        case .writeBeforePatch(let table, let line):
            return "Line \(line): Write table '[[\(table)]]' cannot appear before a [[patch]] declaration."
        case .emptyPatch(let name):
            return "Patch '\(name)' defines no memory write entries."
        case .noPatchesDefined:
            return "Patch document must define at least one [[patch]] entry."
        }
    }
}

/// Errors raised during patch import, removal, or active-patches export.
public enum GamePatchStoreError: Error, Equatable, LocalizedError, Sendable {
    case titleIDMismatch(expected: String, actual: String)
    case unreadableFile(String)
    case invalidFileName(String)

    public var errorDescription: String? {
        switch self {
        case .titleIDMismatch(let expected, let actual):
            return "Patch file targets Title ID \(actual), which does not match this game (\(expected))."
        case .unreadableFile(let detail):
            return "Could not read patch file: \(detail)"
        case .invalidFileName(let name):
            return "Invalid patch file name '\(name)'."
        }
    }
}

// MARK: - Hash Verification & UI Models

/// Verification status comparing a patch document's `xex_sha256` against the installed title's XEX hash.
public enum GamePatchHashStatus: Equatable, Hashable, Sendable {
    /// Installed title's XEX SHA-256 is known and matches the patch document.
    case matched
    /// Installed title's XEX SHA-256 is known and differs from the patch document (wrong Title Update or region).
    case mismatch(expected: String, patchHash: String)
    /// Installed title's XEX SHA-256 has not been provided or verified yet.
    case unverified

    public var isMatched: Bool {
        if case .matched = self { return true }
        return false
    }

    public var isMismatch: Bool {
        if case .mismatch = self { return true }
        return false
    }
}

/// A patch entry resolved with its document metadata, hash verification status, and enabled toggle state.
public struct GamePatchItem: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let titleID: String
    public let titleName: String
    public let xexSha256: String
    public let sourceFileName: String
    public let patch: GamePatchEntry
    public let hashStatus: GamePatchHashStatus
    public let isEnabled: Bool

    public init(
        titleID: String,
        titleName: String,
        xexSha256: String,
        sourceFileName: String,
        patch: GamePatchEntry,
        hashStatus: GamePatchHashStatus,
        isEnabled: Bool
    ) {
        self.id = "\(xexSha256)|\(sourceFileName)|\(patch.name)"
        self.titleID = titleID
        self.titleName = titleName
        self.xexSha256 = xexSha256
        self.sourceFileName = sourceFileName
        self.patch = patch
        self.hashStatus = hashStatus
        self.isEnabled = isEnabled
    }

    /// Only patches whose `xex_sha256` matches the running title are applied at launch.
    public var canApplyAtLaunch: Bool { hashStatus.isMatched }
}

/// Records a malformed `.patch.toml` file discovered during directory scanning so UI can report it cleanly.
public struct GamePatchLoadIssue: Identifiable, Equatable, Sendable {
    public var id: String { fileURL.path }
    public let fileURL: URL
    public let message: String

    public init(fileURL: URL, message: String) {
        self.fileURL = fileURL
        self.message = message
    }
}

// MARK: - Validation Helpers

public enum GamePatchValidator {
    /// Validates and canonicalizes an 8-character Xbox 360 Title ID (uppercase hex).
    public static func canonicalTitleID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 8, trimmed.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            return nil
        }
        return trimmed.uppercased()
    }

    /// Validates and canonicalizes a 64-character SHA-256 hex digest (lowercase hex).
    public static func canonicalSha256(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 64, trimmed.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            return nil
        }
        return trimmed.lowercased()
    }

    /// Normalizes a launcher `titleKey` to the folder name used under `<Support>/Patches/<TITLE_ID>/`.
    public static func canonicalTitleFolder(for titleKey: String) -> String {
        if let parsed = TitleID.parse(titleKey) {
            return parsed
        }
        return titleKey.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }
}

// MARK: - Clean-Room TOML Parser

/// Zero-dependency clean-room parser for the Metal360 `.patch.toml` declarative schema.
public enum GamePatchTOMLParser {
    private enum Section {
        case root
        case patch
        case write(WriteKind)
    }

    private enum WriteKind: String {
        case be8, be16, be32, be64, f32, f64, bytes

        var tableName: String { "patch.\(rawValue)" }
    }

    private struct DraftWrite {
        let kind: WriteKind
        let startLine: Int
        var address: UInt32?
        var addressLine: Int?
        var value: GamePatchWriteValue?
        var seenKeys: Set<String> = []
    }

    private struct DraftPatch {
        let startLine: Int
        var name: String?
        var nameLine: Int?
        var author: String = "Community"
        var category: GamePatchCategory = .qol
        var description: String = ""
        var defaultEnabled: Bool = false
        var writes: [GamePatchWrite] = []
        var seenKeys: Set<String> = []
    }

    public static func parse(toml: String, sourceFileName: String? = nil) throws -> GamePatchDocument {
        var text = toml
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        let rawLines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)

        var section: Section = .root
        var rootSeenKeys: Set<String> = []
        var titleName: String?
        var titleID: String?
        var xexSha256: String?

        var completedPatches: [GamePatchEntry] = []
        var seenPatchNames: Set<String> = []
        var currentPatch: DraftPatch?
        var currentWrite: DraftWrite?

        func finalizeCurrentWrite() throws {
            guard let draft = currentWrite else { return }
            guard let address = draft.address, let addressLine = draft.addressLine else {
                throw GamePatchParseError.missingRequiredField(
                    field: "address",
                    context: "[[\(draft.kind.tableName)]] at line \(draft.startLine)"
                )
            }
            guard let value = draft.value else {
                throw GamePatchParseError.missingRequiredField(
                    field: "value",
                    context: "[[\(draft.kind.tableName)]] at line \(draft.startLine)"
                )
            }
            guard GamePatchAddressBounds.isValid(address: address, byteWidth: value.byteWidth) else {
                throw GamePatchParseError.addressOutOfBounds(
                    address: address,
                    byteWidth: value.byteWidth,
                    line: addressLine
                )
            }
            currentPatch?.writes.append(GamePatchWrite(address: address, value: value))
            currentWrite = nil
        }

        func finalizeCurrentPatch() throws {
            try finalizeCurrentWrite()
            guard let draft = currentPatch else { return }
            guard let rawName = draft.name?.trimmingCharacters(in: .whitespacesAndNewlines), !rawName.isEmpty else {
                throw GamePatchParseError.missingRequiredField(
                    field: "name",
                    context: "[[patch]] at line \(draft.startLine)"
                )
            }
            if !seenPatchNames.insert(rawName).inserted {
                throw GamePatchParseError.duplicatePatchName(rawName, line: draft.nameLine ?? draft.startLine)
            }
            guard !draft.writes.isEmpty else {
                throw GamePatchParseError.emptyPatch(name: rawName)
            }
            completedPatches.append(
                GamePatchEntry(
                    name: rawName,
                    author: draft.author,
                    category: draft.category,
                    description: draft.description,
                    defaultEnabled: draft.defaultEnabled,
                    writes: draft.writes
                )
            )
            currentPatch = nil
        }

        for (index, rawSlice) in rawLines.enumerated() {
            let lineNumber = index + 1
            let cleaned = try stripComment(String(rawSlice), line: lineNumber)
                .trimmingCharacters(in: .whitespaces)
            if cleaned.isEmpty { continue }

            // Table / Array-of-tables headers
            if cleaned.hasPrefix("[") {
                guard cleaned.hasPrefix("[[") && cleaned.hasSuffix("]]") else {
                    throw GamePatchParseError.unsupportedTable(cleaned, line: lineNumber)
                }
                let inner = String(cleaned.dropFirst(2).dropLast(2))
                    .trimmingCharacters(in: .whitespaces)
                let normalizedHeader = inner
                    .split(separator: ".")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .joined(separator: ".")

                if normalizedHeader == "patch" {
                    try finalizeCurrentPatch()
                    currentPatch = DraftPatch(startLine: lineNumber)
                    section = .patch
                } else if normalizedHeader.hasPrefix("patch.") {
                    let suffix = String(normalizedHeader.dropFirst("patch.".count))
                    guard let kind = WriteKind(rawValue: suffix) else {
                        throw GamePatchParseError.unsupportedTable(cleaned, line: lineNumber)
                    }
                    guard currentPatch != nil else {
                        throw GamePatchParseError.writeBeforePatch(table: normalizedHeader, line: lineNumber)
                    }
                    try finalizeCurrentWrite()
                    currentWrite = DraftWrite(kind: kind, startLine: lineNumber)
                    section = .write(kind)
                } else {
                    throw GamePatchParseError.unsupportedTable(cleaned, line: lineNumber)
                }
                continue
            }

            // Key = Value assignment
            guard let eqIndex = cleaned.firstIndex(of: "=") else {
                throw GamePatchParseError.invalidSyntax(
                    line: lineNumber,
                    detail: "Expected 'key = value' assignment."
                )
            }
            let key = cleaned[..<eqIndex].trimmingCharacters(in: .whitespaces)
            let rawValue = cleaned[cleaned.index(after: eqIndex)...].trimmingCharacters(in: .whitespaces)

            guard !key.isEmpty, isValidBareKey(key) else {
                throw GamePatchParseError.invalidSyntax(
                    line: lineNumber,
                    detail: "Invalid key '\(key)'."
                )
            }
            guard !rawValue.isEmpty else {
                throw GamePatchParseError.invalidSyntax(
                    line: lineNumber,
                    detail: "Missing value for key '\(key)'."
                )
            }

            switch section {
            case .root:
                guard rootSeenKeys.insert(key).inserted else {
                    throw GamePatchParseError.duplicateKey(key: key, line: lineNumber)
                }
                switch key {
                case "title_name":
                    let parsed = try parseString(rawValue, line: lineNumber)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !parsed.isEmpty else {
                        throw GamePatchParseError.invalidSyntax(
                            line: lineNumber,
                            detail: "title_name must not be empty."
                        )
                    }
                    titleName = parsed
                case "title_id":
                    let parsed = try parseString(rawValue, line: lineNumber)
                    guard let canonical = GamePatchValidator.canonicalTitleID(parsed) else {
                        throw GamePatchParseError.invalidTitleID(parsed, line: lineNumber)
                    }
                    titleID = canonical
                case "xex_sha256":
                    let parsed = try parseString(rawValue, line: lineNumber)
                    guard let canonical = GamePatchValidator.canonicalSha256(parsed) else {
                        throw GamePatchParseError.invalidXexSha256(parsed, line: lineNumber)
                    }
                    xexSha256 = canonical
                default:
                    throw GamePatchParseError.invalidSyntax(
                        line: lineNumber,
                        detail: "Unknown root key '\(key)'."
                    )
                }

            case .patch:
                guard var draft = currentPatch else { continue }
                guard draft.seenKeys.insert(key).inserted else {
                    throw GamePatchParseError.duplicateKey(key: key, line: lineNumber)
                }
                switch key {
                case "name":
                    draft.name = try parseString(rawValue, line: lineNumber)
                    draft.nameLine = lineNumber
                case "author":
                    draft.author = try parseString(rawValue, line: lineNumber)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                case "category":
                    let rawCat = try parseString(rawValue, line: lineNumber)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                    guard let cat = GamePatchCategory(rawValue: rawCat) else {
                        throw GamePatchParseError.invalidCategory(rawCat, line: lineNumber)
                    }
                    draft.category = cat
                case "description":
                    draft.description = try parseString(rawValue, line: lineNumber)
                case "is_enabled":
                    draft.defaultEnabled = try parseBool(rawValue, line: lineNumber)
                default:
                    throw GamePatchParseError.invalidSyntax(
                        line: lineNumber,
                        detail: "Unknown [[patch]] key '\(key)'."
                    )
                }
                currentPatch = draft

            case .write(let kind):
                guard var draft = currentWrite else { continue }
                guard draft.seenKeys.insert(key).inserted else {
                    throw GamePatchParseError.duplicateKey(key: key, line: lineNumber)
                }
                switch key {
                case "address":
                    guard let parsed = parseUnsignedInteger(rawValue, max: UInt64(UInt32.max)) else {
                        throw GamePatchParseError.invalidAddress(rawValue, line: lineNumber)
                    }
                    draft.address = UInt32(parsed)
                    draft.addressLine = lineNumber
                case "value":
                    draft.value = try parseWriteValue(kind: kind, raw: rawValue, line: lineNumber)
                default:
                    throw GamePatchParseError.invalidSyntax(
                        line: lineNumber,
                        detail: "Unknown [[\(kind.tableName)]] key '\(key)'."
                    )
                }
                currentWrite = draft
            }
        }

        try finalizeCurrentPatch()

        guard let resolvedTitleName = titleName else {
            throw GamePatchParseError.missingRequiredField(field: "title_name", context: "root header")
        }
        guard let resolvedTitleID = titleID else {
            throw GamePatchParseError.missingRequiredField(field: "title_id", context: "root header")
        }
        guard let resolvedSha256 = xexSha256 else {
            throw GamePatchParseError.missingRequiredField(field: "xex_sha256", context: "root header")
        }
        guard !completedPatches.isEmpty else {
            throw GamePatchParseError.noPatchesDefined
        }

        return GamePatchDocument(
            titleName: resolvedTitleName,
            titleID: resolvedTitleID,
            xexSha256: resolvedSha256,
            patches: completedPatches,
            sourceFileName: sourceFileName
        )
    }

    // MARK: Primitives

    static func quoteString(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04X", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
        return out
    }

    private static func isValidBareKey(_ key: String) -> Bool {
        key.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x41 && scalar.value <= 0x5A) // A-Z
                || (scalar.value >= 0x61 && scalar.value <= 0x7A) // a-z
                || (scalar.value >= 0x30 && scalar.value <= 0x39) // 0-9
                || scalar == "_"
                || scalar == "-"
        }
    }

    /// Strips `#` comments outside quoted strings and detects unterminated quotes.
    private static func stripComment(_ line: String, line lineNumber: Int) throws -> String {
        var inDoubleQuotes = false
        var inSingleQuotes = false
        var escaped = false
        var out = ""

        for ch in line {
            if inDoubleQuotes {
                out.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inDoubleQuotes = false
                }
            } else if inSingleQuotes {
                out.append(ch)
                if ch == "'" {
                    inSingleQuotes = false
                }
            } else {
                if ch == "#" {
                    break
                } else if ch == "\"" {
                    inDoubleQuotes = true
                    out.append(ch)
                } else if ch == "'" {
                    inSingleQuotes = true
                    out.append(ch)
                } else {
                    out.append(ch)
                }
            }
        }

        if inDoubleQuotes || inSingleQuotes {
            throw GamePatchParseError.invalidSyntax(line: lineNumber, detail: "Unterminated string literal.")
        }
        return out
    }

    private static func parseString(_ raw: String, line: Int) throws -> String {
        if raw.hasPrefix("'") && raw.hasSuffix("'") && raw.count >= 2 {
            return String(raw.dropFirst().dropLast())
        }
        guard raw.hasPrefix("\"") && raw.hasSuffix("\"") && raw.count >= 2 else {
            throw GamePatchParseError.invalidSyntax(line: line, detail: "Expected quoted string value, got '\(raw)'.")
        }
        let body = raw.dropFirst().dropLast()
        var result = ""
        var i = body.startIndex
        while i < body.endIndex {
            let ch = body[i]
            if ch == "\\" {
                let next = body.index(after: i)
                guard next < body.endIndex else {
                    throw GamePatchParseError.invalidSyntax(line: line, detail: "Trailing escape in string literal.")
                }
                let esc = body[next]
                switch esc {
                case "\"": result.append("\"")
                case "\\": result.append("\\")
                case "n": result.append("\n")
                case "r": result.append("\r")
                case "t": result.append("\t")
                case "b": result.append("\u{0008}")
                case "f": result.append("\u{000C}")
                case "u", "U":
                    let hexLen = esc == "u" ? 4 : 8
                    let startHex = body.index(after: next)
                    guard let endHex = body.index(startHex, offsetBy: hexLen, limitedBy: body.endIndex),
                          let codePoint = UInt32(body[startHex..<endHex], radix: 16),
                          let scalar = UnicodeScalar(codePoint)
                    else {
                        throw GamePatchParseError.invalidSyntax(
                            line: line,
                            detail: "Invalid Unicode escape sequence in string literal."
                        )
                    }
                    result.unicodeScalars.append(scalar)
                    i = endHex
                    continue
                default:
                    throw GamePatchParseError.invalidSyntax(
                        line: line,
                        detail: "Unsupported escape sequence '\\\(esc)'."
                    )
                }
                i = body.index(after: next)
            } else {
                result.append(ch)
                i = body.index(after: i)
            }
        }
        return result
    }

    private static func parseBool(_ raw: String, line: Int) throws -> Bool {
        switch raw {
        case "true": return true
        case "false": return false
        default:
            throw GamePatchParseError.invalidValue(type: "boolean", raw: raw, line: line)
        }
    }

    private static func parseUnsignedInteger(_ raw: String, max: UInt64) -> UInt64? {
        guard !raw.isEmpty else { return nil }
        var body = raw
        if body.hasPrefix("+") {
            body.removeFirst()
        }
        guard !body.isEmpty, !body.hasPrefix("-") else { return nil }

        let radix: Int
        let digitsRaw: String
        if body.hasPrefix("0x") || body.hasPrefix("0X") {
            radix = 16
            digitsRaw = String(body.dropFirst(2))
        } else if body.hasPrefix("0o") || body.hasPrefix("0O") {
            radix = 8
            digitsRaw = String(body.dropFirst(2))
        } else if body.hasPrefix("0b") || body.hasPrefix("0B") {
            radix = 2
            digitsRaw = String(body.dropFirst(2))
        } else {
            radix = 10
            digitsRaw = body
        }

        guard !digitsRaw.isEmpty,
              !digitsRaw.hasPrefix("_"),
              !digitsRaw.hasSuffix("_"),
              !digitsRaw.contains("__")
        else { return nil }

        let cleaned = digitsRaw.replacingOccurrences(of: "_", with: "")
        guard let value = UInt64(cleaned, radix: radix), value <= max else {
            return nil
        }
        return value
    }

    private static func parseFloat(_ raw: String) -> Double? {
        guard !raw.isEmpty,
              !raw.hasPrefix("_"),
              !raw.hasSuffix("_"),
              !raw.contains("__")
        else { return nil }
        let lower = raw.lowercased()
        if lower == "nan" || lower == "+nan" || lower == "-nan" || lower == "inf" || lower == "+inf" || lower == "-inf" {
            return nil
        }
        let cleaned = raw.replacingOccurrences(of: "_", with: "")
        guard let value = Double(cleaned), value.isFinite else { return nil }
        return value
    }

    private static func parseHexBytes(_ rawHex: String) -> [UInt8]? {
        let stripped = rawHex
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\t", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
        guard !stripped.isEmpty, stripped.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(stripped.count / 2)
        var i = stripped.startIndex
        while i < stripped.endIndex {
            let next = stripped.index(i, offsetBy: 2)
            let pair = stripped[i..<next]
            guard pair.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                  let byte = UInt8(pair, radix: 16)
            else {
                return nil
            }
            bytes.append(byte)
            i = next
        }
        return bytes
    }

    private static func parseWriteValue(kind: WriteKind, raw: String, line: Int) throws -> GamePatchWriteValue {
        switch kind {
        case .be8:
            guard let v = parseUnsignedInteger(raw, max: UInt64(UInt8.max)) else {
                throw GamePatchParseError.invalidValue(type: "be8", raw: raw, line: line)
            }
            return .be8(UInt8(v))
        case .be16:
            guard let v = parseUnsignedInteger(raw, max: UInt64(UInt16.max)) else {
                throw GamePatchParseError.invalidValue(type: "be16", raw: raw, line: line)
            }
            return .be16(UInt16(v))
        case .be32:
            guard let v = parseUnsignedInteger(raw, max: UInt64(UInt32.max)) else {
                throw GamePatchParseError.invalidValue(type: "be32", raw: raw, line: line)
            }
            return .be32(UInt32(v))
        case .be64:
            guard let v = parseUnsignedInteger(raw, max: UInt64.max) else {
                throw GamePatchParseError.invalidValue(type: "be64", raw: raw, line: line)
            }
            return .be64(v)
        case .f32:
            guard let v = parseFloat(raw) else {
                throw GamePatchParseError.invalidValue(type: "f32", raw: raw, line: line)
            }
            let f = Float(v)
            guard f.isFinite else {
                throw GamePatchParseError.invalidValue(type: "f32", raw: raw, line: line)
            }
            return .f32(f)
        case .f64:
            guard let v = parseFloat(raw) else {
                throw GamePatchParseError.invalidValue(type: "f64", raw: raw, line: line)
            }
            return .f64(v)
        case .bytes:
            let str = try parseString(raw, line: line)
            guard let parsedBytes = parseHexBytes(str) else {
                throw GamePatchParseError.invalidValue(type: "bytes", raw: raw, line: line)
            }
            return .bytes(parsedBytes)
        }
    }
}

// MARK: - Store

/// Per-game SHA-256-verified declarative TOML patch store and active-patches exporter.
public final class GamePatchStore: ObservableObject {
    public static let shared = GamePatchStore()

    public static let environmentKey = "REX_PATCHES_FILE"
    public static let patchesFolderName = "Patches"
    public static let patchFileSuffix = ".patch.toml"
    private static let enabledStateDefaultsKey = "metal360.gamePatches.v1.enabled"

    public let supportDirectory: URL
    public let defaultCacheDirectory: URL

    private let userDefaults: UserDefaults
    private let fileManager: FileManager
    private let stateLock = NSLock()

    /// Loaded `.patch.toml` documents keyed by canonical title folder (`<TITLE_ID>`).
    @Published public private(set) var documentsByTitle: [String: [GamePatchDocument]] = [:]
    /// Any parse/validation errors encountered when scanning `<Support>/Patches/<TITLE_ID>/`.
    @Published public private(set) var loadIssuesByTitle: [String: [GamePatchLoadIssue]] = [:]
    /// Explicit persisted toggle states keyed by `"\(canonicalTitle)|\(xexSha256)|\(patchName)"`.
    private var persistedOverrides: [String: Bool] = [:]

    public init(
        supportDirectory: URL? = nil,
        cacheDirectory: URL? = nil,
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) {
        self.supportDirectory = supportDirectory ?? Self.resolveDefaultSupportDirectory(fileManager: fileManager)
        self.defaultCacheDirectory = cacheDirectory ?? Self.resolveDefaultCacheDirectory(fileManager: fileManager)
        self.userDefaults = userDefaults
        self.fileManager = fileManager
        self.persistedOverrides = (userDefaults.dictionary(forKey: Self.enabledStateDefaultsKey) as? [String: Bool]) ?? [:]
    }

    public static func resolveDefaultSupportDirectory(fileManager fm: FileManager = .default) -> URL {
        #if os(iOS)
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            return docs
                .appendingPathComponent("Metal360", isDirectory: true)
                .appendingPathComponent("Support", isDirectory: true)
        }
        #endif
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return appSupport.appendingPathComponent("Metal360", isDirectory: true)
        }
        return fm.temporaryDirectory.appendingPathComponent("Metal360Support", isDirectory: true)
    }

    public static func resolveDefaultCacheDirectory(fileManager fm: FileManager = .default) -> URL {
        if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            return caches
                .appendingPathComponent("Metal360", isDirectory: true)
                .appendingPathComponent(patchesFolderName, isDirectory: true)
        }
        return fm.temporaryDirectory.appendingPathComponent("Metal360PatchCache", isDirectory: true)
    }

    /// Directory holding `.patch.toml` files for `titleKey`: `<Support>/Patches/<TITLE_ID>/`.
    public func patchesDirectory(for titleKey: String) -> URL {
        let folder = GamePatchValidator.canonicalTitleFolder(for: titleKey)
        return supportDirectory
            .appendingPathComponent(Self.patchesFolderName, isDirectory: true)
            .appendingPathComponent(folder, isDirectory: true)
    }

    /// Pure disk scan without mutating `@Published` state (safe from any thread).
    private func scanDisk(for folderKey: String) -> (documents: [GamePatchDocument], issues: [GamePatchLoadIssue]) {
        let dir = patchesDirectory(for: folderKey)
        guard let entries = try? fileManager.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return ([], [])
        }

        let patchFiles = entries
            .filter { $0.lastPathComponent.lowercased().hasSuffix(Self.patchFileSuffix) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        var docs: [GamePatchDocument] = []
        var issues: [GamePatchLoadIssue] = []

        for fileURL in patchFiles {
            do {
                let doc = try GamePatchDocument.parse(contentsOf: fileURL)
                docs.append(doc)
            } catch {
                issues.append(GamePatchLoadIssue(fileURL: fileURL, message: error.localizedDescription))
            }
        }
        return (docs, issues)
    }

    /// Scans `<Support>/Patches/<TITLE_ID>/*.patch.toml` and refreshes published state.
    @discardableResult
    public func reload(for titleKey: String) -> [GamePatchDocument] {
        let folderKey = GamePatchValidator.canonicalTitleFolder(for: titleKey)
        let scanned = scanDisk(for: folderKey)
        documentsByTitle[folderKey] = scanned.documents
        loadIssuesByTitle[folderKey] = scanned.issues
        return scanned.documents
    }

    /// Returns cached documents for `titleKey`, loading from disk on first access.
    public func documents(for titleKey: String) -> [GamePatchDocument] {
        let folderKey = GamePatchValidator.canonicalTitleFolder(for: titleKey)
        if let cached = documentsByTitle[folderKey] {
            return cached
        }
        return reload(for: folderKey)
    }

    /// Returns any parse/validation issues encountered for malformed `.patch.toml` files under `titleKey`.
    public func loadIssues(for titleKey: String) -> [GamePatchLoadIssue] {
        let folderKey = GamePatchValidator.canonicalTitleFolder(for: titleKey)
        return loadIssuesByTitle[folderKey] ?? []
    }

    // MARK: Import & Removal

    /// Validates and imports a `.patch.toml` file from a user-selected URL into `<Support>/Patches/<TITLE_ID>/`.
    @discardableResult
    public func importPatch(from fileURL: URL, expectedTitleKey: String? = nil) throws -> GamePatchDocument {
        let accessed = fileURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                fileURL.stopAccessingSecurityScopedResource()
            }
        }
        let text: String
        do {
            text = try String(contentsOf: fileURL, encoding: .utf8)
        } catch {
            throw GamePatchStoreError.unreadableFile(error.localizedDescription)
        }
        return try importPatch(
            tomlText: text,
            fileName: fileURL.lastPathComponent,
            expectedTitleKey: expectedTitleKey
        )
    }

    /// Validates and imports `.patch.toml` text into `<Support>/Patches/<TITLE_ID>/`.
    @discardableResult
    public func importPatch(
        tomlText: String,
        fileName: String,
        expectedTitleKey: String? = nil
    ) throws -> GamePatchDocument {
        let sanitizedName = try Self.sanitizePatchFileName(fileName)
        let document = try GamePatchDocument.parse(toml: tomlText, sourceFileName: sanitizedName)

        if let expectedTitleKey,
           let expectedID = TitleID.parse(expectedTitleKey),
           expectedID != document.titleID {
            throw GamePatchStoreError.titleIDMismatch(expected: expectedID, actual: document.titleID)
        }

        let targetDir = patchesDirectory(for: document.titleID)
        try fileManager.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let destination = targetDir.appendingPathComponent(sanitizedName, isDirectory: false)
        try Data(tomlText.utf8).write(to: destination, options: .atomic)
        _ = reload(for: document.titleID)
        return document
    }

    /// Removes an imported `.patch.toml` file from `<Support>/Patches/<TITLE_ID>/`.
    public func removePatchFile(named fileName: String, for titleKey: String) throws {
        let sanitizedName = try Self.sanitizePatchFileName(fileName)
        let fileURL = patchesDirectory(for: titleKey).appendingPathComponent(sanitizedName, isDirectory: false)
        if fileManager.fileExists(atPath: fileURL.path) {
            try fileManager.removeItem(at: fileURL)
        }
        _ = reload(for: titleKey)
    }

    private static func sanitizePatchFileName(_ rawName: String) throws -> String {
        let base = URL(fileURLWithPath: rawName).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, base != ".", base != "..", !base.contains("/"), !base.contains("\\") else {
            throw GamePatchStoreError.invalidFileName(rawName)
        }
        if base.lowercased().hasSuffix(patchFileSuffix) {
            return base
        }
        if base.lowercased().hasSuffix(".toml") {
            let stem = String(base.dropLast(".toml".count))
            guard !stem.isEmpty else { throw GamePatchStoreError.invalidFileName(rawName) }
            return "\(stem)\(patchFileSuffix)"
        }
        return "\(base)\(patchFileSuffix)"
    }

    // MARK: Persistence & Toggle State

    /// Deterministic persistence key scoped by `(titleKey, xexSha256, patchName)`.
    public static func persistenceKey(titleKey: String, xexSha256: String, patchName: String) -> String {
        let folder = GamePatchValidator.canonicalTitleFolder(for: titleKey)
        let sha = xexSha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(folder)|\(sha)|\(patchName)"
    }

    /// Returns whether `patch` is currently enabled, honoring persisted user toggles over the file's `is_enabled` default.
    public func isEnabled(
        patch: GamePatchEntry,
        titleKey: String,
        xexSha256: String
    ) -> Bool {
        let key = Self.persistenceKey(titleKey: titleKey, xexSha256: xexSha256, patchName: patch.name)
        stateLock.lock()
        let override = persistedOverrides[key]
        stateLock.unlock()
        return override ?? patch.defaultEnabled
    }

    /// Persists the enabled state for a single patch keyed by `(titleKey, xexSha256, patchName)`.
    public func setEnabled(
        _ enabled: Bool,
        patchName: String,
        titleKey: String,
        xexSha256: String
    ) {
        let key = Self.persistenceKey(titleKey: titleKey, xexSha256: xexSha256, patchName: patchName)
        stateLock.lock()
        persistedOverrides[key] = enabled
        let snapshot = persistedOverrides
        stateLock.unlock()
        userDefaults.set(snapshot, forKey: Self.enabledStateDefaultsKey)
        objectWillChange.send()
    }

    /// Safety reset: disables every loaded patch for `titleKey` (including patches with `is_enabled = true` defaults).
    public func disableAll(for titleKey: String) {
        let folder = GamePatchValidator.canonicalTitleFolder(for: titleKey)
        let docs = reload(for: folder)
        stateLock.lock()
        for doc in docs {
            for patch in doc.patches {
                let key = Self.persistenceKey(titleKey: folder, xexSha256: doc.xexSha256, patchName: patch.name)
                persistedOverrides[key] = false
            }
        }
        let prefix = "\(folder)|"
        for existingKey in persistedOverrides.keys where existingKey.hasPrefix(prefix) {
            persistedOverrides[existingKey] = false
        }
        let snapshot = persistedOverrides
        stateLock.unlock()
        userDefaults.set(snapshot, forKey: Self.enabledStateDefaultsKey)
        objectWillChange.send()
    }

    // MARK: Hash Gating & UI Queries

    /// Evaluates whether a patch document's `xex_sha256` matches the title's verified XEX hash.
    public static func hashStatus(documentSha256: String, activeXexSha256: String?) -> GamePatchHashStatus {
        guard let active = activeXexSha256.flatMap(GamePatchValidator.canonicalSha256) else {
            return .unverified
        }
        let patchSha = documentSha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if active == patchSha {
            return .matched
        }
        return .mismatch(expected: active, patchHash: patchSha)
    }

    /// Returns all discovered patches for `titleKey` with resolved hash-match status and toggle state.
    public func items(for titleKey: String, activeXexSha256: String?) -> [GamePatchItem] {
        let folder = GamePatchValidator.canonicalTitleFolder(for: titleKey)
        let docs = documents(for: folder)
        var result: [GamePatchItem] = []
        for doc in docs {
            let status = Self.hashStatus(documentSha256: doc.xexSha256, activeXexSha256: activeXexSha256)
            let sourceName = doc.sourceFileName ?? "\(doc.titleID)\(Self.patchFileSuffix)"
            for patch in doc.patches {
                let enabled = isEnabled(patch: patch, titleKey: folder, xexSha256: doc.xexSha256)
                result.append(
                    GamePatchItem(
                        titleID: doc.titleID,
                        titleName: doc.titleName,
                        xexSha256: doc.xexSha256,
                        sourceFileName: sourceName,
                        patch: patch,
                        hashStatus: status,
                        isEnabled: enabled
                    )
                )
            }
        }
        return result
    }

    /// Count of enabled patches that pass the SHA-256 safety gate for `activeXexSha256`.
    public func activeEnabledCount(for titleKey: String, activeXexSha256: String?) -> Int {
        items(for: titleKey, activeXexSha256: activeXexSha256)
            .filter { $0.canApplyAtLaunch && $0.isEnabled }
            .count
    }

    /// Count of any toggled-on patches for `titleKey` (used to enable the UI "Disable All" button).
    public func totalEnabledCount(for titleKey: String, activeXexSha256: String?) -> Int {
        items(for: titleKey, activeXexSha256: activeXexSha256)
            .filter(\.isEnabled)
            .count
    }

    // MARK: Active-Patches Export & Launch Environment

    /// Deterministic output URL for the merged active patches file: `<cacheDir>/<TITLE_ID>.active-patches.toml`.
    public func activePatchesFileURL(for titleKey: String, cacheDir: URL? = nil) -> URL {
        let folder = GamePatchValidator.canonicalTitleFolder(for: titleKey)
        let base = cacheDir ?? defaultCacheDirectory
        return base.appendingPathComponent("\(folder).active-patches.toml", isDirectory: false)
    }

    /// Collects all enabled patches matching `xexSha256` and exports a merged `<CacheDir>/<TITLE_ID>.active-patches.toml`.
    /// Returns `nil` (and cleans up any stale active file) when `xexSha256` is missing/invalid or 0 matching patches are enabled.
    @discardableResult
    public func exportActivePatchesFile(
        for titleKey: String,
        xexSha256: String?,
        cacheDir: URL? = nil
    ) throws -> URL? {
        let folder = GamePatchValidator.canonicalTitleFolder(for: titleKey)
        let outputURL = activePatchesFileURL(for: folder, cacheDir: cacheDir)

        guard let verifiedSha = xexSha256.flatMap(GamePatchValidator.canonicalSha256) else {
            removeStaleActiveFile(at: outputURL)
            return nil
        }

        let docs = scanDisk(for: folder).documents
        var titleName: String?
        var canonicalTitleID: String?
        var mergedPatches: [GamePatchEntry] = []
        var seenNames: Set<String> = []

        for doc in docs {
            guard doc.xexSha256.lowercased() == verifiedSha else {
                continue
            }
            for patch in doc.patches {
                guard isEnabled(patch: patch, titleKey: folder, xexSha256: doc.xexSha256) else {
                    continue
                }
                guard seenNames.insert(patch.name).inserted else {
                    continue
                }
                if titleName == nil { titleName = doc.titleName }
                if canonicalTitleID == nil { canonicalTitleID = doc.titleID }
                mergedPatches.append(patch)
            }
        }

        guard !mergedPatches.isEmpty,
              let resolvedTitleName = titleName,
              let resolvedTitleID = canonicalTitleID
        else {
            removeStaleActiveFile(at: outputURL)
            return nil
        }

        let mergedDoc = GamePatchDocument(
            titleName: resolvedTitleName,
            titleID: resolvedTitleID,
            xexSha256: verifiedSha,
            patches: mergedPatches,
            sourceFileName: outputURL.lastPathComponent
        )
        let serialized = mergedDoc.serializedTOML(overrideEnabled: true)
        try fileManager.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(serialized.utf8).write(to: outputURL, options: .atomic)
        return outputURL
    }

    /// Lower-case SHA-256 of `default.xex` in a game data folder or `.m360` archive, or `nil` when unreadable.
    /// shortcut: a block-compressed (v2) executable entry returns nil, so its patches stay off; decode it to support that.
    public static func executableSha256(dataURL: URL?) -> String? {
        guard let dataURL else { return nil }
        if dataURL.pathExtension.lowercased() == "m360" {
            guard let slice = M360HeaderReader.uncompressedEntry(mount: "game", path: "default.xex", at: dataURL) else {
                return nil
            }
            return sha256(of: dataURL, offset: slice.offset, size: slice.size)
        }
        guard let name = try? FileManager.default.contentsOfDirectory(atPath: dataURL.path)
                .first(where: { $0.lowercased() == "default.xex" }),
              let size = (try? FileManager.default.attributesOfItem(atPath: dataURL.appendingPathComponent(name).path))?[.size]
                as? NSNumber
        else { return nil }
        return sha256(of: dataURL.appendingPathComponent(name), offset: 0, size: size.uint64Value)
    }

    private static func sha256(of url: URL, offset: UInt64, size: UInt64) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        var left = size
        do {
            try handle.seek(toOffset: offset)
            while left > 0 {
                guard let chunk = try handle.read(upToCount: Int(min(left, 4 << 20))), !chunk.isEmpty else { return nil }
                hasher.update(data: chunk)
                left -= UInt64(chunk.count)
            }
        } catch {
            return nil
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Returns `["REX_PATCHES_FILE": activeFile.path]` when at least one SHA-256-matched patch is enabled,
    /// or an empty dictionary when 0 matching patches are enabled (or `xexSha256` is unavailable).
    public func launchEnvironmentOverrides(
        for titleKey: String,
        xexSha256: String?,
        cacheDir: URL? = nil
    ) -> [String: String] {
        guard let exportedURL = try? exportActivePatchesFile(
            for: titleKey,
            xexSha256: xexSha256,
            cacheDir: cacheDir
        ) else {
            return [:]
        }
        return [Self.environmentKey: exportedURL.path]
    }

    private func removeStaleActiveFile(at url: URL) {
        if fileManager.fileExists(atPath: url.path) {
            try? fileManager.removeItem(at: url)
        }
    }
}
