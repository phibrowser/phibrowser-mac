// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import SwiftUI
import AppKit

extension View {
    /// The card chrome shared by the settings panes: the themed item
    /// background, 7pt continuous corners, and a themed hairline border —
    /// matching the General/Shortcuts panes (`GeneralContainerView`).
    func settingsCardChrome() -> some View {
        self
            .themedBackground(.settingItemBackground)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .themedStroke(.border)
            }
    }
}

/// A bordered, themed content well used by the master-detail settings panes
/// (Profiles, Spaces) to group `SettingsDetailRow`s. Mirrors the General pane's
/// container styling.
struct SettingsDetailCard<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .padding(.horizontal, 12)
        .settingsCardChrome()
    }
}

/// A labelled row inside a `SettingsDetailCard`: a label on the left and a
/// trailing control (picker, button, …) on the right. Mirrors the General
/// pane's `GeneralRowView` styling. The card owns the fixed 12pt horizontal
/// insets; the control keeps its preferred width and the label receives all
/// remaining space, with 12pt between adjacent row elements.
struct SettingsDetailRow<Control: View>: View {
    private let label: String
    private let systemImage: String?
    private let control: Control

    init(_ label: String, systemImage: String? = nil, @ViewBuilder control: () -> Control) {
        self.label = label
        self.systemImage = systemImage
        self.control = control()
    }

    var body: some View {
        HStack(spacing: 12) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 16, weight: .regular))
                    .themedForeground(.textSecondary)
                    .frame(width: 24, alignment: .center)
            }
            Text(label)
                .font(.system(size: 13))
                .themedForeground(.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            control
                .layoutPriority(1)
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Uniform chrome for a `SettingsDetailRow`'s trailing control (search engine,
/// download location, auto archive): one fixed-width pill so the rows read as a
/// single aligned control column. Content lays out leading-to-trailing inside
/// the fixed width — put a Spacer before any trailing chevron.
struct SettingsTrailingControlPill<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 6) { content }
            .frame(width: 110)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

/// Hairline separator between rows inside a settings card (the system divider,
/// matching the General pane).
struct SettingsRowDivider: View {
    var body: some View {
        Divider()
    }
}

/// Small "Default" pill marking the default Space or Profile in the
/// master-detail settings lists, so the system default — which can't be deleted
/// or moved to another profile — is identifiable at a glance.
struct SettingsDefaultBadge: View {
    /// White-on-accent variant for rows highlighted with the solid system
    /// accent (the focused Space row), where the default gray pill vanishes.
    var onAccent: Bool = false

    var body: some View {
        SettingsBadge(text: NSLocalizedString("settings.defaultBadge", value: "Default", comment: "Settings - badge marking the default Space or Profile"),
                      onAccent: onAccent)
    }
}

/// The small capsule pill behind `SettingsDefaultBadge`, for other short labels
/// in the same style (the sync setup's "Recommended").
struct SettingsBadge: View {
    let text: String
    var onAccent: Bool = false

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .themedForeground(onAccent ? ThemedColor(.white) : .textSecondary)
            // Never wrap or compress: under tight row width (e.g. the Spaces list
            // row, where the profile picker takes space) the badge must keep its
            // pill on one line and let the name truncate instead.
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                onAccent ? Color.white.opacity(0.2) : Color.secondary.opacity(0.15),
                in: Capsule()
            )
    }
}

/// Shared Color row for General and per-Space settings. Reading a legacy
/// theme must not create a palette or replace its saved color adjustments.
struct ThemeColorSettingsRow: View {
    let spaceId: String
    let title: String

    @ObservedObject private var spaceManager = SpaceManager.shared
    @Environment(\.phiAppearance) private var appearance
    @State private var theme = Theme.default
    @State private var showsEditor = false

    var body: some View {
        Button {
            showsEditor = true
        } label: {
            HStack(spacing: 12) {
                Text(title)
                    .font(.system(size: 13))
                    .themedForeground(.textPrimary)
                Spacer(minLength: 12)
                HStack(spacing: 2) {
                    Circle()
                        .fill(LinearGradient(
                            colors: Self.indicatorColors(theme: theme, appearance: appearance).map { Color(cgColor: $0) },
                            startPoint: .top,
                            endPoint: .bottom
                        ))
                        .overlay { Circle().themedStroke(.border) }
                        .frame(width: 20, height: 20)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .medium))
                        .themedForeground(.textPrimary)
                        .frame(width: 20, height: 20)
                }
                .accessibilityHidden(true)
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings.theme.colorPicker")
        .popover(isPresented: $showsEditor, arrowEdge: .trailing) {
            SpaceThemeEditorView(spaceId: spaceId) { showsEditor = false }
                .environment(\.phiTheme, theme)
                .environment(\.phiAppearance, appearance)
        }
        .onAppear(perform: refreshTheme)
        .onReceive(NotificationCenter.default.publisher(for: .spaceThemeDidChange)) { notification in
            guard notification.userInfo?["spaceId"] as? String == spaceId else { return }
            refreshTheme()
        }
        .onReceive(NotificationCenter.default.publisher(for: .themeDidChange)) { _ in refreshTheme() }
        .onChange(of: spaceManager.storeIdentifier) { _, _ in
            showsEditor = false
            refreshTheme()
        }
        .onDisappear { showsEditor = false }
    }

    static func indicatorColors(theme: Theme, appearance: Appearance) -> [CGColor] {
        let colors = (theme.navigationPalette?.colors(for: appearance)
            ?? [theme.color(for: .windowOverlayBackground, appearance: appearance)])
            .map { $0.withAlphaComponent(1) }
        return colors.count > 1 ? ColoredVisualEffectView.gradientColors(colors) : colors.map(\.cgColor)
    }

    private func refreshTheme() {
        theme = spaceManager.resolvedTheme(forSpaceId: spaceId)
    }
}
