// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import Foundation

extension UserDefaults {
    /// Returns the Bool for `key`, falling back to `default` when the key has never been set.
    func bool(forKey key: String, default defaultValue: Bool) -> Bool {
        guard object(forKey: key) != nil else { return defaultValue }
        return bool(forKey: key)
    }
}

enum SidebarPosition: String, CaseIterable {
    case left, right

    static var isOnRight: Bool {
        !PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional
            && PhiPreferences.GeneralSettings.loadSidebarPosition() == .right
    }

    /// The side the sidebar actually sits on: traditional layout keeps it on the left.
    static var effective: SidebarPosition { isOnRight ? .right : .left }
}

enum LayoutMode: String, CaseIterable, Identifiable {
    case balanced     // vertical tabs + address bar at the top of webcontent
    case performance  // vertical tabs
    case comfortable  // horizontal tabs

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .performance:
            return NSLocalizedString("settings.general.layoutMode.performanceOption", value: "Performance", comment: "Layout option - Vertical tabs with address bar at side bar")
        case .balanced:
            return NSLocalizedString("settings.general.layoutMode.balancedOption", value: "Balanced", comment: "Layout option - Vertical tabs with address bar at the top of webcontent")
        case .comfortable:
            return NSLocalizedString("settings.general.layoutMode.comfortableOption", value: "Comfortable", comment: "Layout option - Horizontal tabs")
        }
    }

    var isTraditional: Bool { self == .comfortable }
    var showsNavigationAtTop: Bool { self != .performance }
}

/// Three-state auto picture-in-picture behavior. Stored as a single enum so
/// the illegal "off but parked" combination cannot be represented; Chromium
/// reads it through two bridge getters derived from the mode. Manual
/// picture-in-picture is unaffected in every mode.
enum AutoPictureInPictureMode: String, CaseIterable, Identifiable {
    case off     // never pop out automatically
    case normal  // pop out and stay where it appears (default)
    case parked  // pop out, then park at the screen edge until clicked

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off:
            return NSLocalizedString("settings.advanced.pictureInPicture.offOption", value: "Off", comment: "Auto picture-in-picture option - never pop out automatically; manual picture-in-picture is unaffected")
        case .normal:
            return NSLocalizedString("settings.advanced.pictureInPicture.normalOption", value: "Normal", comment: "Auto picture-in-picture option - pop out and stay in place")
        case .parked:
            return NSLocalizedString("settings.advanced.pictureInPicture.parkAtEdgeOption", value: "Park at edge", comment: "Auto picture-in-picture option - pop out, then park at the screen edge until clicked")
        }
    }
}

/// Width of the Peek panel over the page it floats on. Height always spans
/// the page; only the side margins change.
enum PeekPanelSize: String, CaseIterable, Identifiable {
    case large   // near the page's full width (default)
    case medium
    case small

    var id: String { rawValue }

    /// Share of the page card's width the panel takes.
    var widthFraction: CGFloat {
        switch self {
        case .large: return 0.92
        case .medium: return 0.8
        case .small: return 0.68
        }
    }

    var displayName: String {
        switch self {
        case .large:
            return NSLocalizedString("settings.navigations.peek.size.largeOption", value: "Large", comment: "Peek panel size option - The panel covers nearly the full width of the page")
        case .medium:
            return NSLocalizedString("settings.navigations.peek.size.mediumOption", value: "Medium", comment: "Peek panel size option - The panel leaves wider margins on both sides of the page")
        case .small:
            return NSLocalizedString("settings.navigations.peek.size.smallOption", value: "Small", comment: "Peek panel size option - The panel leaves the widest margins on both sides of the page")
        }
    }
}

/// The stored presentation preference is retained while the player is disabled.
enum SidebarMediaPresentationMode: String, CaseIterable, Identifiable {
    case alwaysExpanded
    case alwaysCompact
    case dynamic

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .alwaysExpanded:
            return NSLocalizedString("settings.general.sidebarMedia.alwaysExpandedOption", value: "Always expanded", comment: "Sidebar media presentation option - Show the full player whenever background media is available")
        case .alwaysCompact:
            return NSLocalizedString("settings.general.sidebarMedia.alwaysCompactOption", value: "Always compact", comment: "Sidebar media presentation option - Keep transport controls compact without pointer or keyboard expansion")
        case .dynamic:
            return NSLocalizedString("settings.general.sidebarMedia.dynamicOption", value: "Auto", comment: "Mini Player display option - Expand after a brief pointer hover, or immediately using keyboard focus or VoiceOver")
        }
    }
}

enum PhiPreferences: String {
    case phiMainDebugMenuEnabled
    case phiLoginPhase
    case preferedUserName
    case accentColor
    case needImportDataFromOtherBrowsers

    static let fixedWindowBackground = ThemedColor { _, appearance in
        DefaultColors.windowBackground.color(for: appearance)
    }
}

extension PhiPreferences {
    enum GeneralSettings: String, CaseIterable {
        case openNewTabPageOnCmdT
        case newTabsAtTop // Sidebar layouts only; Comfortable always appends ordinary new tabs
        case openExternalLinksInKiosk
        case openKioskOnCommandOptionClick
        case openKioskWithGlobalShortcut
        case edgeToEdgeWebContent // Remove outer page margins; square page corners in fullscreen
        case navigationAtTop  // Whether to show navigation and address bar in content header (Layout 2)
        case traditionalLayout  // Traditional layout, show tabs and (maybe) bookmark bar at  top (Layout 3)
        case alwaysShowBookmarkBar // In traditional layout, always show bookmark bar below address bar
        case showBookmarkBarOnNewTabPage // In traditional layout, show bookmark bar on new tab page
        case alwaysShowURLPath // In address bar menu, always show full URL path
        case showTabPreviews // Whether open tabs use custom hover preview cards
        case doubleClickToRenameTabs
        case doubleClickToCloseTabs // Close ordinary tabs with an unmodified double-click
        case directionalTabClosingEnabled // Show and enable closing ordinary tabs before or after an anchor
        case groupTabsOpenedFromLinks // A link opened in a new tab on purpose forms a tab group with its Opener
        case sidebarMediaPlayerEnabled // Show controls for background page media
        case sidebarHeaderShowsSearchTabs // Sidebar header buttons the user can toggle from the sidebar context menu
        case sidebarHeaderShowsSidebarToggle
        case sidebarHeaderShowsBack
        case sidebarHeaderShowsForward
        case sidebarHeaderShowsReload
        case sidebarBottomBarShowsProfile // Sidebar bottom bar entries the user can toggle from the sidebar context menu
        case sidebarBottomBarShowsLibrary
        case sidebarBottomBarShowsArchive
        case sidebarBottomBarShowsDownloads
        case sidebarBottomBarShowsMemory
        case sidebarBottomBarShowsFeedback
        case sidebarBottomBarShowsChat
        case topBarShowsProfile // Comfortable layout top bar entries the user can toggle from the tab strip context menu
        case topBarShowsLibrary
        case topBarShowsArchive
        case topBarShowsDownloads
        case topBarShowsMemory
        case topBarShowsFeedback
        case topBarShowsChat
        case showOpenTabIndicators // Show dots on inactive open pinned tabs and bookmarks
        case showUnloadedTabIndicators // Show dashed outlines and smaller icons for unloaded or discarded tabs
        case keepPinnedTabsLoaded // Keep opened Pinned tabs in memory instead of letting them be unloaded; per-Mac, not synced
        case shortHighlightLinksEnabled // Use the sharing service for Copy Link to Highlight
        case spacesFeatureEnabled // Master gate for Spaces + profile management UI; defaults on, no user-facing toggle
        case suppressBrowserFullscreenExitHint // Local to this Mac, shared across windows
        case suppressContentFullscreenExitHint // Page fullscreen has a different exit gesture
        case suppressCloseIncognitoSpaceWarning // "Do not ask again" on the close-Incognito-Space confirmation
        case peekViewEnabled // Master gate for Peek View: the context-menu item and the automatic cross-site diversion
        case autoPeekViewEnabled // Sub-gate under peekViewEnabled: the automatic cross-site diversion from pinned/bookmark-bound tabs; explicit peeks are unaffected
        case autoPeekSameSiteLinksEnabled // Widens autoPeekViewEnabled: new-tab links that stay on the bound tab's site peek too
        case tabSwitcherIncludesAllSpaces // Ctrl-Tab switcher lists recent tabs from every Space in the window, not only the current one

        var defaultValue: Bool {
            switch self {
            case .openNewTabPageOnCmdT:
                return true
            case .newTabsAtTop:
                return false
            case .openExternalLinksInKiosk:
                return false
            case .openKioskOnCommandOptionClick:
                return true
            case .openKioskWithGlobalShortcut:
                return false
            case .edgeToEdgeWebContent:
                return false
            case .navigationAtTop:
                return true
            case .traditionalLayout:
                return false
            case .alwaysShowBookmarkBar:
                return false
            case .showBookmarkBarOnNewTabPage:
                return true
            case .alwaysShowURLPath:
                return false
            case .showTabPreviews:
                return true
            case .doubleClickToRenameTabs:
                return true
            case .doubleClickToCloseTabs:
                return false
            case .directionalTabClosingEnabled:
                return true
            case .groupTabsOpenedFromLinks:
                return false
            case .sidebarMediaPlayerEnabled:
                return true
            case .sidebarHeaderShowsSearchTabs,
                 .sidebarHeaderShowsSidebarToggle,
                 .sidebarHeaderShowsBack,
                 .sidebarHeaderShowsForward,
                 .sidebarHeaderShowsReload,
                 .sidebarBottomBarShowsProfile,
                 .sidebarBottomBarShowsLibrary,
                 .sidebarBottomBarShowsDownloads,
                 .sidebarBottomBarShowsMemory,
                 .sidebarBottomBarShowsFeedback,
                 .sidebarBottomBarShowsChat,
                 .topBarShowsProfile,
                 .topBarShowsLibrary,
                 .topBarShowsDownloads,
                 .topBarShowsMemory,
                 .topBarShowsFeedback,
                 .topBarShowsChat:
                return true
            case .sidebarBottomBarShowsArchive,
                 .topBarShowsArchive:
                return false
            case .showOpenTabIndicators:
                return false
            case .showUnloadedTabIndicators:
                return true
            case .keepPinnedTabsLoaded:
                return true
            case .shortHighlightLinksEnabled:
                return true
            case .spacesFeatureEnabled:
                return true
            case .suppressBrowserFullscreenExitHint, .suppressContentFullscreenExitHint,
                 .suppressCloseIncognitoSpaceWarning:
                return false
            case .peekViewEnabled:
                return true
            case .autoPeekViewEnabled:
                return true
            case .autoPeekSameSiteLinksEnabled:
                return false
            case .tabSwitcherIncludesAllSpaces:
                return false
            }
        }

        func loadValue(from defaults: UserDefaults = .standard) -> Bool {
            // Existing close preferences take priority over the new rename default without a migration.
            if self == .doubleClickToRenameTabs, Self.doubleClickToCloseTabs.loadValue(from: defaults) {
                return false
            }
            return defaults.bool(forKey: rawValue, default: defaultValue)
        }

        /// The value on subscribe and on each change, on the thread that wrote
        /// it. Every subscriber shares one read per defaults change:
        /// `UserDefaults.didChangeNotification` fires for any key, including
        /// the split view frames AppKit autosaves on each frame of a sidebar
        /// resize, and a read per subscriber scales with the number of tabs.
        var sharedValuePublisher: AnyPublisher<Bool, Never> {
            SharedGeneralSettingValues.subject(for: self).eraseToAnyPublisher()
        }

        static let sidebarMediaPresentationModeKey = "sidebarMediaPresentationMode"

        /// Comma-separated `SidebarBottomBarItem` raw values, arranged by dragging.
        static let sidebarBottomBarOrderKey = "sidebarBottomBarOrder"

        static func loadSidebarMediaPresentationMode(
            from defaults: UserDefaults = .standard
        ) -> SidebarMediaPresentationMode {
            defaults.string(forKey: sidebarMediaPresentationModeKey)
                .flatMap(SidebarMediaPresentationMode.init(rawValue:)) ?? .dynamic
        }

        static func saveSidebarMediaPresentationMode(
            _ mode: SidebarMediaPresentationMode,
            to defaults: UserDefaults = .standard
        ) {
            defaults.set(mode.rawValue, forKey: sidebarMediaPresentationModeKey)
        }

        /// Per-Mac, not synced: the right width depends on this Mac's display.
        static let peekPanelSizeKey = "peekPanelSize"

        static func loadPeekPanelSize(from defaults: UserDefaults = .standard) -> PeekPanelSize {
            defaults.string(forKey: peekPanelSizeKey).flatMap(PeekPanelSize.init(rawValue:)) ?? .large
        }

        static let kioskAutoArchiveIntervalKey = "kioskAutoArchiveInterval"
        static let kioskAutoArchiveEnabledAtKey = "kioskAutoArchiveEnabledAt"

        static func loadKioskArchivePreference(from defaults: UserDefaults = .standard) -> KioskArchivePreference {
            let interval = KioskArchivePreference.Interval(rawValue: defaults.integer(forKey: kioskAutoArchiveIntervalKey)) ?? .off
            guard interval != .off else { return KioskArchivePreference() }
            return KioskArchivePreference(interval: interval,
                                          enabledAt: defaults.object(forKey: kioskAutoArchiveEnabledAtKey) as? Date)
        }

        /// Turning it on starts the idle clock now, so Kiosks already idle are not closed at once.
        static func saveKioskAutoArchiveInterval(_ interval: KioskArchivePreference.Interval,
                                                 now: Date = Date(), to defaults: UserDefaults = .standard) {
            let previous = loadKioskArchivePreference(from: defaults).interval
            if interval == .off {
                defaults.removeObject(forKey: kioskAutoArchiveEnabledAtKey)
            } else if previous == .off {
                defaults.set(now, forKey: kioskAutoArchiveEnabledAtKey)
            }
            defaults.set(interval.rawValue, forKey: kioskAutoArchiveIntervalKey)
            NotificationCenter.default.post(name: KioskArchivePreference.didChange, object: nil)
        }

        static let autoPictureInPictureModeKey = "autoPictureInPictureMode"

        static func loadAutoPictureInPictureMode(
            from defaults: UserDefaults = .standard
        ) -> AutoPictureInPictureMode {
            if let rawValue = defaults.string(forKey: Self.autoPictureInPictureModeKey),
               let mode = AutoPictureInPictureMode(rawValue: rawValue) {
                return mode
            }
            return .normal
        }

        static func saveAutoPictureInPictureMode(
            _ mode: AutoPictureInPictureMode,
            to defaults: UserDefaults = .standard
        ) {
            defaults.set(mode.rawValue, forKey: Self.autoPictureInPictureModeKey)
        }

        /// Whether picture-in-picture windows (manual and automatic, video and
        /// document) can also appear on other apps' fullscreen desktops.
        /// Chromium reads it each time a picture-in-picture window is about to
        /// show. No settings UI yet, and not synced across devices.
        static let pictureInPictureOnFullscreenDesktopsKey = "pictureInPictureOnFullscreenDesktops"

        static func loadPictureInPictureOnFullscreenDesktops(
            from defaults: UserDefaults = .standard
        ) -> Bool {
            defaults.bool(forKey: pictureInPictureOnFullscreenDesktopsKey, default: true)
        }

        static func savePictureInPictureOnFullscreenDesktops(
            _ enabled: Bool,
            to defaults: UserDefaults = .standard
        ) {
            defaults.set(enabled, forKey: pictureInPictureOnFullscreenDesktopsKey)
        }

        static let sidebarSpaceStripPositionKey = "sidebarSpaceStripPosition"

        static func loadSidebarSpaceStripPosition(from defaults: UserDefaults = .standard) -> SidebarSpaceStripPosition {
            defaults.string(forKey: sidebarSpaceStripPositionKey)
                .flatMap(SidebarSpaceStripPosition.init(rawValue:)) ?? .top
        }

        static let sidebarPositionKey = "sidebarPosition"

        static func loadSidebarPosition(from defaults: UserDefaults = .standard) -> SidebarPosition {
            defaults.string(forKey: sidebarPositionKey).flatMap(SidebarPosition.init(rawValue:)) ?? .left
        }

        static func saveSidebarPosition(_ position: SidebarPosition, to defaults: UserDefaults = .standard) {
            defaults.set(position.rawValue, forKey: sidebarPositionKey)
        }

        static let sidebarCollapsedKey = "sidebarCollapsed"

        /// Whether the user left the sidebar column collapsed in a vertical
        /// layout; nil before a shell window has ever stored it. One state
        /// for both sides and every shell window.
        static func loadSidebarCollapsed(from defaults: UserDefaults = .standard) -> Bool? {
            defaults.object(forKey: sidebarCollapsedKey) as? Bool
        }

        static func saveSidebarCollapsed(_ collapsed: Bool, to defaults: UserDefaults = .standard) {
            defaults.set(collapsed, forKey: sidebarCollapsedKey)
        }

        static let interfaceTextSizeKey = "interfaceTitleFontSize"

        static func loadInterfaceTextSize(from defaults: UserDefaults = .standard) -> InterfaceTextSize {
            (defaults.object(forKey: interfaceTextSizeKey) as? Int).flatMap(InterfaceTextSize.init(rawValue:)) ?? .standard
        }

        static func saveInterfaceTextSize(_ size: InterfaceTextSize, to defaults: UserDefaults = .standard) {
            guard loadInterfaceTextSize(from: defaults) != size else { return }
            defaults.set(size.rawValue, forKey: interfaceTextSizeKey)
            NotificationCenter.default.post(name: InterfaceTextSize.didChangeNotification, object: nil)
        }

        static let layoutModeKey = "layoutMode"

        static func loadLayoutMode() -> LayoutMode {
            let defaults = UserDefaults.standard

            if let rawValue = defaults.string(forKey: Self.layoutModeKey),
               let mode = LayoutMode(rawValue: rawValue) {
                return mode
            }

            // Backward compatibility for old dual-bool encoding.
            let traditionalLayout = UserDefaults.standard.value(forKey: Self.traditionalLayout.rawValue) as? Bool
            let navigationAtTop = UserDefaults.standard.value(forKey: Self.navigationAtTop.rawValue) as? Bool
            if traditionalLayout == true {
                return .comfortable
            } else if navigationAtTop == true {
                return .balanced
            } else {
                // default value
                return .performance
            }
        }

        static func saveLayoutMode(_ mode: LayoutMode) {
            let defaults = UserDefaults.standard
            defaults.set(mode.rawValue, forKey: Self.layoutModeKey)
        }

        /// Duration of the cross-Space swap animation, in seconds. Drives the
        /// horizontal-layout slide and the vertical-layout sidebar tint
        /// cross-fade. The horizontal slide is the longer, more prominent
        /// motion; vertical's tint cross-fade is shorter.
        static func loadSwitchSpaceAnimationDuration() -> TimeInterval {
            // Debug override for inspecting the switch animation, in seconds:
            // `defaults write <bundle id> PhiSwitchSpaceAnimationDurationOverride -float 2`.
            let override = UserDefaults.standard.double(forKey: Self.switchSpaceAnimationDurationOverrideKey)
            if override > 0 {
                return override
            }
            return loadLayoutMode().isTraditional
                ? Self.horizontalSwitchSpaceAnimationDuration
                : Self.verticalSwitchSpaceAnimationDuration
        }

        static let switchSpaceAnimationDurationOverrideKey = "PhiSwitchSpaceAnimationDurationOverride"

        /// Cross-Space animation duration in the horizontal (Comfortable) layout.
        static let horizontalSwitchSpaceAnimationDuration: TimeInterval = 0.2
        /// Cross-Space animation duration in the vertical (Performance /
        /// Balanced) layouts.
        static let verticalSwitchSpaceAnimationDuration: TimeInterval = 0.1

        /// Which window's traffic-light buttons the horizontal-layout
        /// cross-Space slide suppresses. `source` (the ship default) fades
        /// the leaving window's buttons before its snapshot is captured so
        /// the sliding snapshot carries none; `target` keeps them in the
        /// snapshot and instead hides the destination window's live buttons
        /// until the slide finishes; `both` combines the two.
        enum SwitchSpaceTrafficLightHiding: String, CaseIterable {
            case source
            case target
            case both

            var hidesSource: Bool { self != .target }
            var hidesTarget: Bool { self != .source }
        }

        /// The horizontal cross-Space slide always hides the *source* window's
        /// traffic lights before snapshotting it, so the sliding snapshot
        /// carries none.
        static func loadSwitchSpaceTrafficLightHiding() -> SwitchSpaceTrafficLightHiding {
            .source
        }
    }
    
    #if ATHENA_CANARY_TRIAL
    enum AthenaSettings: String {
        case openAtStartup = "PhiAthenaOpenAtStartup"

        /// What a signed-in person gets: no AI, Sidecar's cloud chat (basic
        /// mode), or Athena with its chat page in Sidecar (full mode).
        enum Mode: String, CaseIterable {
            case off, basic, full
        }

        static let modeKey = "PhiAthenaMode"
        #if NIGHTLY_BUILD
        /// Trial builds before the mode stored only whether Athena was on.
        private static let legacyEnabledKey = "PhiAthenaEnabled"
        #else
        /// Whether Phi 2.x saved AI as off. Reads the saved value alone, not
        /// the one `publishBrowserAI` sets for this process.
        private static var savedAIOff: Bool {
            CFPreferencesCopyValue(AISettings.phiAIEnabled.rawValue as CFString, kCFPreferencesCurrentApplication,
                                   kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Bool == false
        }

        /// Phi 2.x saves AI as off for someone who turned it off, and also at
        /// every launch as a guest, where it is nobody's choice. Only the state
        /// at launch tells them apart and signing in changes that, so store at
        /// launch what the saved value means. A stored mode is never replaced.
        static func adoptSavedAIChoice(isGuest: Bool) {
            guard UserDefaults.standard.string(forKey: modeKey) == nil, savedAIOff else { return }
            mode = isGuest ? .full : .off
        }
        #endif

        /// The stored choice, else the build's default: Cloud chat in the
        /// Canary trial; in the 3.0 RC, Athena, or Off for someone who turned
        /// AI off in Phi 2.x. Read the mode only from here.
        static var mode: Mode {
            get {
                let defaults = UserDefaults.standard
                if let raw = defaults.string(forKey: modeKey), let mode = Mode(rawValue: raw) { return mode }
                #if NIGHTLY_BUILD
                return defaults.bool(forKey: legacyEnabledKey) ? .full : .basic
                #else
                return savedAIOff ? .off : .full
                #endif
            }
            set { UserDefaults.standard.set(newValue.rawValue, forKey: modeKey) }
        }

        /// Browser AI and the Phi extensions: signed in and not off.
        static var browserAIEnabled: Bool {
            ApplicationState.shared.isAuthenticated && mode != .off
        }

        /// Whether the companion runs and Sidecar shows Athena's chat page
        /// (full mode). Extensions read it as `athenaEnabled` in the native
        /// settings.
        static var athenaActive: Bool {
            ApplicationState.shared.isAuthenticated && mode == .full
        }

        /// Browser UI and extension settings already read phiAIEnabled. Publish
        /// the trial's effective value without changing regular Canary's choice.
        static func publishBrowserAI(_ enabled: Bool, defaults: UserDefaults = .standard) {
            let key = AISettings.phiAIEnabled.rawValue
            var domain = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
            guard domain[key] as? Bool != enabled else { return }
            domain[key] = enabled
            defaults.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
        }

        func loadValue() -> Bool {
            UserDefaults.standard.bool(forKey: rawValue, default: true)
        }
    }
    #endif

    enum AISettings: String, CaseIterable {
        case phiAIEnabled, enableConnectors, enableConnectorContext , enableChatWithTabs, enableBrowserMemories, launchSentinelOnLogin, enableProactiveSuggestionsOnNTP, enableEmailProtection
        #if DEBUG || NIGHTLY_BUILD
        case useLiveModeInSidecar
        #endif

        var defaultValue: Bool {
            switch self {
            case .phiAIEnabled:
                return PhiBuildCapabilities.supportsAI
            case .enableConnectors:
                return true
            case .enableConnectorContext:
                return true
            case .enableChatWithTabs:
                return true
            case .enableBrowserMemories:
                return true
            case .launchSentinelOnLogin:
                return true
            case .enableProactiveSuggestionsOnNTP:
                return true
            case .enableEmailProtection:
                return true
            #if DEBUG || NIGHTLY_BUILD
            case .useLiveModeInSidecar:
                return true
            #endif
            }
        }

        /// The memory surfaces (Memory button, site memory menu) need the
        /// local phi-memory service, which in the Athena Canary trial only
        /// Athena provides.
        static var memoryAvailable: Bool {
            #if ATHENA_CANARY_TRIAL
            phiAIEnabled.loadValue() && AthenaSettings.athenaActive
            #else
            phiAIEnabled.loadValue()
            #endif
        }

        func loadValue() -> Bool {
            if self == .phiAIEnabled && !PhiBuildCapabilities.supportsAI {
                return false
            }
            return UserDefaults.standard.bool(forKey: rawValue, default: defaultValue)
        }

        static func buildConfig() -> String {
            var result = [String: Any]()
            allCases
                .filter { $0 != .enableBrowserMemories}
                .forEach {
                result[$0.rawValue] = $0.loadValue()
            }
            #if ATHENA_CANARY_TRIAL
            result["athenaEnabled"] = AthenaSettings.athenaActive
            if ApplicationState.shared.isAuthenticated {
                result["athenaSidebarSession"] = ApplicationState.shared.trialSidebarSession.uuidString
            }
            // Kensington's AI mail check needs Athena; without it the mail
            // guard would only say it could not check each message.
            if !AthenaSettings.athenaActive {
                result[enableEmailProtection.rawValue] = false
            }
            #endif
            let data = try? JSONSerialization.data(withJSONObject: result, options: [])
            return String(data: data ?? Data(), encoding: .utf8) ?? "{}"
        }
    }
    
    // MARK: - Agent Spaces

    enum AgentSpaces {
        private static let autoCloseKey = "PhiAgentSpaceAutoCloseOnSuccess"
        private static let developerModeKey = "PhiDeveloperModeEnabled"
        private static let cdpAgentAccessKey = "PhiCDPAgentAccessEnabled"
        private static let rememberedAgentGrantsKey = "PhiCDPRememberedAgentGrants"
        private static let allAgentsGrantKey = "PhiCDPAllAgentsGranted"
        private static let agentIdentityLabelsKey = "PhiCDPAgentIdentityLabels"
        private static let agentDenialsKey = "PhiCDPAgentDenials"
        private static let autoViewKey = "PhiAgentSpaceAutoView"
        private static let userSpaceOperationsKey = "PhiAgentUserSpaceOperationsEnabled"
        private static let disallowedAgentProfilesKey = "PhiAgentDisallowedProfileIds"
        private static let agentFallbackProfileKey = "PhiAgentFallbackProfileId"
        private static let agentOnlyProfileIdsKey = "PhiAgentOnlyProfileIds"
        private static let unstyledOperatingPageKey = "PhiAgentUnstyledOperatingPage"

        /// Master gate for the developer surfaces — the Developer settings tab
        /// and the features configured there. Driven by the "Developer mode"
        /// toggle in Settings ▸ General. Turning it OFF is a kill-switch, not
        /// just UI hiding: agent CDP access and the agent password manager are
        /// disabled with it, AND every standing agent permission is revoked —
        /// the allowed-agent list and all credential approvals, persisted ones
        /// included (see `AppController.setDeveloperModeEnabled`). Turning it
        /// back ON re-enables nothing and restores no permission: each feature
        /// is re-enabled individually in the Developer tab, and every agent
        /// asks for consent again from scratch. Defaults off,
        /// with a backfill: while the toggle was never touched, a user who
        /// already enabled agent CDP access or the agent password manager
        /// (pre-default-off users, or Bitwarden picked during onboarding) has
        /// opted into the developer surfaces, so `true` is adopted and
        /// persisted on first read — the features they enabled must not
        /// vanish behind a hidden tab.
        static var developerModeEnabled: Bool {
            get {
                guard UserDefaults.standard.object(forKey: developerModeKey) == nil else {
                    return UserDefaults.standard.bool(forKey: developerModeKey)
                }
                let alreadyOptedIn = cdpAgentAccessEnabled
                    || PasswordManagerSettings.bitwardenEnabled.loadValue()
                guard alreadyOptedIn else { return false }
                UserDefaults.standard.set(true, forKey: developerModeKey)
                return true
            }
            set { UserDefaults.standard.set(newValue, forKey: developerModeKey) }
        }

        /// Settings ▸ Developer ▸ Agent control: whether agent tooling may
        /// operate the user's own browsing data and windows over the
        /// management surface — Spaces, profiles, URL rules, pinned tabs,
        /// bookmarks, and the tab layout of user windows. The same gate covers
        /// driving user windows over CDP, opening invisible shadow windows
        /// (see AgentSpaceRouter+Shadow.swift), and the credential routes.
        /// When off, agents can only work inside their own agent Spaces. Read
        /// live by the message router and at each CDP attach, so changes apply
        /// to new requests without a relaunch; turning it off neither closes
        /// open shadow windows nor detaches CDP sessions. Default on.
        static var userSpaceOperationsEnabled: Bool {
            get { UserDefaults.standard.bool(forKey: userSpaceOperationsKey, default: true) }
            set { UserDefaults.standard.set(newValue, forKey: userSpaceOperationsKey) }
        }

        /// Settings ▸ Developer ▸ Agent control: profiles the agent may NOT
        /// create agent Spaces in, by profileId. Stored as a blocklist so the
        /// default (empty) preserves "any profile allowed"; the UI presents it
        /// as a per-profile "allow" toggle. Keyed by profileId (stable across
        /// renames). Enforced at `agentSpace.create`.
        static var disallowedAgentProfileIds: Set<String> {
            get { Set(UserDefaults.standard.stringArray(forKey: disallowedAgentProfilesKey) ?? []) }
            set {
                if newValue.isEmpty {
                    UserDefaults.standard.removeObject(forKey: disallowedAgentProfilesKey)
                } else {
                    UserDefaults.standard.set(Array(newValue), forKey: disallowedAgentProfilesKey)
                }
            }
        }

        /// Whether the agent may create agent Spaces bound to `profileId`.
        static func isProfileAgentSpaceAllowed(_ profileId: String) -> Bool {
            !disallowedAgentProfileIds.contains(profileId)
        }

        /// Reserved display name of the agent's dedicated profile (see
        /// `AgentSpaceManager.ensureAgentProfile`). Deliberately one a user
        /// would not normally pick, so identifying the profile by name never
        /// hides a user's own profile.
        static let agentFallbackProfileName = "Phi Agent (reserved)"

        /// The agents' dedicated profile (see `AgentSpaceManager.ensureAgentProfile`),
        /// recorded so it can still be found after a rename. nil until it is
        /// first created. Always part of `agentOnlyProfileIds`.
        static var agentFallbackProfileId: String? {
            get { UserDefaults.standard.string(forKey: agentFallbackProfileKey) }
            set {
                if let newValue, !newValue.isEmpty {
                    UserDefaults.standard.set(newValue, forKey: agentFallbackProfileKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: agentFallbackProfileKey)
                }
            }
        }

        /// Profiles that belong to agents rather than the user, by profileId:
        /// the dedicated agent profile and profiles created or marked as
        /// agent-only. They are hidden from
        /// every user-facing profile list and never synced
        /// (`ProfileManager.userAssignableProfiles`). Keyed by profileId, so a
        /// rename keeps the mark; conversion to a user profile or deletion drops it.
        static var agentOnlyProfileIds: Set<String> {
            var ids = Set(UserDefaults.standard.stringArray(forKey: agentOnlyProfileIdsKey) ?? [])
            if let dedicated = agentFallbackProfileId { ids.insert(dedicated) }
            return ids
        }

        /// Records `profileId` as agent-only.
        static func markAgentOnlyProfile(_ profileId: String) {
            guard !profileId.isEmpty else { return }
            var ids = Set(UserDefaults.standard.stringArray(forKey: agentOnlyProfileIdsKey) ?? [])
            guard ids.insert(profileId).inserted else { return }
            UserDefaults.standard.set(Array(ids).sorted(), forKey: agentOnlyProfileIdsKey)
        }

        /// Drops the agent-only mark on conversion to a user profile or deletion.
        static func forgetAgentOnlyProfile(_ profileId: String) {
            if agentFallbackProfileId == profileId { agentFallbackProfileId = nil }
            var ids = Set(UserDefaults.standard.stringArray(forKey: agentOnlyProfileIdsKey) ?? [])
            guard ids.remove(profileId) != nil else { return }
            if ids.isEmpty {
                UserDefaults.standard.removeObject(forKey: agentOnlyProfileIdsKey)
            } else {
                UserDefaults.standard.set(Array(ids).sorted(), forKey: agentOnlyProfileIdsKey)
            }
        }

        /// THE single source of truth for "does this profile belong to agents"
        /// — the dedicated agent profile's reserved name, or a recorded
        /// agent-only id. Everything that lists profiles for the user to choose
        /// from filters on this, so an agent profile never appears in a user
        /// picker, in Settings, or in sync.
        static func isAgentProfile(profileId: String, displayName: String) -> Bool {
            displayName == agentFallbackProfileName
                || (!profileId.isEmpty && agentOnlyProfileIds.contains(profileId))
        }

        /// When `true`, a successfully completed agent Space that the user never
        /// visited is closed automatically instead of lingering with a badge.
        /// Default `false`.
        static var autoCloseOnSuccess: Bool {
            get { UserDefaults.standard.bool(forKey: autoCloseKey) }
            set { UserDefaults.standard.set(newValue, forKey: autoCloseKey) }
        }

        /// View ▸ Agent Autoview: when `true`, the focused window follows the
        /// operating agent — a running agent Space is surfaced (watch mode)
        /// unless the user is already watching a running one, which is never
        /// preempted (see `AgentSpaceManager.autoViewReevaluate`). Default
        /// `false`.
        static var autoViewEnabled: Bool {
            get { UserDefaults.standard.bool(forKey: autoViewKey) }
            set { UserDefaults.standard.set(newValue, forKey: autoViewKey) }
        }

        /// Settings ▸ Developer ▸ Agent control: shows a page the agent is
        /// operating exactly as it renders, for web developers inspecting it.
        /// While on, the operating mask stays the input barrier but draws
        /// nothing, the in-page recolor (`AgentPageTheme`) is not injected,
        /// and the control pill starts minimised. Read live; a change posts
        /// `.agentUnstyledOperatingPageDidChange`. Default `false`.
        static var unstyledOperatingPageEnabled: Bool {
            get { UserDefaults.standard.bool(forKey: unstyledOperatingPageKey) }
            set {
                UserDefaults.standard.set(newValue, forKey: unstyledOperatingPageKey)
                NotificationCenter.default.post(
                    name: .agentUnstyledOperatingPageDidChange, object: nil)
            }
        }

        /// Settings ▸ Developer ▸ Remote debugging: master switch for agent CDP
        /// access over the app-owned Unix-domain socket (see
        /// `AgentCDPListener`). Read live — flipping it off severs every live
        /// agent connection immediately, no relaunch, and shows or hides the
        /// View ▸ Agent Autoview / Agent Transcript menu items. Default off:
        /// while on, an approved agent process can drive the browser. The
        /// socket listens either way, so an agent that connects while this is
        /// off reaches the consent prompt, which offers to turn it on — that
        /// prompt is the only thing outside Settings that may set it.
        static var cdpAgentAccessEnabled: Bool {
            get { UserDefaults.standard.bool(forKey: cdpAgentAccessKey) }
            set { UserDefaults.standard.set(newValue, forKey: cdpAgentAccessKey) }
        }

        /// Agent code-signing identities the user chose to remember (Allow &
        /// Remember in the CDP consent prompt), so a returning agent connects
        /// without re-prompting. Each entry is an `AgentIdentity.key`
        /// ("teamId:signingId", or "unsigned:path" for an unsigned peer).
        /// Empty by default; removing an entry here is how the Settings list
        /// revokes a remembered agent.
        static var rememberedAgentGrants: Set<String> {
            get { Set(UserDefaults.standard.stringArray(forKey: rememberedAgentGrantsKey) ?? []) }
            set {
                if newValue.isEmpty {
                    UserDefaults.standard.removeObject(forKey: rememberedAgentGrantsKey)
                } else {
                    UserDefaults.standard.set(Array(newValue), forKey: rememberedAgentGrantsKey)
                }
            }
        }

        /// The user-facing name each agent key was last seen with, keyed by
        /// `AgentIdentity.key` ("Grok Bot" for DCNK4UB866:com.anysphere.sand).
        /// A grant or denial remembers only the key, which for a modern app
        /// build is an opaque signing id; this is how the Settings lists name
        /// it after relaunch. See `AgentIdentityLabels`.
        static var agentIdentityLabels: [String: String] {
            get { UserDefaults.standard.dictionary(forKey: agentIdentityLabelsKey) as? [String: String] ?? [:] }
            set {
                if newValue.isEmpty {
                    UserDefaults.standard.removeObject(forKey: agentIdentityLabelsKey)
                } else {
                    UserDefaults.standard.set(newValue, forKey: agentIdentityLabelsKey)
                }
            }
        }

        /// Blanket grant from the consent prompt's "Apply to all agents" allow
        /// switch, taken with "Always Allow": every agent connects without a
        /// prompt, including ones never seen before. The widest permission the
        /// app can hold, so it is written only from that prompt, never on by
        /// default, and outranked by every standing refusal (see
        /// `AgentCDPListener.evaluate`). "Allow Once" widened the same way is
        /// session-scoped and lives in the listener instead, dropped whenever
        /// live access is revoked. Turning it off is the "All agents" row in
        /// the Settings "Allowed agents" list, or the developer-mode
        /// kill-switch, which forgets it with everything else.
        static var allAgentsGranted: Bool {
            get { UserDefaults.standard.bool(forKey: allAgentsGrantKey) }
            set { UserDefaults.standard.set(newValue, forKey: allAgentsGrantKey) }
        }

        /// Standing refusals from the consent prompt's deny options — "Don't
        /// ask for 30 min" and "Never ask again", each optionally widened to
        /// all agents. A covered peer is turned away without a prompt (see
        /// `AgentCDPListener.evaluate`). Timed entries are persisted, not
        /// session-scoped: see `AgentDenial` for why a denial must not be
        /// forgotten at relaunch the way a grant is. Empty by default; the
        /// Settings "Blocked agents" list and re-enabling the CDP switch are
        /// the two ways back.
        static var agentDenials: [AgentDenial] {
            get {
                guard let data = UserDefaults.standard.data(forKey: agentDenialsKey),
                      let decoded = try? JSONDecoder().decode([AgentDenial].self, from: data)
                else { return [] }
                return decoded
            }
            set {
                guard !newValue.isEmpty, let data = try? JSONEncoder().encode(newValue) else {
                    UserDefaults.standard.removeObject(forKey: agentDenialsKey)
                    return
                }
                UserDefaults.standard.set(data, forKey: agentDenialsKey)
            }
        }

    }

    // MARK: - Reader View

    enum Reader {
        private static let fontSizeKey = "PhiReaderFontSize"

        /// Body text size for the reader surface, in points. Set from the
        /// controls inside Reader View rather than from Settings, so it stays
        /// next to the text it changes. Clamped to the range the reader's
        /// fixed content column stays readable at.
        static var fontSize: Int {
            get {
                let stored = UserDefaults.standard.integer(forKey: Self.fontSizeKey)
                guard stored != 0 else {
                    return ReaderDocumentBuilder.defaultFontSize
                }
                return min(max(stored, ReaderDocumentBuilder.minFontSize),
                           ReaderDocumentBuilder.maxFontSize)
            }
            set {
                UserDefaults.standard.set(newValue, forKey: Self.fontSizeKey)
            }
        }

        private static let widthKey = "PhiReaderWidth"
        private static let themeKey = "PhiReaderTheme"
        private static let typefaceKey = "PhiReaderTypeface"
        private static let lineHeightKey = "PhiReaderLineHeight"
        private static let letterSpacingKey = "PhiReaderLetterSpacing"
        private static let showsImagesKey = "PhiReaderShowsImages"
        private static let highlightsLinksKey = "PhiReaderHighlightsLinks"

        /// Content column width. Set from inside Reader View, like the size.
        static var width: ReaderStyle.Width {
            get { read(Self.widthKey) ?? ReaderStyle.standard.width }
            set { UserDefaults.standard.set(newValue.rawValue, forKey: Self.widthKey) }
        }

        /// Reading background. Defaults to following the browser's appearance,
        /// which is what the reader did before there was a choice.
        static var theme: ReaderStyle.Theme {
            get { read(Self.themeKey) ?? ReaderStyle.standard.theme }
            set { UserDefaults.standard.set(newValue.rawValue, forKey: Self.themeKey) }
        }

        static var typeface: ReaderStyle.Typeface {
            get { read(Self.typefaceKey) ?? ReaderStyle.standard.typeface }
            set { UserDefaults.standard.set(newValue.rawValue, forKey: Self.typefaceKey) }
        }

        static var lineHeight: ReaderStyle.LineHeight {
            get { read(Self.lineHeightKey) ?? ReaderStyle.standard.lineHeight }
            set { UserDefaults.standard.set(newValue.rawValue, forKey: Self.lineHeightKey) }
        }

        static var letterSpacing: ReaderStyle.LetterSpacing {
            get { read(Self.letterSpacingKey) ?? ReaderStyle.standard.letterSpacing }
            set { UserDefaults.standard.set(newValue.rawValue, forKey: Self.letterSpacingKey) }
        }

        /// Read through `object(forKey:)` rather than `bool(forKey:)`: both
        /// default to false when nothing is stored, and these two default to
        /// on, so an untouched install must be told apart from a deliberate
        /// off rather than silently read as one.
        static var showsImages: Bool {
            get { readFlag(Self.showsImagesKey) ?? ReaderStyle.standard.showsImages }
            set { UserDefaults.standard.set(newValue, forKey: Self.showsImagesKey) }
        }

        static var highlightsLinks: Bool {
            get { readFlag(Self.highlightsLinksKey) ?? ReaderStyle.standard.highlightsLinks }
            set { UserDefaults.standard.set(newValue, forKey: Self.highlightsLinksKey) }
        }

        /// Writes every axis at once.
        ///
        /// The reader changes one at a time, but a reset changes all of them,
        /// and one entry point is what stops a new axis being added to the
        /// style and then quietly not surviving a relaunch.
        static func persist(_ style: ReaderStyle) {
            fontSize = style.fontSize
            width = style.width
            theme = style.theme
            typeface = style.typeface
            lineHeight = style.lineHeight
            letterSpacing = style.letterSpacing
            showsImages = style.showsImages
            highlightsLinks = style.highlightsLinks
        }

        /// A stored value that no longer names a case — an older or newer
        /// build wrote it — falls back to the default rather than failing.
        private static func read<T: RawRepresentable>(_ key: String) -> T?
        where T.RawValue == String {
            guard let raw = UserDefaults.standard.string(forKey: key) else { return nil }
            return T(rawValue: raw)
        }

        private static func readFlag(_ key: String) -> Bool? {
            UserDefaults.standard.object(forKey: key) as? Bool
        }
    }

    // MARK: - Folio

    enum SaveForLater {
        private static let globalFolderKey = "PhiSaveForLaterFolder"
        private static let profileFolderOverridesKey = "PhiSaveForLaterProfileFolders"
        private static let autoSaveOnSiteActionsKey = "PhiSaveForLaterAutoSaveOnSiteActions"
        private static let listedFolderPathsKey = "PhiSaveForLaterListedFolders"

        /// The user's opt-in for site-action auto-save (liking/bookmarking on
        /// supported sites triggers a save). Default off: auto-writing files
        /// to disk on a like is delightful when asked for and alarming when
        /// not. Effective only while the `save-for-later-auto-trigger`
        /// feature flag is on — see `SaveForLaterService.autoTriggerArmed`.
        static var autoSaveOnSiteActions: Bool {
            get { UserDefaults.standard.bool(forKey: autoSaveOnSiteActionsKey) }
            set { UserDefaults.standard.set(newValue, forKey: autoSaveOnSiteActionsKey) }
        }

        /// The out-of-the-box destination. Created on first save, not at
        /// launch, so an untouched feature leaves no folder behind.
        static var defaultFolderPath: String {
            let documents = FileManager.default.urls(
                for: .documentDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory())
                    .appendingPathComponent("Documents", isDirectory: true)
            return documents.appendingPathComponent("PhiFolio", isDirectory: true).path
        }

        /// The app-wide destination folder. The app is not sandboxed, so a
        /// plain path is enough. Empty storage reads as the default.
        static var globalFolderPath: String {
            get {
                let stored = UserDefaults.standard.string(forKey: globalFolderKey) ?? ""
                return stored.isEmpty ? defaultFolderPath : stored
            }
            set {
                if newValue.isEmpty || newValue == defaultFolderPath {
                    UserDefaults.standard.removeObject(forKey: globalFolderKey)
                } else {
                    UserDefaults.standard.set(newValue, forKey: globalFolderKey)
                }
            }
        }

        /// Per-profile destination overrides, keyed by profileId. A profile
        /// without an entry follows the global folder. Stored Swift-side:
        /// unlike the download location this is a client concept, not a
        /// Chromium pref.
        static func folderOverride(forProfile profileId: String) -> String? {
            guard !profileId.isEmpty else { return nil }
            let overrides = UserDefaults.standard
                .dictionary(forKey: profileFolderOverridesKey) as? [String: String]
            guard let path = overrides?[profileId], !path.isEmpty else { return nil }
            return path
        }

        static func setFolderOverride(_ path: String?, forProfile profileId: String) {
            guard !profileId.isEmpty else { return }
            var overrides = (UserDefaults.standard
                .dictionary(forKey: profileFolderOverridesKey) as? [String: String]) ?? [:]
            if let path, !path.isEmpty {
                overrides[profileId] = path
            } else {
                overrides.removeValue(forKey: profileId)
            }
            if overrides.isEmpty {
                UserDefaults.standard.removeObject(forKey: profileFolderOverridesKey)
            } else {
                UserDefaults.standard.set(overrides, forKey: profileFolderOverridesKey)
            }
        }

        /// The folder a save from this profile writes into.
        static func effectiveFolderPath(forProfile profileId: String) -> String {
            folderOverride(forProfile: profileId) ?? globalFolderPath
        }

        /// The global folder and every per-profile override, possibly with
        /// duplicates.
        static var allFolderPaths: [String] {
            let overrides = UserDefaults.standard
                .dictionary(forKey: profileFolderOverridesKey) as? [String: String]
            return [globalFolderPath] + (overrides?.values.filter { !$0.isEmpty } ?? [])
        }

        /// Folders this app has listed on a user's request, so a launch-time
        /// read of them cannot be the first access macOS asks permission for.
        static var listedFolderPaths: Set<String> {
            Set(UserDefaults.standard.stringArray(forKey: listedFolderPathsKey) ?? [])
        }

        static func noteFolderListed(_ path: String) {
            var paths = listedFolderPaths
            guard paths.insert(path).inserted else { return }
            UserDefaults.standard.set(Array(paths), forKey: listedFolderPathsKey)
        }
    }

    // MARK: - Theme Settings

    enum ThemeSettings: String, CaseIterable {
        /// User-selected appearance mode. `0 = system`, `1 = light`, `2 = dark`.
        case userAppearanceChoice = "PhiUserAppearanceChoice"
        /// Current theme identifier.
        case currentThemeId = "PhiCurrentThemeId"
        /// Archived snapshots for themes customized by the user.
        case themeSnapshots = "PhiThemeSnapshots"
        /// Custom palettes saved from the Space color editor.
        case savedPalettes = "PhiSavedThemePalettes"
        /// When `true`, the Mirage extension applies the window theme's accent
        /// to `::selection` on every web page; when `false`, it leaves the
        /// page's native selection color alone. Default `true`.
        case selectionTintEnabled = "PhiSelectionTintEnabled"

        var defaultValue: Any {
            switch self {
            case .userAppearanceChoice:
                return 0  // .system
            case .currentThemeId:
                return "default"
            case .themeSnapshots, .savedPalettes:
                return Data()
            case .selectionTintEnabled:
                return true
            }
        }
        
        /// Registers default preference values.
        static func registerDefaults() {
            var defaults = [String: Any]()
            for setting in allCases {
                defaults[setting.rawValue] = setting.defaultValue
            }
            UserDefaults.standard.register(defaults: defaults)
        }
    }

    // MARK: - Password Manager Settings

    /// Records the user's OOBE password-manager choice so newly created
    /// profiles can mirror it. `true` when the user picked iCloud Passwords
    /// during onboarding; new profiles then auto-install the iCloud extension.
    enum PasswordManagerSettings: String, CaseIterable {
        case autoInstallICloudPasswords
        /// `true` when the user enabled Bitwarden (onboarding or the Phi & AI
        /// settings card). Drives the master toggle and, like
        /// `autoInstallICloudPasswords`, is the OOBE choice that newly created
        /// profiles mirror to auto-install the Bitwarden extension.
        case bitwardenEnabled

        var defaultValue: Bool {
            switch self {
            case .autoInstallICloudPasswords:
                return false
            case .bitwardenEnabled:
                return false
            }
        }

        func loadValue() -> Bool {
            UserDefaults.standard.bool(forKey: rawValue, default: defaultValue)
        }

        /// Whether the user's choice has ever been recorded — distinguishes a
        /// real `false` from "never set", which gates the existing-user backfill.
        var isSet: Bool {
            UserDefaults.standard.object(forKey: rawValue) != nil
        }

        func save(_ value: Bool) {
            UserDefaults.standard.set(value, forKey: rawValue)
        }
    }

    /// Popovers shown only once; each records whether it has been shown.
    enum OneTimePopover: String, CaseIterable {
        case sidebarBottomBarArrange

        private var defaultsKey: String { "oneTimePopoverShown.\(rawValue)" }

        var hasShown: Bool {
            UserDefaults.standard.bool(forKey: defaultsKey)
        }

        func markShown() {
            UserDefaults.standard.set(true, forKey: defaultsKey)
        }
    }
}

/// Applies the settings boundary required by Guest Mode. Kept with the
/// preference definitions so launch and login lifecycle code do not depend on
/// either settings view.
enum GuestModePreferences {
    static let aiEnabledKey = PhiPreferences.AISettings.phiAIEnabled.rawValue

    @discardableResult
    static func disableAI(
        defaults: UserDefaults = .standard
    ) -> Bool {
        let didChange = defaults.bool(
            forKey: aiEnabledKey,
            default: PhiPreferences.AISettings.phiAIEnabled.defaultValue
        )

        #if ATHENA_CANARY_TRIAL
        PhiPreferences.AthenaSettings.publishBrowserAI(false, defaults: defaults)
        #else
        defaults.set(false, forKey: aiEnabledKey)
        #endif
        return didChange
    }
}

extension Notification.Name {
    /// Posted when `PhiPreferences.AgentSpaces.unstyledOperatingPageEnabled`
    /// flips, so masks and pills already on screen follow it.
    static let agentUnstyledOperatingPageDidChange =
        Notification.Name("agentUnstyledOperatingPageDidChange")
}

/// Backs `PhiPreferences.GeneralSettings.sharedValuePublisher`: one subject
/// and one defaults observer per setting, kept for the app's lifetime.
private enum SharedGeneralSettingValues {
    private static let lock = NSLock()
    private static var subjects: [PhiPreferences.GeneralSettings: CurrentValueSubject<Bool, Never>] = [:]

    static func subject(for setting: PhiPreferences.GeneralSettings) -> CurrentValueSubject<Bool, Never> {
        lock.lock()
        defer { lock.unlock() }
        if let subject = subjects[setting] { return subject }
        let subject = CurrentValueSubject<Bool, Never>(setting.loadValue())
        _ = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: nil
        ) { _ in
            let value = setting.loadValue()
            if subject.value != value { subject.send(value) }
        }
        subjects[setting] = subject
        return subject
    }
}
