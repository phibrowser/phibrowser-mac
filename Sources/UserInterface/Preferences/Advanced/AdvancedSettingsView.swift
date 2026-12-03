// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import SwiftUI

struct AdvancedSettingsView: View {
    @AppStorage(PhiPreferences.GeneralSettings.alwaysShowURLPath.rawValue)
    private var alwaysShowURLPath: Bool = PhiPreferences.GeneralSettings.alwaysShowURLPath.defaultValue

    @AppStorage(PhiPreferences.GeneralSettings.showTabPreviews.rawValue)
    private var showTabPreviews: Bool = PhiPreferences.GeneralSettings.showTabPreviews.defaultValue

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
                tabActionsCard
                browsingCard
                mediaCard
                MV2SupportSectionView()
                DeveloperModeSectionView()
                additionalSettingsCard
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 36)
            .padding(.horizontal, 36)
        }
        .themedBackground(PhiPreferences.fixedWindowBackground)
        .frame(width: 680, height: 561)
    }

    private var tabActionsCard: some View {
        SettingsDetailCard {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(NSLocalizedString("settings.advanced.tabs.doubleClickToCloseToggle", value: "Double-click to close tabs", comment: "Advanced settings - Toggle for closing ordinary tabs by double-clicking; pinned tabs and bookmarks keep their existing double-click actions"))
                        .font(.system(size: 13))
                        .themedForeground(.textPrimary)
                    Text(NSLocalizedString("settings.advanced.tabs.doubleClickToCloseDescription", value: "Double-click a tab to close it. In split view, only the clicked pane closes. Pinned tabs and bookmarks keep their existing double-click actions.", comment: "Advanced settings - Explains individual pane closing and the preserved double-click actions on pinned tabs and bookmarks"))
                        .font(.system(size: 11))
                        .themedForeground(.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Toggle("", isOn: $doubleClickToCloseTabs)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .themedTint(.themeColor)
                    .accessibilityLabel(NSLocalizedString("settings.advanced.tabs.doubleClickToCloseToggle", value: "Double-click to close tabs", comment: "Advanced settings - Toggle for closing ordinary tabs by double-clicking; pinned tabs and bookmarks keep their existing double-click actions"))
                    .accessibilityIdentifier("settings.tabs.doubleClickToClose")
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(NSLocalizedString("settings.advanced.tabs.directionalClosingToggle", value: "Close tabs by position", comment: "Advanced settings - Toggle for enabling the options to close tabs before or after a tab or tab group"))
                        .font(.system(size: 13))
                        .themedForeground(.textPrimary)
                    Text(NSLocalizedString("settings.advanced.tabs.directionalClosingDescription", value: "Add options to tab and tab group menus to close tabs to the left or right, or above or below in a vertical tab bar.", comment: "Advanced settings - Explains where positional close options appear and how directions follow the tab bar layout"))
                        .font(.system(size: 11))
                        .themedForeground(.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Toggle("", isOn: $directionalTabClosingEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .themedTint(.themeColor)
                    .accessibilityLabel(NSLocalizedString("settings.advanced.tabs.directionalClosingToggle", value: "Close tabs by position", comment: "Advanced settings - Toggle for enabling the options to close tabs before or after a tab or tab group"))
                    .accessibilityIdentifier("settings.tabs.directionalClosing")
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(NSLocalizedString("settings.advanced.tabs.groupTabsOpenedFromLinksToggle", value: "Group tabs opened from links", comment: "Advanced settings - Toggle for putting a link the user opens in a new tab into a tab group with the page it was opened from"))
                        .font(.system(size: 13))
                        .themedForeground(.textPrimary)
                    Text(NSLocalizedString("settings.advanced.tabs.groupTabsOpenedFromLinksDescription", value: "When you Command-click a link, the new tab goes into a tab group for the page it came from.", comment: "Advanced settings - Explains where the tab goes when the user Command-clicks a link"))
                        .font(.system(size: 11))
                        .themedForeground(.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Toggle("", isOn: $groupTabsOpenedFromLinks)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .themedTint(.themeColor)
                    .accessibilityLabel(NSLocalizedString("settings.advanced.tabs.groupTabsOpenedFromLinksToggle", value: "Group tabs opened from links", comment: "Advanced settings - Toggle for putting a link the user opens in a new tab into a tab group with the page it was opened from"))
                    .accessibilityIdentifier("settings.tabs.groupTabsOpenedFromLinks")
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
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
        SpaceSessionControllersManager
            .shared
            .activeWindowController?
            .browserState
            .createTab("chrome://settings")
    }
}

/// MV2 support. The toggle stores the setting at once; Phi applies it only
/// after a restart, so this run keeps allowing or refusing MV2 extensions as
/// it did at launch.
private struct MV2SupportSectionView: View {
    @StateObject private var setting = MV2SupportSetting()

    private var title: String {
        NSLocalizedString("settings.advanced.mv2Support.toggle", value: "Allow Manifest V2 extensions", comment: "Advanced settings - Toggle title for allowing extensions built on Manifest V2; a change takes effect after Phi restarts")
    }

    var body: some View {
        SettingsDetailCard {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 13))
                        .themedForeground(.textPrimary)
                    Text(NSLocalizedString("settings.advanced.mv2Support.description", value: "For extensions built on Manifest V2, which Chromium no longer supports. Applies after Phi restarts.", comment: "Advanced settings - Description under the Manifest V2 extensions toggle: which extensions it covers and that a change takes effect after Phi restarts"))
                        .font(.system(size: 11))
                        .themedForeground(.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Toggle("", isOn: Binding(
                    get: { setting.isEnabled },
                    set: { setting.setEnabled($0) }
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
