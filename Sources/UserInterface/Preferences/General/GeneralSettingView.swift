// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import PostHog
import SwiftUI

enum AppLanguageAnalytics {
    static func changeProperties(
        from oldValue: AppLanguagePreference,
        to newValue: AppLanguagePreference
    ) -> [String: String] {
        [
            "from": oldValue.storageValue,
            "to": newValue.storageValue,
        ]
    }
}

enum NewTabBehaviour: String, CaseIterable, Identifiable {
    case newTabPage
    case omnibox
    
    var id: String { rawValue }
    
    var displayName: String {
        switch self {
        case .newTabPage:
            return NSLocalizedString("settings.general.newTabShortcut.newTabPageOption", value: "New Tab Page", comment: "General settings - Option to open New Tab Page when pressing ⌘+T")
        case .omnibox:
            return NSLocalizedString("settings.general.newTabShortcut.addressBarOption", value: "Omnibox", comment: "General settings - Option to open Omnibox search when pressing ⌘+T")
        }
    }
}

struct GeneralSettingView: View {
    @ObservedObject private var settingsPresentation = SettingsPresentationState.shared
    /// Bumped when a companion app connects or quits. Reading it in `body`
    /// re-runs `body`, which re-reads Folio's flag.
    @State private var companionRevision = 0

    var body: some View {
        let _ = companionRevision
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 24) {
                LanguageSectionView()
                if !settingsPresentation.openedFromIncognito {
                    ThemeSectionView()
                }
                AppearanceSectionView()
                BrowsingSectionView()
                if SaveForLaterService.featureEnabled {
                    SaveForLaterSectionView()
                }
                ProfileSectionView()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 36)
            .padding(.horizontal, 36)
        }
        .themedBackground(PhiPreferences.fixedWindowBackground)
        .frame(width: 680, height: 561)
        // The Folio app connecting or quitting flips Folio while Settings is
        // open (see SaveForLaterService.featureEnabled).
        .onReceive(NotificationCenter.default.publisher(for: .agentCompanionsDidChange)) { _ in
            companionRevision += 1
        }
    }
}

private struct ThemeSectionView: View {
    @ObservedObject private var spaceManager = SpaceManager.shared

    @AppStorage(PhiPreferences.ThemeSettings.selectionTintEnabled.rawValue)
    private var selectionTintEnabled: Bool = true

    /// With multiple Spaces, edit each Space's colors in the Spaces pane.
    private var themeEditingLocked: Bool {
        spaceManager.userSpaces.count > 1
    }

    var body: some View {
        GeneralSectionView(title: NSLocalizedString("settings.general.theme.sectionTitle", value: "Theme", comment: "General settings - Theme section title")) {
            GeneralContainerView {
                VStack(spacing: 0) {
                    ThemeColorSettingsRow(
                        spaceId: spaceManager.currentDefaultSpaceId,
                        title: NSLocalizedString("settings.general.theme.colorTitle", value: "Color", comment: "General settings - Theme color row title")
                    )
                    .id(spaceManager.currentDefaultSpaceId)
                    .disabled(themeEditingLocked)
                    .opacity(themeEditingLocked ? 0.4 : 1.0)

                    if themeEditingLocked {
                        Divider()
                        editInSpacesHintRow
                    }

                    Divider()

                    GeneralRowView(title: NSLocalizedString("settings.general.theme.webSelectionTintToggle", value: "Apply theme to text selection on web pages", comment: "General settings - Toggle title for tinting ::selection on third-party pages with the window theme accent")) {
                        Toggle("", isOn: $selectionTintEnabled)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .themedTint(.themeColor)
                    }
                }
            }
        }
    }

    /// Shown while the theme rows are locked: says why and jumps
    /// to the pane where per-Space themes are edited.
    private var editInSpacesHintRow: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(NSLocalizedString("settings.general.theme.perSpaceCustomizationHint", value: "You have more than one Space, so each Space sets its own color and opacity.", comment: "General settings - Hint shown when the theme color/opacity rows are locked because multiple Spaces exist"))
                .font(.system(size: 11))
                .themedForeground(.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            Button {
                AppController.shared?.showSettings(pane: .spaces)
            } label: {
                Text(NSLocalizedString("settings.general.pinnedTabScope.openSpacesSettingsLink", value: "Edit in Spaces settings\u{2026}", comment: "General settings - Link that jumps to the Spaces settings pane"))
                    .font(.system(size: 12))
                    .foregroundStyle(Color.accentColor)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct AppearanceSectionView: View {
    @AppStorage(PhiPreferences.GeneralSettings.edgeToEdgeWebContent.rawValue)
    private var edgeToEdgeWebContent = PhiPreferences.GeneralSettings.edgeToEdgeWebContent.defaultValue

    @AppStorage(PhiPreferences.GeneralSettings.layoutModeKey)
    private var layoutModeRawValue: String = PhiPreferences.GeneralSettings.loadLayoutMode().rawValue

    @AppStorage(PhiPreferences.ThemeSettings.userAppearanceChoice.rawValue)
    private var selectedAppearance: UserAppearanceChoice = .system

    @AppStorage(PhiPreferences.GeneralSettings.interfaceTextSizeKey)
    private var interfaceTextSize: InterfaceTextSize = .standard

    @State private var showAdaptiveDarkModeSites = false

    @AppStorage(Tinker.Key.pageMargin.rawValue) private var tinkerPageMargin: Int?
    @AppStorage(Tinker.Key.fullScreenWithoutMargin.rawValue) private var tinkerFullScreenWithoutMargin = false
    @AppStorage(Tinker.Key.sidebarTextSize.rawValue) private var tinkerSidebarTextSize: Int?
    @AppStorage(Tinker.Key.addressBarTextSize.rawValue) private var tinkerAddressBarTextSize: Int?
    @AppStorage(Tinker.Key.omniboxTextSize.rawValue) private var tinkerOmniboxTextSize: Int?

    private var textSizeOverrideNote: String? {
        // Comfortable has no sidebar, and Performance no address bar of its own.
        let layoutMode = LayoutMode(rawValue: layoutModeRawValue)
        let overridden = [
            (layoutMode == .comfortable ? nil : tinkerSidebarTextSize, TinkerView.sidebarTitle),
            (layoutMode == .performance ? nil : tinkerAddressBarTextSize, TinkerView.addressBarTitle),
            (tinkerOmniboxTextSize, TinkerView.omniboxTitle),
        ].filter { $0.0 != nil }.map(\.1)
        guard !overridden.isEmpty else { return nil }
        return String(
            format: NSLocalizedString("settings.general.appearance.textSize.overridden", value: "Overridden in Tinker for: %@", comment: "General settings - Tooltip of the warning mark on Text size: some parts of the browser use their own size set in the Tinker panel; %@ is a comma-separated list of them, such as Sidebar, Omnibox"),
            overridden.joined(separator: ", ")
        )
    }

    private var edgeToEdgeOverrideNote: String? {
        if tinkerPageMargin != nil {
            return NSLocalizedString("settings.general.appearance.edgeToEdgeWebContent.overriddenByMargin", value: "Overridden by “Page margin” in Tinker", comment: "General settings - Tooltip of the warning mark on Edge-to-edge content: the Page margin slider in the Tinker panel decides instead")
        }
        if tinkerFullScreenWithoutMargin && !edgeToEdgeWebContent {
            return NSLocalizedString("settings.general.appearance.edgeToEdgeWebContent.overriddenInFullScreen", value: "Overridden in full screen by “No margin in full screen” in Tinker", comment: "General settings - Tooltip of the warning mark on Edge-to-edge content: a switch in the Tinker panel turns it on in full screen only")
        }
        return nil
    }

    private var interfaceTitleSize: Binding<Double> {
        Binding(
            get: { Double(interfaceTextSize.titleSize) },
            set: { PhiPreferences.GeneralSettings.saveInterfaceTextSize(InterfaceTextSize(titleSize: Int($0.rounded()))) }
        )
    }

    private var selectedLayoutMode: Binding<LayoutMode> {
        Binding(
            get: { LayoutMode(rawValue: layoutModeRawValue) ?? PhiPreferences.GeneralSettings.loadLayoutMode() },
            set: { mode in
                layoutModeRawValue = mode.rawValue
                PhiPreferences.GeneralSettings.saveLayoutMode(mode)
            }
        )
    }

    var body: some View {
        GeneralSectionView(title: NSLocalizedString("settings.general.appearance.sectionTitle", value: "Appearance", comment: "General settings - Appearance section title")) {
            GeneralContainerView {
                GeneralRowView(title: NSLocalizedString("settings.general.layoutMode.title", value: "Layout mode", comment: "General settings - Layout mode row title"), alignment: .top) {
                    HStack(spacing: 16) {
                        ForEach(LayoutMode.allCases) { mode in
                            GeneralSttingCardView(
                                image: Image(layoutImageResource(for: mode)),
                                action: { selectedLayoutMode.wrappedValue = mode },
                                selected: selectedLayoutMode.wrappedValue == mode,
                                title: mode.displayName
                            )
                        }
                    }
                }

                Divider()

                GeneralRowView(title: NSLocalizedString("settings.general.appearance.title", value: "Color appearance", comment: "General settings - Color appearance row title"), alignment: .top) {
                    HStack(spacing: 16) {
                        ForEach(UserAppearanceChoice.allCases, id: \.self) { choice in
                            GeneralSttingCardView(
                                image: Image(appearanceImageName(for: choice)),
                                action: {
                                    selectedAppearance = choice
                                    ThemeManager.shared.setUserAppearanceChoice(choice)
                                },
                                selected: selectedAppearance == choice,
                                title: choice.localizedName
                            )
                        }
                    }
                }

                Divider()

                GeneralRowView(
                    title: NSLocalizedString(
                        "settings.general.appearance.adaptiveDarkMode",
                        value: "Adaptive Tint",
                        comment: "General settings - Row title for the feature that darkens websites without a dark appearance of their own while Phi is dark"
                    ),
                    subtitle: NSLocalizedString(
                        "settings.general.appearance.adaptiveDarkMode.description",
                        value: "When Phi is dark, tint websites that don't have a dark appearance of their own to match. Choose which websites, or change it for a site from the address bar menu.",
                        comment: "General settings - Description below the Adaptive Tint row"
                    )
                ) {
                    Button(NSLocalizedString(
                        "settings.general.appearance.adaptiveDarkMode.websites",
                        value: "Websites…",
                        comment: "General settings - Button that opens the list of websites Adaptive Tint applies to"
                    )) {
                        showAdaptiveDarkModeSites = true
                    }
                    .sheet(isPresented: $showAdaptiveDarkModeSites) {
                        AdaptiveDarkModeSitesSheet()
                    }
                }

                Divider()

                GeneralRowView(
                    title: NSLocalizedString(
                        "settings.general.appearance.textSize",
                        value: "Text size",
                        comment: "General settings - Row title for choosing the text size of tabs, bookmarks, the address bar and the Omnibox"
                    ),
                    subtitle: NSLocalizedString(
                        "settings.general.appearance.textSize.description",
                        value: "Changes text in tabs, bookmarks, the address bar and the Omnibox. Web pages aren't affected.",
                        comment: "General settings - Description below the text size slider: which parts of the browser it changes, and that web pages keep their own size"
                    ),
                    overrideNote: textSizeOverrideNote
                ) {
                    Slider(
                        value: interfaceTitleSize,
                        in: Double(InterfaceTextSize.titleSizeRange.lowerBound)...Double(InterfaceTextSize.titleSizeRange.upperBound),
                        step: 1
                    ) {
                        Text(NSLocalizedString(
                            "settings.general.appearance.textSize",
                            value: "Text size",
                            comment: "General settings - Row title for choosing the text size of tabs, bookmarks, the address bar and the Omnibox"
                        ))
                    } minimumValueLabel: {
                        Image(systemName: "textformat.size.smaller")
                            .foregroundStyle(.secondary)
                    } maximumValueLabel: {
                        Image(systemName: "textformat.size.larger")
                            .foregroundStyle(.secondary)
                    }
                    .labelsHidden()
                    .themedTint(.themeColor)
                    .frame(width: 200)
                }

                Divider()

                GeneralRowView(
                    title: NSLocalizedString(
                        "settings.general.appearance.edgeToEdgeWebContent",
                        value: "Edge-to-edge content",
                        comment: "General settings - Toggle removing outer page margins while keeping the normal Comfortable top layout; full screen also removes rounded corners"
                    ),
                    subtitle: NSLocalizedString(
                        "settings.general.appearance.edgeToEdgeWebContent.description",
                        value: "Remove margins around web content.",
                        comment: "General settings - Description below the edge-to-edge content toggle"
                    ),
                    overrideNote: edgeToEdgeOverrideNote
                ) {
                    Toggle("", isOn: $edgeToEdgeWebContent)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .themedTint(.themeColor)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .appearanceDidChange)) { _ in
            selectedAppearance = ThemeManager.shared.userAppearanceChoice
        }
    }

    private func layoutImageResource(for mode: LayoutMode) -> ImageResource {
        switch mode {
        case .performance:
            return .tabLayoutPerformance
        case .balanced:
            return .tabLayoutBalanced
        case .comfortable:
            return .tabLayoutComfortable
        }
    }

    private func appearanceImageName(for choice: UserAppearanceChoice) -> String {
        switch choice {
        case .system:
            return "appearance-system"
        case .light:
            return "appearance-light"
        case .dark:
            return "appearance-dark"
        }
    }
}

private struct LanguageSectionView: View {
    @State private var selection = PhiPreferences.GeneralSettings.loadAppLanguagePreference()
    @State private var repairedStoredLanguage = false
    @State private var hasPreparedStoredLanguage = false

    private var requiresRelaunch: Bool {
        selection != PhiPreferences.GeneralSettings.appLanguagePreferenceAtLaunch
            || repairedStoredLanguage
    }

    var body: some View {
        GeneralSectionView(
            title: NSLocalizedString(
                "settings.general.language.sectionTitle",
                value: "Language",
                comment: "General settings - Language section title"
            )
        ) {
            GeneralContainerView {
                GeneralRowView(
                    title: NSLocalizedString(
                        "settings.general.language.displayLanguageTitle",
                        value: "Display language",
                        comment: "General settings - Row title for choosing Phi's native interface language"
                    )
                ) {
                    Picker("", selection: $selection) {
                        Text(
                            NSLocalizedString(
                                "settings.general.language.systemDefaultOption",
                                value: "System Default",
                                comment: "General settings - Language option that follows macOS, including its per-app language preference"
                            )
                        )
                        .tag(AppLanguagePreference.system)

                        Divider()

                        ForEach(SupportedAppLanguage.pickerOrder) { language in
                            Text(language.displayName)
                                .tag(AppLanguagePreference.language(language))
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                }

                if requiresRelaunch {
                    Divider()

                    HStack(alignment: .center, spacing: 12) {
                        Text(
                            NSLocalizedString(
                                "settings.general.language.relaunchHint",
                                value: "Restart Phi to apply this language.",
                                comment: "General settings - Hint shown after changing the display language explaining that a restart is required"
                            )
                        )
                        .font(.system(size: 11))
                        .themedForeground(.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)

                        Spacer(minLength: 12)

                        Button(
                            NSLocalizedString(
                                "settings.general.language.restartButton",
                                value: "Restart Phi",
                                comment: "General settings - Button to restart Phi and apply the selected display language"
                            ),
                            action: promptToRestartApplication
                        )
                        .controlSize(.small)
                    }
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .onAppear {
            guard !hasPreparedStoredLanguage else { return }
            hasPreparedStoredLanguage = true
            repairedStoredLanguage = PhiPreferences.GeneralSettings.saveAppLanguagePreference(
                selection
            )
            if repairedStoredLanguage {
                SentinelLanguagePreferenceSync.publish(selection)
            }
        }
        .onChange(of: selection) { oldValue, newValue in
            guard oldValue != newValue else { return }
            PostHogSDK.shared.capture(
                "language_changed",
                properties: AppLanguageAnalytics.changeProperties(
                    from: oldValue,
                    to: newValue
                )
            )
            PhiPreferences.GeneralSettings.saveAppLanguagePreference(newValue)
            SentinelLanguagePreferenceSync.publish(newValue)
            if newValue != PhiPreferences.GeneralSettings.appLanguagePreferenceAtLaunch {
                promptToRestartApplication()
            }
        }
    }

    @MainActor
    private func promptToRestartApplication() {
        let configuration = PhiAlertAppKitConfiguration(
            title: NSLocalizedString(
                "settings.general.language.restartPrompt.title",
                value: "Restart Phi?",
                comment: "General settings - Confirmation title shown after selecting a display language that differs from the currently applied language"
            ),
            message: NSLocalizedString(
                "settings.general.language.restartPrompt.message",
                value: "The selected language will take effect after Phi restarts. Restart now?",
                comment: "General settings - Confirmation message explaining that the newly selected display language requires a restart"
            ),
            secondaryAction: PhiAlertAppKitAction(
                NSLocalizedString(
                    "settings.general.language.restartPrompt.notNowButton",
                    value: "Not Now",
                    comment: "General settings - Button that postpones restarting after changing the display language"
                ),
                response: .alertSecondButtonReturn
            ),
            primaryAction: PhiAlertAppKitAction(
                NSLocalizedString(
                    "settings.general.language.restartButton",
                    value: "Restart Phi",
                    comment: "General settings - Button to restart Phi and apply the selected display language"
                ),
                role: .primary,
                response: .alertFirstButtonReturn
            )
        )

        DispatchQueue.main.async {
            guard let sourceWindow = NSApp.keyWindow ?? NSApp.mainWindow,
                  sourceWindow.isVisible else { return }

            sourceWindow.presentPhiAlert(configuration) { response in
                guard response == .alertFirstButtonReturn else { return }
                AppController.relaunchPhiApplication()
            }
        }
    }
}

private struct BrowsingSectionView: View {
    @AppStorage(PhiPreferences.GeneralSettings.openNewTabPageOnCmdT.rawValue)
    private var openNewTabPageOnCmdT: Bool = PhiPreferences.GeneralSettings.openNewTabPageOnCmdT.defaultValue

    @AppStorage(PhiPreferences.GeneralSettings.newTabsAtTop.rawValue)
    private var newTabsAtTop: Bool = PhiPreferences.GeneralSettings.newTabsAtTop.defaultValue

    @AppStorage(PhiPreferences.GeneralSettings.layoutModeKey)
    private var layoutModeRawValue: String = PhiPreferences.GeneralSettings.loadLayoutMode().rawValue

    @AppStorage(PhiPreferences.GeneralSettings.sidebarPositionKey)
    private var sidebarPosition = SidebarPosition.left.rawValue

    @AppStorage(PhiPreferences.GeneralSettings.sidebarSpaceStripPositionKey)
    private var spaceStripPosition = SidebarSpaceStripPosition.top.rawValue

    private var isTraditionalLayout: Bool {
        (LayoutMode(rawValue: layoutModeRawValue) ?? PhiPreferences.GeneralSettings.loadLayoutMode()).isTraditional
    }

    private var selectedBehavior: Binding<NewTabBehaviour> {
        Binding(
            get: { openNewTabPageOnCmdT ? .newTabPage : .omnibox },
            set: { openNewTabPageOnCmdT = ($0 == .newTabPage) }
        )
    }

    var body: some View {
        GeneralSectionView(title: NSLocalizedString("settings.general.browsing.sectionTitle", value: "Browsing", comment: "General settings - Browsing section title")) {
            GeneralContainerView {
                GeneralRowView(
                    title: NSLocalizedString("settings.general.newTabShortcut.title", value: "New tab behavior", comment: "General settings - Row title for configuring new tab behavior"),
                    alignment: .top
                ) {
                    HStack(spacing: 16) {
                        ForEach(NewTabBehaviour.allCases) { behavior in
                            GeneralSttingCardView(
                                image: Image(newTabImageName(for: behavior)),
                                action: { selectedBehavior.wrappedValue = behavior },
                                selected: selectedBehavior.wrappedValue == behavior,
                                title: behavior.displayName
                            )
                        }
                    }
                }

                Divider()

                GeneralRowView(
                    title: NSLocalizedString("settings.general.newTabPosition.title", value: "Open new tabs", comment: "General settings - Row title for choosing where new tabs are placed in the sidebar tab list"),
                    alignment: .top
                ) {
                    HStack(spacing: 16) {
                        ForEach(NewTabPosition.allCases) { position in
                            GeneralSttingCardView(
                                image: Image(position.imageName),
                                action: { newTabsAtTop = (position == .top) },
                                selected: (newTabsAtTop ? NewTabPosition.top : .bottom) == position,
                                title: position.displayName
                            )
                        }
                    }
                }

                Divider()

                GeneralRowView(
                    title: NSLocalizedString("settings.general.sidebarPosition.title", value: "Sidebar position", comment: "General settings - Side of the window containing vertical tabs"),
                    alignment: .top
                ) {
                    HStack(spacing: 16) {
                        ForEach(SidebarPosition.allCases, id: \.self) { position in
                            GeneralSttingCardView(
                                image: Image(sidebarPositionImageName(for: position)),
                                action: { sidebarPosition = position.rawValue },
                                selected: sidebarPosition == position.rawValue,
                                title: sidebarPositionTitle(for: position)
                            )
                        }
                    }
                    .disabled(isTraditionalLayout)
                }

                Divider()

                GeneralRowView(
                    title: NSLocalizedString("settings.general.spaceSwitcherPosition.title", value: "Sidebar Space switcher position", comment: "Appearance setting for the placement of the Space switcher in the sidebar"),
                    alignment: .top
                ) {
                    HStack(spacing: 16) {
                        ForEach([SidebarSpaceStripPosition.top, .bottom], id: \.self) { position in
                            GeneralSttingCardView(
                                image: Image(spaceSwitcherImageName(for: position)),
                                action: { spaceStripPosition = position.rawValue },
                                selected: spaceStripPosition == position.rawValue,
                                title: spaceSwitcherTitle(for: position)
                            )
                        }
                    }
                    .disabled(isTraditionalLayout)
                }
            }
        }
    }

    private func sidebarPositionTitle(for position: SidebarPosition) -> String {
        switch position {
        case .left:
            return NSLocalizedString("settings.general.sidebarPosition.left", value: "Left", comment: "General settings - Left sidebar position")
        case .right:
            return NSLocalizedString("settings.general.sidebarPosition.right", value: "Right", comment: "General settings - Right sidebar position")
        }
    }

    private func sidebarPositionImageName(for position: SidebarPosition) -> String {
        switch position {
        case .left:
            return "sidebar-position-left"
        case .right:
            return "sidebar-position-right"
        }
    }

    private func spaceSwitcherTitle(for position: SidebarSpaceStripPosition) -> String {
        switch position {
        case .top:
            return NSLocalizedString("settings.general.spaceSwitcherPosition.top", value: "Top", comment: "Appearance option: show the sidebar Space switcher at the top")
        case .bottom:
            return NSLocalizedString("settings.general.spaceSwitcherPosition.bottom", value: "Bottom", comment: "Appearance option: place the Space switcher at the bottom of the sidebar")
        }
    }

    private func spaceSwitcherImageName(for position: SidebarSpaceStripPosition) -> String {
        switch position {
        case .top:
            return "space-switcher-top"
        case .bottom:
            return "space-switcher-bottom"
        }
    }

    private func newTabImageName(for behavior: NewTabBehaviour) -> String {
        switch behavior {
        case .newTabPage:
            return "newtab-ntp"
        case .omnibox:
            return "newtab-omibar"
        }
    }
}

private enum NewTabPosition: CaseIterable, Identifiable {
    case top
    case bottom

    var id: Self { self }

    var displayName: String {
        switch self {
        case .top:
            return NSLocalizedString("settings.general.newTabPosition.topOption", value: "At the top", comment: "General settings - Option to place new tabs at the top of the sidebar tab list")
        case .bottom:
            return NSLocalizedString("settings.general.newTabPosition.bottomOption", value: "At the bottom", comment: "General settings - Option to place new tabs at the bottom of the sidebar tab list")
        }
    }

    var imageName: String {
        switch self {
        case .top:
            return "newtab-top"
        case .bottom:
            return "newtab-bottom"
        }
    }
}

/// The sole profile's browser settings, inlined so a single-profile user never
/// needs the Profiles pane. Mirrors the Theme section's per-Space behavior:
/// once more profiles exist each one carries its own settings, so the section
/// collapses to a hint that jumps to the Profiles pane.
private struct SaveForLaterSectionView: View {
    @State private var folderPath: String = PhiPreferences.SaveForLater.globalFolderPath
    @State private var autoSaveOnSiteActions = PhiPreferences.SaveForLater.autoSaveOnSiteActions

    private var autoSaveBinding: Binding<Bool> {
        Binding(
            get: { autoSaveOnSiteActions },
            set: { newValue in
                autoSaveOnSiteActions = newValue
                PhiPreferences.SaveForLater.autoSaveOnSiteActions = newValue
                SaveForLaterService.broadcastArmedState()
            }
        )
    }

    var body: some View {
        GeneralSectionView(title: NSLocalizedString("settings.general.folio.sectionTitle", value: "Folio", comment: "General settings - Folio section title")) {
            VStack(alignment: .leading, spacing: 8) {
                GeneralContainerView {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(NSLocalizedString("settings.general.folio.folderTitle", value: "Save pages to", comment: "General settings - Row title for the folder saved pages are written into"))
                                .font(.system(size: 13))
                                .themedForeground(.textPrimary)
                            Text(NSLocalizedString("settings.general.folio.folderHint", value: "Each save writes a markdown article and a webpage copy side by side. Profiles can override this folder in their own settings.", comment: "General settings - Hint under the Folio folder row describing the saved file pair and the per-profile override"))
                                .font(.system(size: 11))
                                .themedForeground(.textTertiary)
                        }
                        Spacer(minLength: 12)
                        Button {
                            chooseFolder()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "folder.fill")
                                    .font(.system(size: 12))
                                    .themedForeground(.textSecondary)
                                Text((folderPath as NSString).lastPathComponent)
                                    .font(.system(size: 13))
                                    .themedForeground(.textPrimary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.primary.opacity(0.06))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    // The row exists only while the remote flag is on — the
                    // flag is the rollout gate and kill switch for the whole
                    // auto-trigger machinery.
                    if SaveForLaterService.autoTriggerFlagEnabled {
                        Divider()

                        HStack(alignment: .center, spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(NSLocalizedString("settings.general.folio.autoSaveToggle", value: "Save when you like or bookmark on supported sites", comment: "General settings - Toggle title for the site-action auto-save: liking or bookmarking on supported sites also saves the page"))
                                    .font(.system(size: 13))
                                    .themedForeground(.textPrimary)
                                Text(NSLocalizedString("settings.general.folio.autoSaveHint", value: "Liking a YouTube video or bookmarking on X, Reddit, or Stack Overflow also saves that page here. Everything stays on this Mac.", comment: "General settings - Hint under the site-action auto-save toggle naming the supported sites and the local-only behavior"))
                                    .font(.system(size: 11))
                                    .themedForeground(.textTertiary)
                                // The sites themselves are the extension's
                                // rules corpus, so the per-site switches
                                // live on its page; this is the way in.
                                Button(NSLocalizedString("settings.general.folio.autoSaveSites", value: "Choose sites…", comment: "General settings - Button under the site-action auto-save toggle that opens the page listing each supported site with its own switch")) {
                                    SaveForLaterService.openAutoSaveSites()
                                }
                                .buttonStyle(.link)
                                .font(.system(size: 11))
                                .disabled(!PhiPreferences.SaveForLater.autoSaveOnSiteActions)
                            }
                            Spacer(minLength: 12)
                            Toggle("", isOn: autoSaveBinding)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.mini)
                                .themedTint(.themeColor)
                        }
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = NSLocalizedString("settings.general.folio.chooseButton", value: "Choose", comment: "General settings - Folio folder picker confirm button")
        panel.message = NSLocalizedString("settings.general.folio.pickerMessage", value: "Choose where saved pages are stored.", comment: "General settings - Folio folder picker message")
        panel.directoryURL = URL(fileURLWithPath: folderPath, isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        PhiPreferences.SaveForLater.globalFolderPath = url.path
        folderPath = PhiPreferences.SaveForLater.globalFolderPath
    }
}

private struct ProfileSectionView: View {
    @ObservedObject private var profileManager = ProfileManager.shared

    /// Counts only user-assignable profiles: the agent's auto-created fallback
    /// profile belongs to the agent and must not push a single-profile user
    /// into the "more than one profile" hint.
    private var hasMultipleProfiles: Bool {
        profileManager.userAssignableProfiles.count > 1
    }

    private var soleProfileId: String {
        profileManager.userAssignableProfiles.first?.profileId ?? LocalStore.defaultProfileId
    }

    var body: some View {
        GeneralSectionView(title: NSLocalizedString("settings.general.profile.sectionTitle", value: "Profile", comment: "General settings - Profile section title")) {
            if hasMultipleProfiles {
                GeneralContainerView {
                    editInProfilesHintRow
                }
            } else {
                ProfileDetailSettingsView(profileId: soleProfileId, showsFolioFolder: false)
            }
        }
        .onAppear {
            profileManager.refresh()
        }
    }

    /// Shown instead of the inline settings once several profiles exist: says
    /// why and jumps to the pane where each profile is edited on its own.
    private var editInProfilesHintRow: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(NSLocalizedString("settings.general.profile.multipleProfilesHint", value: "You have more than one profile, so each profile manages its own settings.", comment: "General settings - Hint shown in place of the inline profile settings because multiple profiles exist"))
                .font(.system(size: 11))
                .themedForeground(.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            Button {
                AppController.shared?.showSettings(pane: .profiles)
            } label: {
                Text(NSLocalizedString("settings.general.profile.openProfilesSettingsLink", value: "Edit in Profiles settings\u{2026}", comment: "General settings - Link that jumps to the Profiles settings pane"))
                    .font(.system(size: 12))
                    .foregroundStyle(Color.accentColor)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct GeneralSectionView<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.system(size: 12))
                .themedForeground(.textSecondary)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct GeneralContainerView<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .padding(.horizontal, 12)
        .themedBackground(.settingItemBackground)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .themedStroke(.border)
        }
    }
}

private struct GeneralRowView<Accessory: View>: View {
    let title: String
    var subtitle: String? = nil
    /// Shown by a warning mark while Tinker overrides the setting.
    var overrideNote: String? = nil
    var alignment: VerticalAlignment = .center
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(alignment: alignment, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.system(size: 13))
                        .themedForeground(.textPrimary)
                    if let overrideNote {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.yellow)
                            .accessibilityLabel(overrideNote)
                            .customTooltip(overrideNote)
                    }
                }
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .themedForeground(.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            accessory
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#Preview {
    GeneralSettingView()
}
