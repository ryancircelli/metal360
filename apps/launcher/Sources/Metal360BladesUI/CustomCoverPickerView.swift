// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

#if os(iOS)
import PhotosUI
import UIKit
#elseif os(macOS)
import AppKit
import UniformTypeIdentifiers
#endif

/// Reusable cover image view that prefers a user-selected custom cover, falls back to an optional
/// embedded/bundle artwork URL, and finally renders the clean-room procedural disc emblem.
public struct GameCoverImageView: View {
    public let titleKey: String
    public var fallbackArtworkURL: URL?
    @ObservedObject public var store: LibraryMetadataStore

    public init(
        titleKey: String,
        fallbackArtworkURL: URL? = nil,
        store: LibraryMetadataStore = .shared
    ) {
        self.titleKey = titleKey
        self.fallbackArtworkURL = fallbackArtworkURL
        self.store = store
    }

    public var body: some View {
        // Observe `store.coverRevision` so saving or resetting a cover refreshes immediately.
        let _ = store.coverRevision
        ZStack {
            BladesTheme.coverGradient(for: titleKey)

            if let image = resolvedImage() {
                image
                    .resizable()
                    .scaledToFill()
            } else {
                VStack(spacing: 4) {
                    Image(systemName: "opticaldisc.fill")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.85))
                    Text("METAL360")
                        .font(BladesTheme.font(9, .black))
                        .tracking(1.6)
                        .foregroundStyle(Color.white.opacity(0.65))
                }
            }
        }
    }

    private func resolvedImage() -> Image? {
        if let customData = store.loadCustomCoverData(for: titleKey),
           let image = Self.makeImage(from: customData) {
            return image
        }
        if let fallbackArtworkURL,
           let fallbackData = try? Data(contentsOf: fallbackArtworkURL),
           let image = Self.makeImage(from: fallbackData) {
            return image
        }
        return nil
    }

    private static func makeImage(from data: Data) -> Image? {
        #if os(iOS)
        guard let uiImage = UIImage(data: data) else { return nil }
        return Image(uiImage: uiImage)
        #elseif os(macOS)
        guard let nsImage = NSImage(data: data) else { return nil }
        return Image(nsImage: nsImage)
        #else
        return nil
        #endif
    }
}

/// Cross-platform custom box art picker (`PhotosPicker` on iOS, `fileImporter` on macOS)
/// with live preview and one-tap reset back to the default `.m360` cover.
public struct CustomCoverPickerView: View {
    public let titleKey: String
    public let gameDisplayName: String
    public var fallbackArtworkURL: URL?
    @ObservedObject public var store: LibraryMetadataStore
    public var accent: Color
    public var onCoverChanged: (() -> Void)?

    #if os(iOS)
    @State private var selectedPhotoItem: PhotosPickerItem?
    #elseif os(macOS)
    @State private var showingFileImporter = false
    #endif
    @State private var isSaving = false
    @State private var errorMessage: String?

    public init(
        titleKey: String,
        gameDisplayName: String,
        fallbackArtworkURL: URL? = nil,
        store: LibraryMetadataStore = .shared,
        accent: Color = BladesTheme.accent(for: .games),
        onCoverChanged: (() -> Void)? = nil
    ) {
        self.titleKey = titleKey
        self.gameDisplayName = gameDisplayName
        self.fallbackArtworkURL = fallbackArtworkURL
        self.store = store
        self.accent = accent
        self.onCoverChanged = onCoverChanged
    }

    private var hasCustomCover: Bool {
        let _ = store.coverRevision
        return store.hasCustomCover(for: titleKey)
    }

    public var body: some View {
        VStack(spacing: 0) {
            card
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .aeroBackdrop(.games)
    }

    private var card: some View {
        BladeCard(accent: accent, isHighlighted: false) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 14) {
                    ZStack(alignment: .topTrailing) {
                        GameCoverImageView(
                            titleKey: titleKey,
                            fallbackArtworkURL: fallbackArtworkURL,
                            store: store
                        )
                        .frame(width: 124, height: 84)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(BladesTheme.cardBorder, lineWidth: 1)
                        )

                        if hasCustomCover {
                            Text("CUSTOM")
                                .font(BladesTheme.font(8, .black))
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule(style: .continuous).fill(BladesTheme.jewelFill(accent)))
                                .padding(5)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Box Art")
                            .font(BladesTheme.font(15, .bold))
                            .foregroundStyle(BladesTheme.textPrimary)
                        Text(
                            hasCustomCover
                                ? "Using custom cover art for \(gameDisplayName)."
                                : "Using the default cover art from \(gameDisplayName)."
                        )
                        .font(BladesTheme.font(12))
                        .foregroundStyle(BladesTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 10) {
                            chooseCoverButton

                            if hasCustomCover {
                                BladeActionButton(
                                    "Reset to Default Cover",
                                    systemImage: "arrow.uturn.backward",
                                    accent: accent,
                                    isPrimary: false,
                                    isDisabled: isSaving
                                ) {
                                    resetCover()
                                }
                            }
                        }
                        .padding(.top, 2)
                    }
                    Spacer(minLength: 0)
                }

                if let errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.orange)
                        Text(errorMessage)
                            .font(BladesTheme.font(12))
                            .foregroundStyle(BladesTheme.textPrimary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.orange.opacity(0.14))
                    )
                }
            }
        }
        #if os(macOS)
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: [.png, .jpeg, .image],
            allowsMultipleSelection: false
        ) { result in
            handleMacFileImport(result)
        }
        #endif
    }

    @ViewBuilder
    private var chooseCoverButton: some View {
        #if os(iOS)
        PhotosPicker(
            selection: $selectedPhotoItem,
            matching: .images,
            photoLibrary: .shared()
        ) {
            HStack(spacing: 8) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 14, weight: .bold))
                Text(isSaving ? "Saving…" : "Choose Cover Art")
                    .font(BladesTheme.font(15, .bold))
            }
            .foregroundStyle(Color.white)
            .aeroText()
            .onGel()
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            .background {
                let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
                ZStack {
                    shape.fill(BladesTheme.jewelFill(accent))
                    shape.fill(LinearGradient(stops: [.init(color: Color.white.opacity(0.58), location: 0),
                                                      .init(color: Color.white.opacity(0.08), location: 0.45),
                                                      .init(color: .clear, location: 0.46)],
                                              startPoint: .top, endPoint: .bottom))
                    shape.strokeBorder(Color.white.opacity(0.5), lineWidth: 1)
                }
            }
            .opacity(isSaving ? 0.5 : 1.0)
        }
        .disabled(isSaving)
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let newItem else { return }
            loadIOSPhoto(newItem)
        }
        #elseif os(macOS)
        BladeActionButton(
            isSaving ? "Saving…" : "Choose Cover Art",
            systemImage: "photo.on.rectangle.angled",
            accent: accent,
            isPrimary: true,
            isDisabled: isSaving
        ) {
            errorMessage = nil
            showingFileImporter = true
        }
        #endif
    }

    private func resetCover() {
        errorMessage = nil
        do {
            try store.removeCustomCover(for: titleKey)
            onCoverChanged?()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    #if os(iOS)
    private func loadIOSPhoto(_ item: PhotosPickerItem) {
        errorMessage = nil
        isSaving = true
        Task {
            do {
                guard let rawData = try await item.loadTransferable(type: Data.self) else {
                    await MainActor.run {
                        self.errorMessage = "Could not load the selected photo."
                        self.isSaving = false
                        self.selectedPhotoItem = nil
                    }
                    return
                }
                let normalizedData = Self.normalizeImageDataToPNGIfNeeded(rawData)
                await MainActor.run {
                    do {
                        _ = try store.saveCustomCover(normalizedData, for: titleKey)
                        onCoverChanged?()
                    } catch {
                        self.errorMessage = error.localizedDescription
                    }
                    self.isSaving = false
                    self.selectedPhotoItem = nil
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.isSaving = false
                    self.selectedPhotoItem = nil
                }
            }
        }
    }

    private static func normalizeImageDataToPNGIfNeeded(_ data: Data) -> Data {
        if LibraryMetadataStore.isSupportedImageData(data) {
            return data
        }
        if let image = UIImage(data: data), let pngData = image.pngData() {
            return pngData
        }
        return data
    }
    #endif

    #if os(macOS)
    private func handleMacFileImport(_ result: Result<[URL], Error>) {
        errorMessage = nil
        switch result {
        case .failure(let error):
            errorMessage = error.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            isSaving = true
            let didStartAccess = url.startAccessingSecurityScopedResource()
            defer {
                if didStartAccess {
                    url.stopAccessingSecurityScopedResource()
                }
                isSaving = false
            }
            do {
                let rawData = try Data(contentsOf: url)
                let normalizedData = Self.normalizeImageDataToPNGIfNeeded(rawData)
                _ = try store.saveCustomCover(normalizedData, for: titleKey)
                onCoverChanged?()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private static func normalizeImageDataToPNGIfNeeded(_ data: Data) -> Data {
        if LibraryMetadataStore.isSupportedImageData(data) {
            return data
        }
        if let image = NSImage(data: data),
           let tiffData = image.tiffRepresentation,
           let bitmap = NSBitmapImageRep(data: tiffData),
           let pngData = bitmap.representation(using: .png, properties: [:]) {
            return pngData
        }
        return data
    }
    #endif
}
