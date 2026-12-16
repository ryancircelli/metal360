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
            codec = current == .lz4 ? .none : .lz4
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
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    BladeCard(accent: accent) {
                        VStack(alignment: .leading, spacing: 8) {
                            infoRow("Archive", displayName)
                            infoRow("Currently", Self.label(model.currentCodec))
                        }
                    }
                    switch model.phase {
                    case .choosing:
                        chooser
                    case .running:
                        runningSection
                    case .done(let result):
                        BladeSectionHeader(title: "Done")
                        BladeCard(accent: accent, isHighlighted: true) {
                            Label(Self.summary(result), systemImage: "checkmark.circle.fill")
                                .font(BladesTheme.font(15, .semibold))
                                .foregroundStyle(Color.green)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    case .failed(let message):
                        BladeCard(accent: .orange) {
                            VStack(alignment: .leading, spacing: 12) {
                                Label(message, systemImage: "exclamationmark.triangle.fill")
                                    .font(BladesTheme.font(14, .semibold))
                                    .foregroundStyle(Color.orange)
                                BladeActionButton("Try Again", systemImage: "arrow.clockwise", accent: accent) { model.start() }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(16)
            }
            .aeroSheet(.games, title: "Compress Game File") {
                AeroDoneButton(title: model.isRunning ? "Cancel" : "Close") {
                    if model.isRunning { model.cancel() } else { onClose() }
                }
            } trailing: {
            }
        }
        .interactiveDismissDisabled(model.isRunning)
        .onDisappear { model.cancel() }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 360)
        #endif
    }

    private let accent = BladesTheme.accent(for: .games)

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(BladesTheme.font(15, .semibold))
                .foregroundStyle(BladesTheme.textPrimary)
            Spacer()
            Text(value)
                .font(BladesTheme.font(14))
                .foregroundStyle(BladesTheme.textSecondary)
                .multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var chooser: some View {
        BladeSectionHeader(title: "Rewrite as")
        BladeGroup {
            ForEach(Self.choices(current: model.currentCodec), id: \.self) { codec in
                BladeRow(icon: codec == model.codec ? "checkmark.circle.fill" : "circle", tint: accent,
                         title: Self.label(codec), isFocused: codec == model.codec, action: { model.codec = codec }) {
                    EmptyView()
                }
                .accessibilityAddTraits(codec == model.codec ? .isSelected : [])
            }
        }
        BladeActionButton("Start", systemImage: "play.fill", accent: accent, isDisabled: model.codec == model.currentCodec, fillsWidth: true) {
            model.start()
        }
        BladeCard {
            Text("LZ4 is fastest to load and is recommended. LZFSE is smaller and uses Apple's built-in compression. Uncompressed restores the original data. The file is rewritten in place only after the new copy checks out, and needs free space for the copy. Keep the app open until it finishes.")
                .font(BladesTheme.font(12))
                .foregroundStyle(BladesTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var runningSection: some View {
        BladeSectionHeader(title: "Working…")
        BladeCard(accent: accent) {
            VStack(alignment: .leading, spacing: 10) {
                let p = model.progress
                AeroProgressBar(value: p?.fraction ?? 0, accent: accent)
                if let p {
                    Text("\(Self.bytes(Int64(p.bytesProcessed))) of \(Self.bytes(Int64(p.totalBytes))) • saved \(Self.bytes(p.estimatedSavedBytes))")
                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                        .foregroundStyle(BladesTheme.textSecondary)
                    if !p.currentEntry.isEmpty {
                        Text(p.currentEntry).font(BladesTheme.font(13)).foregroundStyle(BladesTheme.textSecondary).lineLimit(1).truncationMode(.middle)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// LZ4 first (default), then LZFSE, then Uncompressed; ZLIB only shows up for archives already packed with it.
    static func choices(current: M360Codec) -> [M360Codec] {
        [.lz4, .lzfse, .none] + (current == .zlib ? [.zlib] : [])
    }

    static func label(_ codec: M360Codec) -> String {
        switch codec {
        case .none: return "Uncompressed"
        case .lz4: return "LZ4 (Recommended · Fastest)"
        case .lzfse: return "LZFSE (Smaller · Apple Native)"
        case .zlib: return "ZLIB (Legacy)"
        }
    }

    private static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    private static func summary(_ r: M360CompressionResult) -> String {
        let delta = r.savedBytes >= 0 ? "saved \(bytes(r.savedBytes))" : "grew by \(bytes(-r.savedBytes))"
        return "\(bytes(Int64(r.inputBytes))) → \(bytes(Int64(r.outputBytes))), \(delta)."
    }
}
