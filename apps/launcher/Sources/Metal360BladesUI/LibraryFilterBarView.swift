// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// Horizontal pill bar providing library filter chips and a sort-order menu for `GamesBladeView`.
public struct LibraryFilterBarView: View {
    @ObservedObject public var store: LibraryMetadataStore
    public var totalCount: Int?
    public var filteredCount: Int?
    public var accent: Color

    public init(
        store: LibraryMetadataStore = .shared,
        totalCount: Int? = nil,
        filteredCount: Int? = nil,
        accent: Color = BladesTheme.accent(for: .games)
    ) {
        self.store = store
        self.totalCount = totalCount
        self.filteredCount = filteredCount
        self.accent = accent
    }

    public var body: some View {
        HStack(spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(LibraryFilter.allCases) { option in
                        filterChip(option)
                    }
                }
                .padding(.vertical, 2)
            }

            if let filteredCount, let totalCount, store.filter != .all {
                Text("\(filteredCount)/\(totalCount)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(BladesTheme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule(style: .continuous).fill(Color.white.opacity(0.07)))
                    .accessibilityLabel("\(filteredCount) of \(totalCount) games shown")
            }

            sortMenu
        }
    }

    private func filterChip(_ option: LibraryFilter) -> some View {
        let isSelected = store.filter == option
        return Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                store.filter = option
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: option.systemImage)
                    .font(.system(size: 11, weight: .semibold))
                Text(option.displayName)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
            }
            .foregroundStyle(isSelected ? Color.black : BladesTheme.textPrimary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                Capsule(style: .continuous)
                    .fill(isSelected ? accent : Color.white.opacity(0.09))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        isSelected ? Color.clear : Color.white.opacity(0.15),
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var sortMenu: some View {
        Menu {
            ForEach(LibrarySortOrder.allCases) { order in
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        store.sortOrder = order
                    }
                } label: {
                    if store.sortOrder == order {
                        Label(order.displayName, systemImage: "checkmark")
                    } else {
                        Label(order.displayName, systemImage: order.systemImage)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 11, weight: .semibold))
                Text(store.sortOrder.displayName)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(BladesTheme.textSecondary)
            }
            .foregroundStyle(BladesTheme.textPrimary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                Capsule(style: .continuous)
                    .fill(BladesTheme.cardBackground.opacity(0.92))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Sort library: \(store.sortOrder.displayName)")
    }
}

/// Subtle favorite toggle and playtime badge for game tiles and detail headers.
public struct GameMetadataBadgeView: View {
    public let titleKey: String
    @ObservedObject public var store: LibraryMetadataStore
    public var compact: Bool
    public var interactiveFavorite: Bool

    public init(
        titleKey: String,
        store: LibraryMetadataStore = .shared,
        compact: Bool = false,
        interactiveFavorite: Bool = true
    ) {
        self.titleKey = titleKey
        self.store = store
        self.compact = compact
        self.interactiveFavorite = interactiveFavorite
    }

    private var metadata: GameUserMetadata {
        store.metadata(for: titleKey)
    }

    public var body: some View {
        HStack(spacing: compact ? 6 : 8) {
            favoriteControl

            if !compact || metadata.totalPlaySeconds > 0 || metadata.launchCount > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "clock")
                        .font(.system(size: compact ? 9 : 11, weight: .semibold))
                    Text(metadata.formattedPlaytime)
                        .font(.system(size: compact ? 10 : 11, weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                }
                .foregroundStyle(BladesTheme.textPrimary.opacity(0.9))
                .padding(.horizontal, compact ? 7 : 9)
                .padding(.vertical, compact ? 3 : 5)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.black.opacity(compact ? 0.55 : 0.35))
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                )
            }
        }
    }

    @ViewBuilder
    private var favoriteControl: some View {
        let icon = Image(systemName: metadata.isFavorite ? "star.fill" : "star")
            .font(.system(size: compact ? 11 : 13, weight: .semibold))
            .foregroundStyle(metadata.isFavorite ? Color.yellow : Color.white.opacity(0.75))
            .frame(width: compact ? 24 : 30, height: compact ? 24 : 30)
            .background(
                Circle()
                    .fill(Color.black.opacity(compact ? 0.55 : 0.35))
            )
            .overlay(
                Circle()
                    .strokeBorder(
                        metadata.isFavorite ? Color.yellow.opacity(0.55) : Color.white.opacity(0.18),
                        lineWidth: 1
                    )
            )

        if interactiveFavorite {
            Button {
                withAnimation(.easeInOut(duration: 0.14)) {
                    _ = store.toggleFavorite(titleKey: titleKey)
                }
            } label: {
                icon
            }
            .buttonStyle(.plain)
            .accessibilityLabel(metadata.isFavorite ? "Remove from Favorites" : "Add to Favorites")
        } else {
            icon
                .accessibilityLabel(metadata.isFavorite ? "Favorited" : "Not favorited")
        }
    }
}
