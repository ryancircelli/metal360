// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// Settings > Acknowledgements: open-source components in the app and their licences.
struct AcknowledgementsSheetView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(OpenSourceNotices.components) { c in
                        Link(destination: c.url) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(c.name).font(.body.weight(.semibold))
                                Text(c.license).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } footer: {
                    Text(OpenSourceNotices.lgplNote)
                }
            }
            .navigationTitle("Acknowledgements")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
