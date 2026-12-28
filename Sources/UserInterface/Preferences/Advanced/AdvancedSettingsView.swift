// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import SwiftUI

struct AdvancedSettingsView: View {
    @AppStorage(PhiPreferences.GeneralSettings.alwaysShowURLPath.rawValue)
    private var alwaysShowURLPath: Bool = PhiPreferences.GeneralSettings.alwaysShowURLPath.defaultValue

    @AppStorage(PhiPreferences.GeneralSettings.showTabPreviews.rawValue)
    private var showTabPreviews: Bool = PhiPreferences.GeneralSettings.showTabPreviews.defaultValue

    @AppStorage(PhiPreferences.GeneralSettings.doubleClickToRenameTabs.rawValue)
    private var doubleClickToRenameTabs = PhiPreferences.GeneralSettings.doubleClickToRenameTabs.defaultValue

    @AppStorage(PhiPreferences.GeneralSettings.doubleClickToCloseTabs.rawValue)
    private var doubleClickToCloseTabs = PhiPreferences.GeneralSettings.doubleClickToCloseTabs.defaultValue

    @AppStorage(PhiPreferences.GeneralSettings.directionalTabClosingEnabled.rawValue)
    private var directionalTabClosingEnabled = PhiPreferences.GeneralSettings.directionalTabClosingEnabled.defaultValue

    @AppStorage(PhiPreferences.GeneralSettings.groupTabsOpenedFromLinks.rawValue)
    private var groupTabsOpenedFromLinks = PhiPreferences.GeneralSettings.groupTabsOpenedFromLinks.defaultValue

    @AppStorage(PhiPreferences.GeneralSettings.showOpenTabIndicators.rawValue)
    private var showOpenTabIndicators = PhiPreferences.GeneralSettings.showOpenTabIndicators.defaultValue

    @AppStorage(PhiPreferences.GeneralSettings.showUnloadedTabIndicators.rawValue)
    private var showUnloadedTabIndicators = PhiPreferences.GeneralSettings.showUnloadedTabIndicators.defaultValue

    @AppStorage(PhiPreferences.GeneralSettings.keepPinnedTabsLoaded.rawValue)
    private var keepPinnedTabsLoaded = PhiPreferences.GeneralSettings.keepPinnedTabsLoaded.defaultValue

    @AppStorage(PhiPreferences.GeneralSettings.shortHighlightLinksEnabled.rawValue)
    private var shortHighlightLinksEnabled: Bool = PhiPreferences.GeneralSettings.shortHighlightLinksEnabled.defaultValue

    @AppStorage(PhiPreferences.GeneralSettings.autoPictureInPictureModeKey)
    private var autoPictureInPictureModeRawValue: String = PhiPreferences.GeneralSettings.loadAutoPictureInPictureMode().rawValue

    @AppStorage(PhiPreferences.GeneralSettings.sidebarMediaPlayerEnabled.rawValue)
    private var playerEnabled = PhiPreferences.GeneralSettings.sidebarMediaPlayerEnabled.defaultValue

    @AppStorage(PhiPreferences.GeneralSettings.sidebarMediaPresentationModeKey)
    private var presentationModeRawValue = SidebarMediaPresentationMode.dynamic.rawValue

    // Backed by Chromium local state through the bridge, not @AppStorage: the
    // cold-start path reads the same pref, so it is the single source of truth.
    @State private var restoreLastSessionEnabled = SessionRestorePreference.isEnabled

    // Backed by Chromium local state through the bridge, like restore last
    // session: each profile's history service reads the same pref.
    @State private var historyRetention = HistoryRetentionPreference.value

    private var historyRetentionLabel: String {
        NSLocalizedString("settings.advanced.historyRetention.title", value: "Keep browsing history", comment: "Advanced settings - Menu for how long Phi keeps browsing history before deleting it automatically")
    }

    private var historyRetentionHint: String {
        historyRetention == .forever
            ? NSLocalizedString("settings.advanced.historyRetention.foreverHint", value: "Phi keeps your browsing history until you delete it.", comment: "Advanced settings - Hint under Keep browsing history when Forever is chosen")
            : NSLocalizedString("settings.advanced.historyRetention.limitedHint", value: "Phi deletes browsing history older than this from every profile.", comment: "Advanced settings - Hint under Keep browsing history when a number of days is chosen; older history is deleted automatically in every profile")
    }

    private var restoreLastSessionHint: String {
        restoreLastSessionEnabled
            ? NSLocalizedString("settings.advanced.restoreLastSession.enabledHint", value: "Reopen your windows and tabs the next time you open Phi.", comment: "Advanced settings - Hint shown when restore-last-session is on")
            : NSLocalizedString("settings.advanced.restoreLastSession.disabledHint", value: "Phi starts with a new window. Closing a window may sign you out of some sites.", comment: "Advanced settings - Hint shown when restore-last-session is off, noting session cookies may be cleared when a window closes")
    }

    private var selectedAutoPipMode: Binding<AutoPictureInPictureMode> {
        Binding(
            get: {
                AutoPictureInPictureMode(rawValue: autoPictureInPictureModeRawValue)
                    ?? PhiPreferences.GeneralSettings.loadAutoPictureInPictureMode()
            },
            set: { mode in
                autoPictureInPictureModeRawValue = mode.rawValue
                PhiPreferences.GeneralSettings.saveAutoPictureInPictureMode(mode)
            }
        )
    }

    private var selectedMiniPlayerMode: Binding<SidebarMediaPresentationMode?> {
        Binding(
            get: {
                playerEnabled ? (SidebarMediaPresentationMode(rawValue: presentationModeRawValue) ?? .dynamic) : nil
            },
            set: { mode in
                if let mode {
                    presentationModeRawValue = mode.rawValue
                    playerEnabled = true
                } else {
                    playerEnabled = false
                }
            }
        )
    }

    private var miniPlayerLabel: String {
        NSLocalizedString("settings.advanced.miniPlayer.title", value: "Mini Player",
                          comment: "Advanced settings - Menu for turning Mini Player off or choosing its display mode")
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 24) {
                pageCard
                SitePreviewSectionView()
                tabActionsCard
                browsingCard
                mediaCard
                MV2SupportSectionView()
                DeveloperModeSectionView()
                tinkerCard
                additionalSettingsCard
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 36)
            .padding(.horizontal, 36)
        }
        .themedBackground(PhiPreferences.fixedWindowBackground)
        .frame(width: 680, height: 561)
    }

    private var renameOnDoubleClick: Binding<Bool> {
        Binding(
            get: { doubleClickToRenameTabs && !doubleClickToCloseTabs },
            set: { enabled in
                doubleClickToRenameTabs = enabled
                if enabled && doubleClickToCloseTabs {
                    doubleClickToCloseTabs = false
                }
            }
        )
    }

    private var closeOnDoubleClick: Binding<Bool> {
        Binding(
            get: { doubleClickToCloseTabs },
            set: { enabled in
                // Turning off a pre-upgrade close preference must leave both switches off.
                doubleClickToRenameTabs = false
                doubleClickToCloseTabs = enabled
            }
        )
    }

    private func tabActionToggle(title: String, description: String, isOn: Binding<Bool>, identifier: String) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 13))
                    .themedForeground(.textPrimary)
                Text(description)
                    .font(.system(size: 11))
                    .themedForeground(.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .themedTint(.themeColor)
                .accessibilityLabel(title)
                .accessibilityIdentifier(identifier)
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var tabActionsCard: some View {
        SettingsDetailCard {
            tabActionToggle(
                title: NSLocalizedString("settings.advanced.tabs.doubleClickToRenameToggle", value: "Double-click to rename tabs", comment: "Advanced settings - Toggle for renaming ordinary tabs by double-clicking"),
                description: NSLocalizedString("settings.advanced.tabs.doubleClickToRenameDescription", value: "Double-click a tab to edit its name. In split view, this renames the entire split.", comment: "Advanced settings - Explains what gets renamed when double-clicking a tab or a split pane"),
                isOn: renameOnDoubleClick,
                identifier: "settings.tabs.doubleClickToRename"
            )

            Divider()

            tabActionToggle(
                title: NSLocalizedString("settings.advanced.tabs.doubleClickToCloseToggle", value: "Double-click to close tabs", comment: "Advanced settings - Toggle for closing ordinary tabs by double-clicking; pinned tabs and bookmarks keep their existing double-click actions"),
                description: NSLocalizedString("settings.advanced.tabs.doubleClickToCloseDescription", value: "Double-click a tab to close it. In split view, only the clicked pane closes. Pinned tabs and bookmarks keep their existing double-click actions.", comment: "Advanced settings - Explains individual pane closing and the preserved double-click actions on pinned tabs and bookmarks"),
                isOn: closeOnDoubleClick,
                identifier: "settings.tabs.doubleClickToClose"
            )

            Divider()

            tabActionToggle(
                title: NSLocalizedString("settings.advanced.tabs.directionalClosingToggle", value: "Close tabs by position", comment: "Advanced settings - Toggle for enabling the options to close tabs before or after a tab or tab group"),
                description: NSLocalizedString("settings.advanced.tabs.directionalClosingDescription", value: "Add options to tab and tab group menus to close tabs to the left or right, or above or below in a vertical tab bar.", comment: "Advanced settings - Explains where positional close options appear and how directions follow the tab bar layout"),
                isOn: $directionalTabClosingEnabled,
                identifier: "settings.tabs.directionalClosing"
            )

            Divider()

            tabActionToggle(
                title: NSLocalizedString("settings.advanced.tabs.groupTabsOpenedFromLinksToggle", value: "Group tabs opened from links", comment: "Advanced settings - Toggle for putting a link the user opens in a new tab into a tab group with the page it was opened from"),
                description: NSLocalizedString("settings.advanced.tabs.groupTabsOpenedFromLinksDescription", value: "When you Command-click a link, the new tab goes into a tab group for the page it came from.", comment: "Advanced settings - Explains where the tab goes when the user Command-clicks a link"),
                isOn: $groupTabsOpenedFromLinks,
                identifier: "settings.tabs.groupTabsOpenedFromLinks"
            )
        }
    }

    private var pageCard: some View {
        SettingsDetailCard {
            SettingsDetailRow(NSLocalizedString("settings.advanced.addressBar.showFullURLToggle", value: "Always show full URL", comment: "Advanced settings - Toggle title for always showing full URL in address bar")) {
                Toggle("", isOn: $alwaysShowURLPath)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .themedTint(.themeColor)
            }

            Divider()

            SettingsDetailRow(NSLocalizedString("settings.advanced.tabPreview.showToggle", value: "Show a preview card when hovering over a tab", comment: "Advanced settings - Toggle title for showing custom preview cards when hovering over open tabs")) {
                Toggle("", isOn: $showTabPreviews)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .themedTint(.themeColor)
            }

            Divider()

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(NSLocalizedString("settings.advanced.openTabIndicators.showToggle", value: "Show open tab indicators", comment: "Advanced settings - Toggle title for showing dots on inactive open pinned tabs and bookmarks"))
                        .font(.system(size: 13))
                        .themedForeground(.textPrimary)
                    Text(NSLocalizedString("settings.advanced.openTabIndicators.description", value: "Show a dot on inactive pinned tabs and bookmarks that are currently open.", comment: "Advanced settings - Explains which tabs and bookmarks display the open-state dot"))
                        .font(.system(size: 11))
                        .themedForeground(.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Toggle("", isOn: $showOpenTabIndicators)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .themedTint(.themeColor)
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(NSLocalizedString("settings.advanced.unloadedTabIcons.showToggle", value: "Show unloaded tab indicators", comment: "Advanced settings - Toggle title for marking tabs whose pages are unloaded from memory"))
                        .font(.system(size: 13))
                        .themedForeground(.textPrimary)
                    Text(NSLocalizedString("settings.advanced.unloadedTabIcons.description", value: "Show a dashed outline around tab icons when their pages are unloaded from memory.", comment: "Advanced settings - Explains the dashed outline on icons of tabs whose pages are unloaded from memory"))
                        .font(.system(size: 11))
                        .themedForeground(.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Toggle("", isOn: $showUnloadedTabIndicators)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .themedTint(.themeColor)
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(NSLocalizedString("settings.advanced.keepPinnedTabsLoaded.toggle", value: "Keep pinned tabs loaded", comment: "Advanced settings - Toggle title for keeping opened pinned tabs in memory instead of unloading them to free memory"))
                        .font(.system(size: 13))
                        .themedForeground(.textPrimary)
                    Text(NSLocalizedString("settings.advanced.keepPinnedTabsLoaded.description", value: "Pinned tabs you have opened stay in memory instead of being unloaded to free it.", comment: "Advanced settings - Explains that, while the toggle is on, pinned tabs the user has opened are not unloaded from memory"))
                        .font(.system(size: 11))
                        .themedForeground(.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Toggle("", isOn: $keepPinnedTabsLoaded)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .themedTint(.themeColor)
                    .accessibilityLabel(NSLocalizedString("settings.advanced.keepPinnedTabsLoaded.toggle", value: "Keep pinned tabs loaded", comment: "Advanced settings - Toggle title for keeping opened pinned tabs in memory instead of unloading them to free memory"))
                    .accessibilityIdentifier("settings.tabs.keepPinnedTabsLoaded")
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var browsingCard: some View {
        SettingsDetailCard {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(NSLocalizedString("settings.advanced.restoreLastSession.toggle", value: "Restore last session", comment: "Advanced settings - Row title for the app-level restore-previous-session toggle"))
                        .font(.system(size: 13))
                        .themedForeground(.textPrimary)
                    Text(restoreLastSessionHint)
                        .font(.system(size: 11))
                        .themedForeground(.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Toggle("", isOn: $restoreLastSessionEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .themedTint(.themeColor)
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onChange(of: restoreLastSessionEnabled) { _, newValue in
                SessionRestorePreference.isEnabled = newValue
            }

            Divider()

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(historyRetentionLabel)
                        .font(.system(size: 13))
                        .themedForeground(.textPrimary)
                    Text(historyRetentionHint)
                        .font(.system(size: 11))
                        .themedForeground(.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Picker("", selection: $historyRetention) {
                    ForEach(HistoryRetention.allCases) { retention in
                        Text(retention.displayName).tag(retention)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
                .accessibilityLabel(historyRetentionLabel)
                .accessibilityIdentifier("settings.history.retention")
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onChange(of: historyRetention) { _, newValue in
                HistoryRetentionPreference.value = newValue
            }

            Divider()

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(NSLocalizedString("settings.advanced.highlightLinks.useShortLinksToggle", value: "Shorten links to selected text", comment: "Advanced settings - Toggle that controls whether Copy Link to Highlight generates a short link"))
                        .font(.system(size: 13))
                        .themedForeground(.textPrimary)
                    Text(NSLocalizedString("settings.advanced.highlightLinks.shortLinksDescription", value: "Applies to “Copy Link to Highlight” in the right-click menu. Turn off to copy the full link.", comment: "Advanced settings - Explains where the short-link toggle applies and that disabling it copies the full link to the selected text"))
                        .font(.system(size: 11))
                        .themedForeground(.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Toggle("", isOn: $shortHighlightLinksEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .themedTint(.themeColor)
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var mediaCard: some View {
        SettingsDetailCard {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(miniPlayerLabel)
                        .font(.system(size: 13))
                        .themedForeground(.textPrimary)
                    Text(NSLocalizedString("settings.advanced.sidebarMedia.hint", value: "Control media playing in background tabs from the sidebar.",
                                           comment: "Advanced settings - Description of Mini Player controls in the sidebar for media playing in background tabs"))
                        .font(.system(size: 11))
                        .themedForeground(.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Picker("", selection: selectedMiniPlayerMode) {
                    Text(NSLocalizedString("settings.advanced.miniPlayer.offOption", value: "Off",
                                           comment: "Mini Player display option - Hide the player while media continues playing"))
                        .tag(Optional<SidebarMediaPresentationMode>.none)
                    ForEach([SidebarMediaPresentationMode.dynamic, .alwaysExpanded, .alwaysCompact]) { mode in
                        Text(mode.displayName).tag(Optional(mode))
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
                .accessibilityLabel(miniPlayerLabel)
                .accessibilityIdentifier("settings.sidebarMedia.presentation")
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(NSLocalizedString("settings.advanced.pictureInPicture.title", value: "Auto picture-in-picture", comment: "Advanced settings - Row title for the three-state auto picture-in-picture mode"))
                        .font(.system(size: 13))
                        .themedForeground(.textPrimary)
                    Text(autoPipModeHint(for: selectedAutoPipMode.wrappedValue))
                        .font(.system(size: 11))
                        .themedForeground(.textTertiary)
                }
                Spacer(minLength: 12)
                Picker("", selection: selectedAutoPipMode) {
                    ForEach(AutoPictureInPictureMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var tinkerCard: some View {
        SettingsDetailCard {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(NSLocalizedString("settings.advanced.tinker.title", value: "Tinker", comment: "Advanced settings - Row title for the Tinker panel; the name of the feature that adjusts small interface details"))
                        .font(.system(size: 13))
                        .themedForeground(.textPrimary)
                    Text(NSLocalizedString("settings.advanced.tinker.description", value: "Adjust margins, corners, text sizes, pinned tabs, and header buttons.", comment: "Advanced settings - Description of what the Tinker panel adjusts"))
                        .font(.system(size: 11))
                        .themedForeground(.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button(NSLocalizedString("settings.advanced.tinker.openButton", value: "Open", comment: "Advanced settings - Button that opens the Tinker panel")) {
                    DispatchQueue.main.async { TinkerPanelPresenter.shared.show() }
                }
                .accessibilityIdentifier("settings.tinker.open")
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var additionalSettingsCard: some View {
        SettingsDetailCard {
            Button(action: handleAdditionalBrowserSettingsTap) {
                SettingsDetailRow(NSLocalizedString("settings.advanced.additionalBrowserSettings.title", value: "Additional browser settings", comment: "Advanced settings - Title for always more settings")) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .themedForeground(.textSecondary)
                }
                .contentShape(Rectangle())
                .padding(.vertical, 2)
            }
            .buttonStyle(.plain)
        }
    }

    private func autoPipModeHint(for mode: AutoPictureInPictureMode) -> String {
        switch mode {
        case .off:
            return NSLocalizedString("settings.advanced.pictureInPicture.offDescription", value: "Never pop out automatically; manual picture-in-picture still works", comment: "Advanced settings - Hint for the Off auto picture-in-picture mode")
        case .normal:
            return NSLocalizedString("settings.advanced.pictureInPicture.normalDescription", value: "Pop out playing video when you switch tabs or apps", comment: "Advanced settings - Hint for the Normal auto picture-in-picture mode")
        case .parked:
            return NSLocalizedString("settings.advanced.pictureInPicture.parkAtEdgeDescription", value: "Pop out playing video, parked at the screen edge until you click it", comment: "Advanced settings - Hint for the Park at edge auto picture-in-picture mode")
        }
    }

    private func handleAdditionalBrowserSettingsTap() {
        BrowserWindowControllersManager
            .shared
            .activeWindowController?
            .browserState
            .createTab("chrome://settings")
    }
}

/// Content aware tab preview: a master switch, which sites Phi checks for preview cards
/// and sidebar activity, and whether pinned tabs show a dot for it.
private struct SitePreviewSectionView: View {
    private static let services: [SitePreviewService] = [.gmail, .googleCalendar, .linear, .notion]

    @AppStorage(SitePreviewSiteSettings.enabledKey) private var isEnabled = true
    @AppStorage(SitePreviewSiteSettings.showsDotKey) private var showsDot = true

    var body: some View {
        SettingsDetailCard {
            toggleRow(
                title: NSLocalizedString("settings.advanced.sitePreviews.title", value: "Content aware tab preview", comment: "Advanced settings - Master toggle for content aware tab previews; when on, the per-site toggles (Gmail, Google Calendar, Linear, Notion) appear below it"),
                description: NSLocalizedString("settings.advanced.sitePreviews.description", value: "Show recent items from these sites in the sidebar, and in preview cards when “Show a preview card when hovering over a tab” is on. Phi uses the accounts you are signed in to and never checks a site that is turned off.", comment: "Advanced settings - Explanation under the Content aware tab preview toggle: where site activity shows, that preview cards also need the hover preview card toggle above, and that turning a site off stops all requests to it"),
                isOn: $isEnabled
            )
            .onChange(of: isEnabled) {
                SitePreviewSiteSettings.syncSitesAfterMasterChange(in: .standard)
            }
            if isEnabled {
                ForEach(Self.services, id: \.self) { service in
                    Divider()
                    SitePreviewSiteToggle(service: service)
                }
                Divider()
                toggleRow(
                    title: NSLocalizedString("settings.advanced.sitePreviews.dotToggle", value: "Show activity dots on pinned tabs", comment: "Advanced settings - Toggle title for the red dot on Gmail and Google Calendar pinned tabs"),
                    description: NSLocalizedString("settings.advanced.sitePreviews.dotDescription", value: "Gmail pinned tabs show a red dot for mail from the last hour, and Google Calendar pinned tabs for events in the next hour.", comment: "Advanced settings - Explains when Gmail and Google Calendar pinned tabs show the red activity dot"),
                    isOn: $showsDot
                )
            }
        }
    }

    private func toggleRow(title: String, description: String, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 13))
                    .themedForeground(.textPrimary)
                Text(description)
                    .font(.system(size: 11))
                    .themedForeground(.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .themedTint(.themeColor)
                .accessibilityLabel(title)
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SitePreviewSiteToggle: View {
    let service: SitePreviewService
    @AppStorage private var isOn: Bool

    init(service: SitePreviewService) {
        self.service = service
        _isOn = AppStorage(wrappedValue: true, SitePreviewSiteSettings.fetchesKey(service))
    }

    var body: some View {
        SettingsDetailRow(name) {
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .themedTint(.themeColor)
                .accessibilityLabel(name)
        }
        .onChange(of: isOn) {
            SitePreviewSiteSettings.syncMasterSwitchAfterSiteChange(in: .standard)
        }
    }

    private var name: String {
        switch service {
        case .gmail:
            NSLocalizedString("settings.advanced.sitePreviews.site.gmail", value: "Gmail", comment: "Advanced settings - Content aware tab preview site toggle title")
        case .googleCalendar:
            NSLocalizedString("settings.advanced.sitePreviews.site.googleCalendar", value: "Google Calendar", comment: "Advanced settings - Content aware tab preview site toggle title")
        case .linear:
            NSLocalizedString("settings.advanced.sitePreviews.site.linear", value: "Linear", comment: "Advanced settings - Content aware tab preview site toggle title")
        case .notion:
            NSLocalizedString("settings.advanced.sitePreviews.site.notion", value: "Notion", comment: "Advanced settings - Content aware tab preview site toggle title")
        }
    }
}

/// The MV2 support row's state and actions, kept out of the view so they can
/// be tested against a fake bridge.
///
/// It works like the display language row, plus Cancel: a change that makes
/// the setting differ from the value in effect asks to restart Phi, and while
/// the two differ the row offers a restart. Turning the toggle back to the
/// value in effect asks nothing.
@MainActor
final class MV2SupportSectionModel: ObservableObject {
    /// The restart prompt's buttons. The prompt ends with `.cancel` when no
    /// button ended it, for example because its window closed; that keeps the
    /// change like Restart Later, so Cancel needs a response of its own.
    static let restartResponse = NSApplication.ModalResponse.alertFirstButtonReturn
    static let restartLaterResponse = NSApplication.ModalResponse.alertSecondButtonReturn
    static let cancelResponse = NSApplication.ModalResponse.alertThirdButtonReturn

    /// Set by a change that makes the setting differ from the value in
    /// effect; cleared when the restart prompt ends.
    @Published private(set) var isAskingToRestart = false

    private let setting: MV2SupportSetting
    private let relaunch: @MainActor () -> Void
    private var cancellable: AnyCancellable?

    init(
        setting: MV2SupportSetting = MV2SupportSetting(),
        relaunch: @escaping @MainActor () -> Void = { AppController.relaunchPhiApplication() }
    ) {
        self.setting = setting
        self.relaunch = relaunch
        cancellable = setting.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    var isEnabled: Bool { setting.isEnabled }

    /// Whether to show "Restart Phi to apply this change." under the toggle:
    /// the setting differs from the value in effect and the prompt is not up,
    /// so Cancel never shows it.
    var showsRestartRow: Bool {
        setting.isEnabled != setting.isInEffect && !isAskingToRestart
    }

    /// Stores the toggle's new value at once.
    func setEnabled(_ enabled: Bool) {
        setting.setEnabled(enabled)
        isAskingToRestart = setting.isEnabled != setting.isInEffect
    }

    func restart() {
        relaunch()
    }

    /// Restart Phi relaunches. Cancel writes the value in effect back, which
    /// is the value before the change. Restart Later, or no button, keeps the
    /// change.
    func restartPromptEnded(with response: NSApplication.ModalResponse) {
        isAskingToRestart = false
        switch response {
        case Self.restartResponse:
            relaunch()
        case Self.cancelResponse:
            setEnabled(setting.isInEffect)
        default:
            break
        }
    }
}

/// MV2 support. The toggle stores the setting at once; Phi applies it only
/// after a restart, so this run keeps allowing or refusing MV2 extensions as
/// it did at launch. A change asks to restart, and until Phi restarts the row
/// below the toggle offers a restart.
private struct MV2SupportSectionView: View {
    @StateObject private var model = MV2SupportSectionModel()

    private var title: String {
        NSLocalizedString("settings.advanced.mv2Support.toggle", value: "Allow Manifest V2 extensions", comment: "Advanced settings - Toggle title for allowing extensions built on Manifest V2; a change takes effect after Phi restarts")
    }

    private var restartButtonTitle: String {
        NSLocalizedString("settings.advanced.mv2Support.restartButton", value: "Restart Phi", comment: "Advanced settings - Button that restarts Phi so a change to the Manifest V2 extensions setting takes effect; shown under the toggle and in the restart prompt")
    }

    var body: some View {
        SettingsDetailCard {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 13))
                        .themedForeground(.textPrimary)
                    Text(NSLocalizedString("settings.advanced.mv2Support.description", value: "Turn on support for extensions built on Manifest V2, which Chromium no longer supports. Takes effect when Phi restarts.", comment: "Advanced settings - Description under the Manifest V2 extensions toggle: which extensions it covers and that a change takes effect after Phi restarts"))
                        .font(.system(size: 11))
                        .themedForeground(.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Toggle("", isOn: Binding(
                    get: { model.isEnabled },
                    set: { enabled in
                        model.setEnabled(enabled)
                        if model.isAskingToRestart {
                            promptToRestart()
                        }
                    }
                ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .themedTint(.themeColor)
                    .accessibilityLabel(title)
                    .accessibilityIdentifier("settings.extensions.mv2Support")
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)

            if model.showsRestartRow {
                Divider()

                HStack(alignment: .center, spacing: 12) {
                    Text(NSLocalizedString("settings.advanced.mv2Support.relaunchHint", value: "Restart Phi to apply this change.", comment: "Advanced settings - Shown under the Manifest V2 extensions toggle while a change to it waits for Phi to restart"))
                        .font(.system(size: 11))
                        .themedForeground(.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 12)

                    Button(restartButtonTitle) {
                        model.restart()
                    }
                    .controlSize(.small)
                }
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// Presented like the display language's restart prompt. The alert's
    /// three-button layout puts Restart Later on the left and Cancel and
    /// Restart Phi on the right, with Escape on Cancel and Return on Restart
    /// Phi.
    @MainActor
    private func promptToRestart() {
        let title = model.isEnabled
            ? NSLocalizedString("settings.advanced.mv2Support.restartPrompt.turnOnTitle", value: "Allow Manifest V2 extensions?", comment: "Advanced settings - Title of the prompt shown after the user allows Manifest V2 extensions; the change takes effect only after Phi restarts, and Cancel undoes it")
            : NSLocalizedString("settings.advanced.mv2Support.restartPrompt.turnOffTitle", value: "Turn off Manifest V2 extensions?", comment: "Advanced settings - Title of the prompt shown after the user stops allowing Manifest V2 extensions; the change takes effect only after Phi restarts, and Cancel undoes it")
        let message = model.isEnabled
            ? NSLocalizedString("settings.advanced.mv2Support.restartPrompt.turnOnMessage", value: "Chromium no longer supports Manifest V2, and a future Phi update may drop it.\n\nManifest V2 extensions can block, redirect, or change your requests to the sites they can access, and can run code fetched from the web. A harmful one can do more damage than a newer extension could.\n\nThe change takes effect when Phi restarts.", comment: "Advanced settings - Restart prompt body after the user allows Manifest V2 extensions: the risks, and that the change applies after Phi restarts")
            : NSLocalizedString("settings.advanced.mv2Support.restartPrompt.turnOffMessage", value: "Your Manifest V2 extensions will be turned off when Phi restarts. They stay installed, and come back as you left them if you allow Manifest V2 extensions again.", comment: "Advanced settings - Restart prompt body after the user stops allowing Manifest V2 extensions: they are turned off after Phi restarts but not removed")
        let configuration = PhiAlertAppKitConfiguration(
            title: title,
            message: message,
            icon: .phiAlertIcon,
            leadingAction: PhiAlertAppKitAction(
                NSLocalizedString("settings.advanced.mv2Support.restartPrompt.restartLaterButton", value: "Restart Later", comment: "Advanced settings - Restart prompt button that keeps the change to the Manifest V2 extensions setting and postpones restarting"),
                response: MV2SupportSectionModel.restartLaterResponse
            ),
            secondaryAction: PhiAlertAppKitAction(
                NSLocalizedString("settings.advanced.mv2Support.restartPrompt.cancelButton", value: "Cancel", comment: "Advanced settings - Restart prompt button that undoes the change to the Manifest V2 extensions setting"),
                response: MV2SupportSectionModel.cancelResponse
            ),
            primaryAction: PhiAlertAppKitAction(
                restartButtonTitle,
                role: .primary,
                response: MV2SupportSectionModel.restartResponse
            )
        )

        let model = model
        DispatchQueue.main.async {
            guard let sourceWindow = NSApp.keyWindow ?? NSApp.mainWindow,
                  sourceWindow.isVisible else {
                model.restartPromptEnded(with: .cancel)
                return
            }

            sourceWindow.presentPhiAlert(configuration) { response in
                model.restartPromptEnded(with: response)
            }
        }
    }
}

/// The "Developer mode" master toggle. Turning it OFF is a kill-switch, not
/// just UI hiding: the Developer settings tab disappears and the features it
/// governs shut off with it — agent CDP access and the agent password manager
/// (see `AppController.setDeveloperModeEnabled`). Turning it back on reveals
/// the tab again but re-enables nothing automatically.
private struct DeveloperModeSectionView: View {
    @State private var developerModeEnabled = PhiPreferences.AgentSpaces.developerModeEnabled

    var body: some View {
        SettingsDetailCard {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(NSLocalizedString("settings.advanced.developerMode.enableToggle", value: "Developer mode", comment: "Advanced settings - Toggle title for developer mode; turning it off also disables agent access and the agent password manager"))
                        .font(.system(size: 13))
                        .themedForeground(.textPrimary)
                    hintText
                }
                Spacer(minLength: 12)
                Toggle("", isOn: $developerModeEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .themedTint(.themeColor)
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: developerModeEnabled) { _, newValue in
            // Deferred: applying the change rebuilds the settings window,
            // which closes the window hosting this very view — that must not
            // happen mid view-update.
            DispatchQueue.main.async {
                AppController.shared?.setDeveloperModeEnabled(newValue)
            }
        }
    }

    private var hintText: some View {
        Text(developerModeEnabled
            ? NSLocalizedString("settings.advanced.developerMode.enabledHint", value: "Agent access, permissions, and the password manager live in the Developer tab.", comment: "Advanced settings - Hint under the developer mode toggle pointing at the Developer settings pane")
            : NSLocalizedString("settings.advanced.developerMode.disabledHint", value: "Turning developer mode off turns off agent access and the agent password manager, and revokes every allowed agent and credential approval. An agent that connects later can ask you to turn it back on.", comment: "Advanced settings - Hint under the developer mode toggle explaining the kill-switch behavior, the revoked approvals, and that an agent may request it back"))
            .font(.system(size: 11))
            .themedForeground(.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
