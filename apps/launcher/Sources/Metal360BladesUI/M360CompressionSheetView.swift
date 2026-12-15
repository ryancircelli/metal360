// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

@MainActor
public final class M360CompressionModel: ObservableObject {
    public enum Phase {
        case choosing
        case running
        case done(M360CompressionResult)
        case failed(String)
    }

    @Published public private(set) var phase: Phase = .choosing
    @Published public private(set) var progress: M360CompressionProgress?
    @Published public var codec: M360Codec = .lz4
    @Published public private(set) var currentCodec: M360Codec = .none

    public let archiveURL: URL
    private var task: Task<Void, Never>?
    private let onFinished: (M360CompressionResult) -> Void

    public init(archiveURL: URL, onFinished: @escaping (M360CompressionResult) -> Void = { _ in }) {
        self.archiveURL = archiveURL
        self.onFinished = onFinished
        if let current = try? M360NativeCompressor.currentCodec(at: archiveURL) {
            currentCodec = current
            codec = current == .none ? .lz4 : .none
        }
    }

    public var isRunning: Bool {
        if case .running = phase { return true }
        return false
    }

    public func start() {
        guard !isRunning else { return }
        phase = .running
        progress = nil
        setKeepAwake(true)
        let url = archiveURL, codec = codec
        task = Task { [weak self] in
            do {
                let result = try await M360NativeCompressor.compress(at: url, codec: codec) { p in
                    Task { @MainActor in self?.progress = p }
                }
                self?.finish(.done(result))
                self?.onFinished(result)
            } catch is CancellationError {
                self?.finish(.choosing)
            } catch {
                self?.finish(.failed(error.localizedDescription))
            }
        }
    }

    /// Cancels a running job; the compressor deletes its temp file and leaves the original untouched.
    public func cancel() {
        task?.cancel()
    }

    private func finish(_ phase: Phase) {
        setKeepAwake(false)
        task = nil
        self.phase = phase
        if case .done = phase { currentCodec = codec }
    }

    private func setKeepAwake(_ on: Bool) {
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = on
        #endif
    }
}

/// Self-contained "Compress / Decompress this .m360" sheet. Mount it from game settings with one line:
/// `.sheet(isPresented: $show) { M360CompressionSheetView(archiveURL: url, displayName: title) { show = false } }`.
/// The caller must make sure the game is not running while the archive is rewritten.
public struct M360CompressionSheetView: View {
    @StateObject private var model: M360CompressionModel
    private let displayName: String
    private let onClose: () -> Void

    public init(
        archiveURL: URL,
        displayName: String,
        onFinished: @escaping (M360CompressionResult) -> Void = { _ in },
        onClose: @escaping () -> Void = {}
    ) {
        _model = StateObject(wrappedValue: M360CompressionModel(archiveURL: archiveURL, onFinished: onFinished))
        self.displayName = displayName
        self.onClose = onClose
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Archive", value: displayName)
                    LabeledContent("Currently", value: Self.label(model.currentCodec))
                }
                switch model.phase {
                case .choosing:
                    chooser
                case .running:
                    runningSection
                case .done(let result):
                    Section("Done") {
                        Label(Self.summary(result), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                case .failed(let message):
                    Section {
                        Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Button("Try Again") { model.start() }
                    }
                }
            }
            .navigationTitle("Compress Game File")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(model.isRunning ? "Cancel" : "Close") {
                        if model.isRunning { model.cancel() } else { onClose() }
                    }
                }
            }
        }
        .interactiveDismissDisabled(model.isRunning)
        .onDisappear { model.cancel() }
        .preferredColorScheme(.dark)
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 360)
        #endif
    }

    @ViewBuilder
    private var chooser: some View {
        Section {
            Picker("Rewrite as", selection: $model.codec) {
                ForEach(M360Codec.allCases, id: \.self) { Text(Self.label($0)).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Button("Start") { model.start() }
                .disabled(model.codec == model.currentCodec)
        } footer: {
            Text("LZ4 is fastest to load. ZLIB is smaller but slower to read. Uncompressed restores the original file. The file is rewritten in place only after the new copy checks out, and needs free space for the copy. Keep the app open until it finishes.")
        }
    }

    @ViewBuilder
    private var runningSection: some View {
        Section("Working…") {
            let p = model.progress
            ProgressView(value: p?.fraction ?? 0)
            if let p {
                Text("\(Self.bytes(Int64(p.bytesProcessed))) of \(Self.bytes(Int64(p.totalBytes))) • saved \(Self.bytes(p.estimatedSavedBytes))")
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                if !p.currentEntry.isEmpty {
                    Text(p.currentEntry).font(.footnote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
        }
    }

    private static func label(_ codec: M360Codec) -> String {
        switch codec {
        case .none: return "Uncompressed"
        case .lz4: return "LZ4 (fast)"
        case .zlib: return "ZLIB (smaller)"
        }
    }

    private static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    private static func summary(_ r: M360CompressionResult) -> String {
        let delta = r.savedBytes >= 0 ? "saved \(bytes(r.savedBytes))" : "grew by \(bytes(-r.savedBytes))"
        return "\(bytes(Int64(r.inputBytes))) → \(bytes(Int64(r.outputBytes))), \(delta)."
    }
}
