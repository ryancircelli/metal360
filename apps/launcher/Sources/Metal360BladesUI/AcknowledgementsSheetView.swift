// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// Settings > Acknowledgements: open-source components in the app and their licences.
struct AcknowledgementsSheetView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    BladeGroup {
                        ForEach(OpenSourceNotices.components) { c in
                            Link(destination: c.url) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(c.name)
                                            .font(BladesTheme.font(16, .semibold))
                                            .foregroundStyle(BladesTheme.textPrimary)
                                        Text(c.license)
                                            .font(BladesTheme.font(12))
                                            .foregroundStyle(BladesTheme.textSecondary)
                                    }
                                    Spacer(minLength: 8)
                                    BladeChevron()
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 9)
                                .frame(minHeight: 52)
                                .contentShape(Rectangle())
                            }
                        }
                    }
                    BladeCard {
                        Text(OpenSourceNotices.lgplNote)
                            .font(BladesTheme.font(12))
                            .foregroundStyle(BladesTheme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(16)
            }
            .aeroSheet(.settings, title: "Acknowledgements") {
            } trailing: {
                AeroDoneButton { dismiss() }
            }
        }
    }
}
