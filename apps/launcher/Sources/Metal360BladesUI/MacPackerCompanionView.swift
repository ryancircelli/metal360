// SPDX-License-Identifier: 0BSD

import Foundation
#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers
#endif

/// Builds the `metal360` command lines for the Mac companion packer. Pure value type so it is testable on any platform.
public struct MacPackerCommandBuilder: Equatable, Sendable {
    public var executable: String
    /// Disc folder or `.iso`.
    public var source: URL?
    /// Optional Title Update / DLC STFS files (passed as `--stfs`).
    public var extraPackages: [URL] = []
    public var stripSystemUpdate = true
    public var includeShaderSeed = true
    public var shaderSeedDir: URL?
    public var output: URL?
    /// iPhone address as `ip:port`; empty means Bonjour discovery.
    public var host: String = ""
    /// PIN shown on the iPhone next to the address. Required: the packer has no terminal to prompt on.
    public var pin: String = ""

    public static let systemUpdateName = "$SystemUpdate"

    public init(executable: String = "metal360") { self.executable = executable }

    public var sourceIsISO: Bool { source?.pathExtension.lowercased() == "iso" }

    public enum BuildError: Error, Equatable { case noSource, noOutput, noArchive }

    /// Arguments for `metal360 pack-m360`. `stagedGameDir` replaces a folder source when `$SystemUpdate` was stripped.
    public func packArguments(stagedGameDir: URL? = nil) throws -> [String] {
        guard let source else { throw BuildError.noSource }
        guard let output else { throw BuildError.noOutput }
        var args = ["pack-m360"]
        if sourceIsISO {
            args += ["--iso", source.path]
        } else {
            args += ["--game-dir", (stagedGameDir ?? source).path]
        }
        for pkg in extraPackages { args += ["--stfs", pkg.path] }
        if includeShaderSeed, let shaderSeedDir { args += ["--shader-seed-dir", shaderSeedDir.path] }
        args += ["-o", output.path]
        return args
    }

    /// Arguments for `metal360 push <archive> [--host ip:port] [--pin PIN]` (LAN push to the phone).
    public func pushArguments() throws -> [String] {
        guard let output else { throw BuildError.noArchive }
        var args = ["push", output.path]
        let h = host.trimmingCharacters(in: .whitespaces)
        if !h.isEmpty { args += ["--host", h] }
        let p = pin.trimmingCharacters(in: .whitespaces)
        if !p.isEmpty { args += ["--pin", p] }
        return args
    }

    /// Top-level entries to expose in the staging folder: everything except `$SystemUpdate` when stripping.
    public func stagedEntries(of names: [String]) -> [String] {
        stripSystemUpdate ? names.filter { $0 != Self.systemUpdateName } : names
    }

    /// Symlink-stages a disc folder without `$SystemUpdate` (pack-m360 has no exclude flag). ISO sources are not stageable.
    public func stageGameDir(in tempRoot: URL, fileManager fm: FileManager = .default) throws -> URL? {
        guard stripSystemUpdate, let source, !sourceIsISO else { return nil }
        let names = try fm.contentsOfDirectory(atPath: source.path)
        let staged = stagedEntries(of: names)
        guard staged.count != names.count else { return nil }
        let dir = tempRoot.appendingPathComponent("m360-stage-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in staged {
            try fm.createSymbolicLink(at: dir.appendingPathComponent(name), withDestinationURL: source.appendingPathComponent(name))
        }
        return dir
    }
}

#if os(macOS)
/// Runs `metal360` and streams its output into `log`.
@MainActor
public final class MacPackerModel: ObservableObject {
    @Published public var builder = MacPackerCommandBuilder()
    @Published public private(set) var log = ""
    @Published public private(set) var isRunning = false

    public init() {}

    public func pack() { run { b, stage in [try b.packArguments(stagedGameDir: stage)] } }
    public func send() { run { b, _ in [try b.pushArguments()] } }

    private func run(_ makeArgs: @escaping (MacPackerCommandBuilder, URL?) throws -> [[String]]) {
        guard !isRunning else { return }
        let b = builder
        isRunning = true
        log = ""
        Task.detached { [model = self] in
            var stage: URL?
            defer { if let stage { try? FileManager.default.removeItem(at: stage) } }
            do {
                stage = try b.stageGameDir(in: FileManager.default.temporaryDirectory)
                for args in try makeArgs(b, stage) {
                    await model.append("$ \(b.executable) \(args.joined(separator: " "))\n")
                    let status = try await Self.runProcess(b.executable, args) { chunk in await model.append(chunk) }
                    if status != 0 { await model.append("exit \(status)\n"); break }
                }
            } catch {
                await model.append("error: \(error)\n")
            }
            await model.finish()
        }
    }

    private func append(_ s: String) { log += s }
    private func finish() { isRunning = false }

    nonisolated private static func runProcess(_ exe: String, _ args: [String], onOutput: @escaping @Sendable (String) async -> Void) async throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = [exe] + args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        for try await line in pipe.fileHandleForReading.bytes.lines { await onOutput(line + "\n") }
        p.waitUntilExit()
        return p.terminationStatus
    }
}

/// Drag a disc folder or `.iso` (plus optional Title Update / DLC files) in, pack a `.m360`, send it to the phone.
public struct MacPackerCompanionView: View {
    @StateObject private var model = MacPackerModel()

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Pack & Send (.m360)").font(BladesTheme.font(22, .bold))
            dropZone
            Toggle("Strip $SystemUpdate", isOn: $model.builder.stripSystemUpdate)
            Toggle("Include Shader Seed", isOn: $model.builder.includeShaderSeed)
            TextField("iPhone address ip:port (optional, found with Bonjour)", text: $model.builder.host).textFieldStyle(.roundedBorder)
            TextField("PIN shown on the iPhone", text: $model.builder.pin).textFieldStyle(.roundedBorder)
            HStack {
                Button("Pack .m360") { choosePackOutput() }
                    .disabled(model.builder.source == nil || model.isRunning)
                Button("Send to iPhone (LAN)") { model.send() }
                    .disabled(model.builder.output == nil || model.builder.pin.trimmingCharacters(in: .whitespaces).isEmpty || model.isRunning)
                if model.isRunning { ProgressView().controlSize(.small) }
            }
            ScrollView { Text(model.log).font(.system(.caption, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                .frame(minHeight: 120).background(.quaternary.opacity(0.4))
        }
        .padding(16)
        .frame(minWidth: 460, minHeight: 440)
    }

    private var dropZone: some View {
        VStack(spacing: 4) {
            Text(model.builder.source?.lastPathComponent ?? "Drop a disc folder or .iso here")
            if !model.builder.extraPackages.isEmpty {
                Text("+ \(model.builder.extraPackages.count) update / DLC file(s)").font(BladesTheme.font(12)).foregroundStyle(BladesTheme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 90)
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [6])))
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in add(url) }
                }
            }
            return true
        }
    }

    /// A directory or `.iso` becomes the source; any other file is an update / DLC package.
    private func add(_ url: URL) {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        if isDir.boolValue || url.pathExtension.lowercased() == "iso" {
            model.builder.source = url
        } else {
            model.builder.extraPackages.append(url)
        }
    }

    private func choosePackOutput() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "m360") ?? .data]
        panel.nameFieldStringValue = (model.builder.source?.deletingPathExtension().lastPathComponent ?? "game") + ".m360"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.builder.output = url
        model.pack()
    }
}
#endif
