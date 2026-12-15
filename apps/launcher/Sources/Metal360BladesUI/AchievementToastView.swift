// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Top-center "Achievement Unlocked" pill. Shows `store.currentToast` for 4.5 s, then advances the queue.
struct AchievementToastView: View {
    @ObservedObject var store: AchievementStore

    static let displayDuration: TimeInterval = 4.5

    var body: some View {
        VStack {
            if let toast = store.currentToast {
                pill(toast)
                    .id(toast.id)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task(id: toast.id) {
                        #if os(iOS)
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        #endif
                        AchievementChimePlayer.shared.play()
                        try? await Task.sleep(nanoseconds: UInt64(Self.displayDuration * 1_000_000_000))
                        guard !Task.isCancelled else { return }
                        store.advanceToast()
                    }
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 8)
        .animation(.spring(response: 0.45, dampingFraction: 0.78), value: store.currentToast?.id)
        .allowsHitTesting(false)
        .accessibilityElement(children: .contain)
    }

    private func pill(_ toast: UnlockedAchievement) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "trophy.fill")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.black.opacity(0.8))
                .frame(width: 34, height: 34)
                .background(Circle().fill(Color(red: 0.55, green: 0.85, blue: 0.2)))
            VStack(alignment: .leading, spacing: 1) {
                Text("Achievement Unlocked")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.7))
                Text(toast.name)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            Text("\(toast.gamerscore)G")
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.white.opacity(0.16)))
        }
        .padding(.leading, 8)
        .padding(.trailing, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .background(Capsule().fill(Color.black.opacity(0.55)))
        .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
        .accessibilityLabel("Achievement unlocked: \(toast.name), \(toast.gamerscore) gamerscore")
    }
}
