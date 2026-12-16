// SPDX-License-Identifier: 0BSD

import Metal360LauncherCore
import SwiftUI

/// Shared chrome for every sheet and subscreen, so they read as part of the dashboard: the hub's sunlit sky and
/// silver floor behind everything, a glossy header bar in the hub's deep colour, and white Avenir type.
/// Content sits on `BladeCard` / `BladeGroup` frosted pearl glass (6 pt corners, dark slate ink) and uses
/// `BladeActionButton` gels and pearl-chrome secondary buttons.
extension View {
    /// Sunlit sky and silver floor behind this view, with a glossy header bar carrying `title` and optional
    /// leading / trailing buttons. Apply to the content *inside* a `NavigationStack`. The system navigation bar is
    /// hidden: its own bar can't take the dashboard's typeface or gel finish.
    func aeroSheet<Leading: View, Trailing: View>(
        _ blade: BladeTab = .games,
        title: String,
        @ViewBuilder leading: () -> Leading = { EmptyView() },
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) -> some View {
        let lead = leading(), trail = trailing()
        return modifier(AeroSheetStyle(blade: blade))
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)
            #endif
            .safeAreaInset(edge: .top, spacing: 0) {
                AeroHeaderBar(blade: blade, title: title, leading: lead, trailing: trail)
            }
    }

    /// The sky and floor alone, for sheets without a header.
    func aeroBackdrop(_ blade: BladeTab = .games) -> some View {
        background { AeroBackdrop(blade: blade, horizon: 0.62, parallax: 0).ignoresSafeArea() }
            .preferredColorScheme(.dark)
            // Sheets inherit the presenter's environment; one opened from inside pearl glass must not stay light.
            .environment(\.colorScheme, .dark)
            .tint(BladesTheme.accent(for: blade))
    }
}

private struct AeroSheetStyle: ViewModifier {
    let blade: BladeTab

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background { AeroBackdrop(blade: blade, horizon: 0.62, parallax: 0).ignoresSafeArea() }
            .preferredColorScheme(.dark)
            // Sheets inherit the presenter's environment; one opened from inside pearl glass must not stay light.
            .environment(\.colorScheme, .dark)
            .tint(BladesTheme.accent(for: blade))
    }
}

/// Glossy gel header in the hub's deep colour: a bright top sheen, a hairline rim, white Avenir title.
private struct AeroHeaderBar<Leading: View, Trailing: View>: View {
    let blade: BladeTab
    let title: String
    let leading: Leading
    let trailing: Trailing

    var body: some View {
        let sheet = BladesTheme.sheet(for: blade).sheet
        ZStack {
            Text(title)
                .font(BladesTheme.font(17, .bold))
                .foregroundStyle(Color.white)
                .aeroText()
                .lineLimit(1)
                .padding(.horizontal, 90)
                .accessibilityAddTraits(.isHeader)
            HStack {
                leading
                Spacer(minLength: 0)
                trailing
            }
            .padding(.horizontal, 16)
        }
        .frame(height: 48)
        .frame(maxWidth: .infinity)
        .background(alignment: .top) {
            ZStack {
                LinearGradient(colors: [sheet[0], sheet[1]], startPoint: .top, endPoint: .bottom)
                LinearGradient(stops: [.init(color: Color.white.opacity(0.30), location: 0),
                                       .init(color: Color.white.opacity(0.04), location: 0.5),
                                       .init(color: .clear, location: 0.51)],
                               startPoint: .top, endPoint: .bottom)
            }
            .ignoresSafeArea(edges: .top)
            .overlay(alignment: .bottom) { Rectangle().fill(Color.white.opacity(0.45)).frame(height: 1) }
            .shadow(color: .black.opacity(0.30), radius: 6, y: 3)
        }
    }
}

/// "Done" in the sheet header: white Avenir on the glossy bar.
struct AeroDoneButton: View {
    var title = "Done"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(BladesTheme.font(15, .bold))
                .foregroundStyle(Color.white)
                .aeroText()
        }
    }
}

/// Glossy progress bar: smoky glass trough, gel-filled emerald bar with a bright top edge.
struct AeroProgressBar: View {
    /// 0...1.
    let value: Double
    var accent: Color = BladesTheme.emerald

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                shape.fill(BladesTheme.adaptive(dark: Color.black.opacity(0.45), light: BladesTheme.panelTextSecondary.opacity(0.18)))
                shape.fill(BladesTheme.jewelFill(accent))
                    .overlay(shape.fill(LinearGradient(stops: [.init(color: Color.white.opacity(0.5), location: 0),
                                                               .init(color: .clear, location: 0.5)],
                                                       startPoint: .top, endPoint: .bottom)))
                    .frame(width: max(0, min(1, value)) * geo.size.width)
            }
            .overlay(shape.strokeBorder(Color.white.opacity(0.35), lineWidth: 1))
        }
        .frame(height: 12)
        .accessibilityElement()
        .accessibilityLabel("Progress")
        .accessibilityValue("\(Int((max(0, min(1, value)) * 100).rounded())) percent")
    }
}
