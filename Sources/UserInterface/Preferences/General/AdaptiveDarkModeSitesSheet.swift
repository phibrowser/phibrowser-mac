// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import SwiftUI

/// The websites Adaptive Dark Mode applies to: the sites open now and the
/// sites with a choice of their own, each with the setting in effect, and the
/// setting for every other site.
struct AdaptiveDarkModeSitesSheet: View {
    struct OpenSite: Identifiable {
        let site: String
        let icon: NSImage?
        var id: String { site }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var openSites: [OpenSite] = []
    @State private var choices: [String: Bool] = [:]
    @State private var defaultEnabled = false
    @State private var selection: String?

    /// Sites with a choice of their own that are not open now.
    private var configuredSites: [String] {
        let open = Set(openSites.map(\.site))
        return choices.keys.filter { !open.contains($0) }.sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(NSLocalizedString("settings.general.adaptiveDarkMode.sites.title", value: "Adaptive Tint", comment: "Adaptive Tint sheet - Title"))
                .font(.system(size: 15, weight: .semibold))
                .themedForeground(.textPrimary)
            Text(NSLocalizedString("settings.general.adaptiveDarkMode.sites.intro", value: "When Phi is dark, tint the websites below to match. Websites that have their own dark appearance keep it.", comment: "Adaptive Tint sheet - Introductory sentence above the list of websites"))
                .font(.system(size: 12))
                .themedForeground(.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 16) {
                    if !openSites.isEmpty {
                        siteSection(NSLocalizedString("settings.general.adaptiveDarkMode.sites.open", value: "Currently Open Websites", comment: "Adaptive Tint sheet - Section header above the websites open in tabs now"),
                                    sites: openSites.map { ($0.site, $0.icon) })
                    }
                    if !configuredSites.isEmpty {
                        siteSection(NSLocalizedString("settings.general.adaptiveDarkMode.sites.configured", value: "Configured Websites", comment: "Adaptive Tint sheet - Section header above websites with their own dark mode setting that are not open now"),
                                    sites: configuredSites.map { ($0, nil) })
                    }
                }
            }
            .frame(minHeight: 260)

            HStack {
                Button(NSLocalizedString("settings.general.adaptiveDarkMode.sites.remove", value: "Remove", comment: "Adaptive Tint sheet - Button that removes the selected website's own setting so the setting for other websites applies to it")) {
                    removeSelectedChoice()
                }
                .disabled(selection.map { choices[$0] == nil } ?? true)
                Spacer()
                Text(NSLocalizedString("settings.general.adaptiveDarkMode.sites.default", value: "When visiting other websites:", comment: "Adaptive Tint sheet - Label before the On/Off menu that applies to every website without its own setting"))
                    .font(.system(size: 13))
                    .themedForeground(.textPrimary)
                onOffPicker(Binding(
                    get: { defaultEnabled },
                    set: { enabled in
                        defaultEnabled = enabled
                        AdaptiveDarkModePreference.isEnabled = enabled
                        AdaptiveDarkModePrompt.markHandled()
                    }
                ))
            }

            HStack {
                Spacer()
                Button(NSLocalizedString("settings.general.adaptiveDarkMode.sites.done", value: "Done", comment: "Adaptive Tint sheet - Button that closes the sheet")) {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear(perform: reload)
    }

    private func siteSection(_ title: String, sites: [(site: String, icon: NSImage?)]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .themedForeground(.textSecondary)
            SettingsDetailCard {
                ForEach(Array(sites.enumerated()), id: \.element.site) { index, entry in
                    if index > 0 { Divider() }
                    siteRow(entry.site, icon: entry.icon)
                }
            }
        }
    }

    private func siteRow(_ site: String, icon: NSImage?) -> some View {
        let isSelected = selection == site
        return HStack(spacing: 8) {
            Group {
                if let icon {
                    Image(nsImage: icon).resizable()
                } else {
                    Image(systemName: "globe").resizable()
                        .themedForeground(isSelected ? ThemedColor(.white) : .textSecondary)
                }
            }
            .frame(width: 16, height: 16)
            Text(site)
                .font(.system(size: 13))
                .themedForeground(isSelected ? ThemedColor(.white) : .textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            onOffPicker(Binding(
                get: { choices[site] ?? defaultEnabled },
                set: { enabled in
                    choices[site] = enabled
                    AdaptiveDarkModePreference.setEnabled(enabled, forSite: site)
                    AdaptiveDarkModePrompt.markHandled()
                }
            ))
        }
        .padding(.vertical, 6)
        // Fill the card edge to edge, past its 12pt insets; the card clips the
        // highlight to its corners.
        .padding(.horizontal, 12)
        .background(isSelected ? Color.accentColor : Color.clear)
        .padding(.horizontal, -12)
        .contentShape(Rectangle())
        .onTapGesture { selection = site }
    }

    private func onOffPicker(_ isOn: Binding<Bool>) -> some View {
        Picker(selection: isOn) {
            Text(NSLocalizedString("settings.general.adaptiveDarkMode.sites.on", value: "On", comment: "Adaptive Tint sheet - Menu option: apply a dark appearance")).tag(true)
            Text(NSLocalizedString("settings.general.adaptiveDarkMode.sites.off", value: "Off", comment: "Adaptive Tint sheet - Menu option: do not apply a dark appearance")).tag(false)
        } label: {
            EmptyView()
        }
        .labelsHidden()
        .fixedSize()
    }

    private func removeSelectedChoice() {
        guard let site = selection, choices[site] != nil else { return }
        AdaptiveDarkModePreference.removeChoice(forSite: site)
        choices[site] = nil
        if !openSites.contains(where: { $0.site == site }) {
            selection = nil
        }
    }

    private func reload() {
        defaultEnabled = AdaptiveDarkModePreference.isEnabled
        choices = AdaptiveDarkModePreference.siteChoices
        openSites = Self.currentlyOpenSites()
    }

    /// One entry per site open in a regular window's tab, with that tab's icon.
    @MainActor
    static func currentlyOpenSites() -> [OpenSite] {
        var seen = Set<String>()
        var sites: [OpenSite] = []
        for controller in BrowserWindowControllersManager.shared.getAllWindows() where controller.browserType != .shadow {
            let browserState = controller.browserState
            guard !browserState.isIncognito else { continue }
            for tab in browserState.tabs {
                guard let url = tab.url,
                      let site = AdaptiveDarkModePreference.site(forURL: url),
                      seen.insert(site).inserted else { continue }
                sites.append(OpenSite(site: site, icon: tab.liveFaviconData.flatMap(NSImage.init(data:))))
            }
        }
        return sites.sorted { $0.site < $1.site }
    }
}
