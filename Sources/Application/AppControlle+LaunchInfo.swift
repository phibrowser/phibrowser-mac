// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import AppKit
import Combine
import PostHog

/// Rate-limits the activation-driven `Application Opened` PostHog event.
///
/// The SDK's lifecycle integration fired it on every `didBecomeActive` — every
/// Cmd-Tab — and a launch-only event starves active-day metrics for users who
/// never quit the browser. This sits in between: launch always emits, and a
/// later activation emits only once `minimumInterval` has passed since the
/// last emission. The last-emission time is persisted so the throttle survives
/// a relaunch. The clock and the store are injectable for tests.
final class ApplicationOpenedThrottle {
    /// Lei Zhang's review of e748d9f4: once an hour keeps daily-active metrics
    /// alive for never-quit users without the per-Cmd-Tab flood.
    static let minimumInterval: TimeInterval = 3600

    /// UserDefaults key for the last emission date.
    static let lastEmissionKey = "posthogApplicationOpenedLastEmission"

    private let now: () -> Date
    private let defaults: UserDefaults

    init(now: @escaping () -> Date = Date.init, defaults: UserDefaults = .standard) {
        self.now = now
        self.defaults = defaults
    }

    var lastEmission: Date? {
        defaults.object(forKey: Self.lastEmissionKey) as? Date
    }

    /// Whether an activation-driven emission is due: never emitted, or the
    /// last emission is at least `minimumInterval` old. An emission recorded
    /// moments ago — the launch emission, seen by the startup activation —
    /// is therefore skipped, which is what keeps launch from emitting twice.
    static func shouldEmit(lastEmission: Date?, now: Date) -> Bool {
        guard let lastEmission else { return true }
        return now.timeIntervalSince(lastEmission) >= minimumInterval
    }

    func shouldEmit() -> Bool {
        Self.shouldEmit(lastEmission: lastEmission, now: now())
    }

    func recordEmission() {
        defaults.set(now(), forKey: Self.lastEmissionKey)
    }
}

/// Reproduces the PostHog SDK's `Application Installed` / `Application
/// Updated` launch events, which the SDK's lifecycle integration stopped
/// sending when `captureApplicationLifecycleEvents` was turned off (e748d9f4).
///
/// Same UserDefaults keys, event names, property names and value types as
/// `PostHogAppLifeCycleIntegration.captureAppInstallOrUpdated`, so a user
/// upgrading from a build where the SDK wrote the keys is seen as Updated,
/// not Installed, and existing dashboards keep working. The decision is keyed
/// on the build, as in the SDK: no stored build is an install, an unchanged
/// build is nothing, anything else is an update. Store and bundle values are
/// injectable for tests.
final class ApplicationVersionEventTracker {
    static let versionKey = "PHGVersionKey"
    static let buildKey = "PHGBuildKeyV2"
    static let installedEvent = "Application Installed"
    static let updatedEvent = "Application Updated"

    private let defaults: UserDefaults
    private let currentVersion: String?
    private let currentBuild: String?

    init(defaults: UserDefaults = .standard,
         currentVersion: String? = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
         currentBuild: String? = Bundle.main.infoDictionary?["CFBundleVersion"] as? String) {
        self.defaults = defaults
        self.currentVersion = currentVersion
        self.currentBuild = currentBuild
    }

    /// The event this launch should send, if any, then records the current
    /// version and build so the next launch compares against them.
    func consumeLaunch() -> (event: String, properties: [String: Any])? {
        let previousVersion = defaults.string(forKey: Self.versionKey)
        let previousBuild = defaults.string(forKey: Self.buildKey)

        var properties: [String: Any] = [:]
        let event: String
        if let previousBuild {
            // Do not send version updates if its the same (SDK wording).
            if previousBuild == currentBuild { return nil }
            event = Self.updatedEvent
            if let previousVersion {
                properties["previous_version"] = previousVersion
            }
            properties["previous_build"] = Self.buildValue(previousBuild)
        } else {
            event = Self.installedEvent
        }

        if let currentVersion {
            properties["version"] = currentVersion
            defaults.set(currentVersion, forKey: Self.versionKey)
        }
        if let currentBuild {
            properties["build"] = Self.buildValue(currentBuild)
            defaults.set(currentBuild, forKey: Self.buildKey)
        }
        return (event, properties)
    }

    /// The SDK sends a build as an Int when it parses as one, else the string.
    private static func buildValue(_ build: String) -> Any {
        if let int = Int(build) { return int }
        return build
    }
}

/// One reading of a local store's user-facing Profile and Space counts, as
/// reported by `profile_space_snapshot`. The store identity scopes
/// deduplication across account changes; only the two counts are sent to
/// PostHog.
struct ProfileSpaceSnapshot: Equatable {
    let storeID: UUID
    let profiles: Int
    let spaces: Int

    /// How long a reading must stand before it is reported. Bulk changes (an
    /// import, a Migration run, a first sync download) then report where they
    /// end instead of every step. Reporting does not wait for sync: Spaces
    /// sync hides are left out from stored data, before the sync state loads.
    static let settleInterval: DispatchQueue.SchedulerTimeType.Stride = .seconds(2)

    /// Reduces raw readings to the ones worth reporting. A nil reading means
    /// the lists are not ready (no bound store, or a first-run store whose
    /// default Space is not seeded yet). The scheduler is injected so tests
    /// drive time by hand.
    static func reportable<Readings: Publisher, Context: Scheduler>(
        from readings: Readings,
        settlingFor interval: Context.SchedulerTimeType.Stride,
        on scheduler: Context,
        isCurrentStore: @escaping (UUID) -> Bool
    ) -> AnyPublisher<ProfileSpaceSnapshot, Never>
    where Readings.Output == ProfileSpaceSnapshot?, Readings.Failure == Never {
        readings
            // The lists republish far more often than the counts move, and a
            // repeat must not restart the settle. Applied before the unready
            // readings are dropped, so one of those ends the run: an unbind
            // or a rebind publishes one, and the reading that follows is
            // taken again even when its counts are the ones seen before.
            .removeDuplicates()
            .compactMap { $0 }
            .debounce(for: interval, scheduler: scheduler)
            // The account can change while a reading settles.
            .filter { isCurrentStore($0.storeID) }
            // After the settle, so a burst that ends on the reported counts
            // is not a change.
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
}

extension AppController {
    /// Public read-only launch context exposed to the rest of the app.
    struct LaunchContext {
        let currentVersion: String
        let currentBuild: String
        let previousVersion: String?
        let previousBuild: String?
        let previousLaunchDate: Date?
        let firstLaunchDate: Date
        let launchCount: Int
        let isFirstLaunchEver: Bool
        let isFirstLaunchForVersion: Bool
        let isFirstLaunchForBuild: Bool
        let didUpgrade: Bool
        let didDowngrade: Bool
    }
    
    static private(set) var launchContext: LaunchContext?
    
    private static let launchIOQueue = DispatchQueue(label: "cc.phi.app.launchIO", qos: .utility)
    
    private func compareVersions(_ v1: String, _ v2: String) -> ComparisonResult {
        return v1.compare(v2, options: [.numeric, .caseInsensitive])
    }
    
    func recordLaunchVersion() {
        let info = Bundle.main.infoDictionary ?? [:]
        let currentVersion = (info["CFBundleShortVersionString"] as? String) ?? "0"
        let currentBuild = (info["CFBundleVersion"] as? String) ?? "0"
        
        Self.launchIOQueue.async { [currentVersion, currentBuild] in
            let fm = FileManager.default
            let baseDir = FileSystemUtils.phiBrowserDataDirectory()
            let dirURL = URL(fileURLWithPath: baseDir, isDirectory: true)
            let fileURL = dirURL.appendingPathComponent("launch_info.json", conformingTo: .json)
            
            // Ensure directory exists
            do { try fm.createDirectory(at: dirURL, withIntermediateDirectories: true) } catch { /* ignore */ }
            
            struct LaunchRecord: Codable {
                var lastVersion: String?
                var lastBuild: String?
                var lastLaunchDate: Date?
                var firstLaunchDate: Date?
                var launchCount: Int
                var perVersionCount: [String: Int]
            }
            
            let decoder = JSONDecoder()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
            
            var record: LaunchRecord = {
                guard let data = try? Data(contentsOf: fileURL), let decoded = try? decoder.decode(LaunchRecord.self, from: data) else {
                    return LaunchRecord(lastVersion: nil, lastBuild: nil, lastLaunchDate: nil, firstLaunchDate: nil, launchCount: 0, perVersionCount: [:])
                }
                return decoded
            }()
            
            let previousVersion = record.lastVersion
            let previousBuild = record.lastBuild
            let previousLaunchDate = record.lastLaunchDate
            let now = Date()
            let firstLaunchDate = record.firstLaunchDate ?? now
            
            record.launchCount += 1
            var perVersionCount = record.perVersionCount
            perVersionCount[currentVersion] = (perVersionCount[currentVersion] ?? 0) + 1
            record.perVersionCount = perVersionCount
            
            record.lastVersion = currentVersion
            record.lastBuild = currentBuild
            record.lastLaunchDate = now
            record.firstLaunchDate = firstLaunchDate
            
            let isFirstLaunchEver = (previousVersion == nil && previousBuild == nil)
            let isFirstLaunchForVersion = (previousVersion != currentVersion)
            let isFirstLaunchForBuild = (previousBuild != currentBuild)
            
            var didUpgrade = false
            var didDowngrade = false
            if let pv = previousVersion, pv != currentVersion {
                let cmp = self.compareVersions(currentVersion, pv)
                didUpgrade = (cmp == .orderedDescending)
                didDowngrade = (cmp == .orderedAscending)
            } else if let pb = previousBuild, pb != currentBuild, let prev = Int(pb), let curr = Int(currentBuild) {
                didUpgrade = curr > prev
                didDowngrade = curr < prev
            }
            
            if let data = try? encoder.encode(record) {
                _ = try? data.write(to: fileURL, options: .atomic)
            }
            
            let ctx = LaunchContext(
                currentVersion: currentVersion,
                currentBuild: currentBuild,
                previousVersion: previousVersion,
                previousBuild: previousBuild,
                previousLaunchDate: previousLaunchDate,
                firstLaunchDate: firstLaunchDate,
                launchCount: record.launchCount,
                isFirstLaunchEver: isFirstLaunchEver,
                isFirstLaunchForVersion: isFirstLaunchForVersion,
                isFirstLaunchForBuild: isFirstLaunchForBuild,
                didUpgrade: didUpgrade,
                didDowngrade: didDowngrade
            )
            
            DispatchQueue.main.async {
                Self.launchContext = ctx
                AppLogInfo("LaunchContext => version=\(currentVersion) build=\(currentBuild) prevVersion=\(previousVersion ?? "-") prevBuild=\(previousBuild ?? "-") firstEver=\(isFirstLaunchEver) firstForVersion=\(isFirstLaunchForVersion) firstForBuild=\(isFirstLaunchForBuild) upgraded=\(didUpgrade) downgraded=\(didDowngrade) launchCount=\(record.launchCount) perVersionCount=\(perVersionCount[currentVersion] ?? 0)")
            }
        }
    }
    
    // MARK: - Default Browser Detection
    
    /// Information about the current default browser.
    struct DefaultBrowserInfo {
        /// Display name of the default browser.
        let name: String
        /// Bundle identifier of the default browser.
        let bundleIdentifier: String?
        /// Whether Phi is currently the default browser.
        let isPhiDefault: Bool
    }
    
    /// Returns information about the current default browser for HTTP/HTTPS URLs.
    static func getDefaultBrowserInfo() -> DefaultBrowserInfo {
        guard let url = URL(string: "http://example.com"),
              let defaultAppURL = LSCopyDefaultApplicationURLForURL(url as CFURL, .all, nil)?.takeRetainedValue() else {
            return DefaultBrowserInfo(name: "Unknown", bundleIdentifier: nil, isPhiDefault: false)
        }
        
        let appURL = defaultAppURL as URL
        
        guard let defaultBundle = Bundle(url: appURL) else {
            let appName = appURL.deletingPathExtension().lastPathComponent
            return DefaultBrowserInfo(name: appName.isEmpty ? "Unknown" : appName, bundleIdentifier: nil, isPhiDefault: false)
        }
        
        let bundleId = defaultBundle.bundleIdentifier
        let phiBundleId = Bundle.main.bundleIdentifier
        let isPhiDefault = (bundleId != nil && bundleId == phiBundleId)
        
        let displayName: String = {
            if let localizedName = defaultBundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, !localizedName.isEmpty {
                return localizedName
            }
            if let bundleName = defaultBundle.object(forInfoDictionaryKey: kCFBundleNameKey as String) as? String, !bundleName.isEmpty {
                return bundleName
            }
            return appURL.deletingPathExtension().lastPathComponent
        }()
        
        return DefaultBrowserInfo(name: displayName, bundleIdentifier: bundleId, isPhiDefault: isPhiDefault)
    }
    
    /// Returns whether Phi is currently the default browser.
    static func isPhiDefaultBrowser() -> Bool {
        return getDefaultBrowserInfo().isPhiDefault
    }
    
    /// Returns the display name of the current default browser.
    static func getDefaultBrowserName() -> String {
        return getDefaultBrowserInfo().name
    }

    // MARK: - Launch Preferences Analytics

    /// Captures `Application Installed` or `Application Updated` once per
    /// launch when the build changed, exactly as the SDK's lifecycle
    /// integration did before it was turned off. Runs before the launch
    /// `Application Opened`, where the SDK's `didFinishLaunching` hook sat.
    func captureApplicationInstallOrUpdate() {
        guard let launchEvent = ApplicationVersionEventTracker().consumeLaunch() else { return }
        PostHogSDK.shared.capture(launchEvent.event, properties: launchEvent.properties)
    }

    /// Captures `Application Opened` in the shape the PostHog SDK's lifecycle
    /// integration gave it (`from_background`, plus the bundle version and
    /// build on launch) so existing dashboards keep working. The SDK
    /// integration itself is off: on macOS it re-fired this on every
    /// `didBecomeActive`, i.e. every Cmd-Tab. Launch calls this unthrottled;
    /// later activations go through `captureApplicationOpenedIfDue`.
    /// `layout_mode`, `ai_enabled` and `is_guest_mode` are added by the
    /// `beforeSend` hook in `applicationWillFinishLaunching`, keyed on the
    /// event name, exactly as they were for the SDK-emitted event.
    func captureApplicationOpened(fromBackground: Bool = false) {
        var properties: [String: Any] = ["from_background": fromBackground]
        if !fromBackground {
            let info = Bundle.main.infoDictionary
            if let version = info?["CFBundleShortVersionString"] as? String {
                properties["version"] = version
            }
            if let build = info?["CFBundleVersion"] as? String {
                properties["build"] = build
            }
        }
        applicationOpenedThrottle.recordEmission()
        PostHogSDK.shared.capture("Application Opened", properties: properties)
    }

    /// Activation-driven `Application Opened`, at most once per
    /// `ApplicationOpenedThrottle.minimumInterval`. The launch emission
    /// records its own timestamp, so the activation macOS delivers as part of
    /// startup lands inside the interval and is skipped — launch never emits
    /// twice.
    func captureApplicationOpenedIfDue() {
        guard applicationOpenedThrottle.shouldEmit() else { return }
        captureApplicationOpened(fromBackground: true)
    }

    /// Reports the user-facing Profile and Space counts once they settle,
    /// starting with the launch reading. Installed only once PostHog is
    /// configured.
    func observeProfileSpaceCountsForAnalytics() {
        guard profileSpaceSnapshotObservation == nil else { return }
        let profiles = ProfileManager.shared
        let spaces = SpaceManager.shared
        profiles.refreshIfChanged()
        // @Published delivers before assignment, so count the incoming lists
        // instead of reading them back from the managers.
        let readings = profiles.$profiles.combineLatest(spaces.$spaces)
            .map { profileList, spaceList -> ProfileSpaceSnapshot? in
                guard let store = AccountController.shared.localDataAccount?.localStorage,
                      spaces.acceptsStoreAction(from: store.identifier),
                      spaces.hasStoredSpacesForAnalytics else { return nil }
                let currentProfiles = profileList.isEmpty ? ProfileManager.readProfiles() : profileList
                guard let currentProfiles else { return nil }
                return ProfileSpaceSnapshot(
                    storeID: store.identifier,
                    profiles: ProfileManager.userAssignableProfiles(in: currentProfiles).count,
                    spaces: SpaceManager.userSpaceCountForAnalytics(in: spaceList)
                )
            }
        profileSpaceSnapshotObservation = ProfileSpaceSnapshot
            .reportable(
                from: readings,
                settlingFor: ProfileSpaceSnapshot.settleInterval,
                on: DispatchQueue.main,
                isCurrentStore: { storeID in
                    AccountController.shared.localDataAccount?.localStorage.identifier == storeID
                        && spaces.acceptsStoreAction(from: storeID)
                }
            )
            .sink { snapshot in
                PostHogSDK.shared.capture("profile_space_snapshot", properties: [
                    "total_profiles": snapshot.profiles,
                    "total_spaces": snapshot.spaces,
                ])
            }
    }

    /// Emits the throttled activation event on every `didBecomeActive` for
    /// the rest of the process. Installed only once PostHog is configured.
    func observeApplicationActivationForAnalytics() {
        guard applicationActivationObservation == nil else { return }
        applicationActivationObservation = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.captureApplicationOpenedIfDue() }
        }
    }

    /// Captures the user's current preference selections once per app launch.
    func captureUserDefaultsSnapshot() {
        let defaultBrowser = Self.getDefaultBrowserInfo()
        let appearanceRawValue = UserDefaults.standard.integer(
            forKey: PhiPreferences.ThemeSettings.userAppearanceChoice.rawValue
        )
        let appearance = UserAppearanceChoice(rawValue: appearanceRawValue) ?? .system

        var properties: [String: Any] = [
            "new_tab_behavior": PhiPreferences.GeneralSettings.openNewTabPageOnCmdT.loadValue()
                ? "ntp"
                : "omnibox",
            "layout_mode": PhiPreferences.GeneralSettings.loadLayoutMode().rawValue,
            "sidebar_space_switcher_position": PhiPreferences.GeneralSettings.loadSidebarSpaceStripPosition().rawValue,
            "edge_to_edge_content_enabled": PhiPreferences.GeneralSettings.edgeToEdgeWebContent.loadValue(),
            "app_language": PhiPreferences.GeneralSettings
                .activeProcessAppLanguage().rawValue,
            "appearance": Self.analyticsValue(for: appearance),
            "selection_tint_enabled": UserDefaults.standard.bool(
                forKey: PhiPreferences.ThemeSettings.selectionTintEnabled.rawValue,
                default: true
            ),
            "default_browser_name": defaultBrowser.name,
            "default_browser_bundle_id": defaultBrowser.bundleIdentifier ?? "unknown",
            "is_phi_default_browser": defaultBrowser.isPhiDefault,
            "proactive_suggestions_enabled": PhiPreferences.AISettings.enableProactiveSuggestionsOnNTP.loadValue(),
            "automatically_add_context_enabled": PhiPreferences.AISettings.enableChatWithTabs.loadValue(),
            "email_protection_enabled": PhiPreferences.AISettings.enableEmailProtection.loadValue(),
            "peek_view_enabled": PhiPreferences.GeneralSettings.peekViewEnabled.loadValue(),
            "always_show_full_url": PhiPreferences.GeneralSettings.alwaysShowURLPath.loadValue(),
            "show_tab_previews": PhiPreferences.GeneralSettings.showTabPreviews.loadValue(),
            "double_click_to_rename_tabs_enabled": PhiPreferences.GeneralSettings.doubleClickToRenameTabs.loadValue(),
            "show_open_tab_indicators": PhiPreferences.GeneralSettings.showOpenTabIndicators.loadValue(),
            "dim_unloaded_tab_icons": PhiPreferences.GeneralSettings.showUnloadedTabIndicators.loadValue(),
            "restore_last_session_enabled": SessionRestorePreference.isEnabled,
            "short_highlight_links_enabled": PhiPreferences.GeneralSettings.shortHighlightLinksEnabled.loadValue(),
            "auto_picture_in_picture_mode": PhiPreferences.GeneralSettings.loadAutoPictureInPictureMode().rawValue,
            "mini_player_enabled": PhiPreferences.GeneralSettings.sidebarMediaPlayerEnabled.loadValue(),
            "mini_player_presentation_mode": PhiPreferences.GeneralSettings.loadSidebarMediaPresentationMode().rawValue,
            "developer_mode_enabled": PhiPreferences.AgentSpaces.developerModeEnabled,
            "cdp_agent_access_enabled": PhiPreferences.AgentSpaces.cdpAgentAccessEnabled,
            "bitwarden_enabled": PhiPreferences.PasswordManagerSettings.bitwardenEnabled.loadValue(),
            "open_external_links_in_kiosk": PhiPreferences.GeneralSettings.openExternalLinksInKiosk.loadValue(),
            "open_kiosk_on_command_option_click": PhiPreferences.GeneralSettings.openKioskOnCommandOptionClick.loadValue(),
            "auto_tab_groups_enabled": PhiPreferences.GeneralSettings.groupTabsOpenedFromLinks.loadValue(),
            "kiosk_auto_archive_enabled": PhiPreferences.GeneralSettings.loadKioskArchivePreference().interval != .off,
            "site_previews_enabled": SitePreviewSiteSettings.isEnabled(in: .standard),
            "site_previews_dot_enabled": SitePreviewSiteSettings.showsDot(in: .standard)
        ]
        let sitePreviewServices = SitePreviewSiteSettings.fetchingServices(in: .standard)
        for service in SitePreviewService.allCases {
            properties["site_previews_\(Self.analyticsName(for: service))_enabled"] = sitePreviewServices.contains(service)
        }
        // Per-Profile and stored with the account's data, which is not loaded
        // yet; read the coordinator's mirror. Unknown until its first check.
        if let tabAutoArchive = UserDefaults.standard.object(forKey: TabArchiveCoordinator.autoArchiveEnabledMirrorKey) as? Bool {
            properties["tab_auto_archive_enabled"] = tabAutoArchive
        }
        // Chromium owns this switch; read the mirror. Unknown until the first launch that writes it.
        if let adaptiveTint = UserDefaults.standard.object(forKey: AdaptiveDarkModePreference.enabledMirrorKey) as? Bool {
            properties["adaptive_tint_enabled"] = adaptiveTint
        }
        // Chromium owns these switches and is not up yet; read the Mac-side mirror.
        properties.merge(ContentBlockingAnalytics.snapshotProperties()) { current, _ in current }
        // No account is mounted yet; read the mirror of what the core said
        // about the last mount (docs/phi-data-core.md, "The launch snapshot").
        properties.merge(DataCoreLaunchAnalytics.snapshotProperties()) { current, _ in current }
        PostHogSDK.shared.capture("user_defaults_snapshot", properties: properties)
    }

    private static func analyticsName(for service: SitePreviewService) -> String {
        switch service {
        case .gmail: return "gmail"
        case .googleCalendar: return "google_calendar"
        case .linear: return "linear"
        case .notion: return "notion"
        }
    }

    private static func analyticsValue(for appearance: UserAppearanceChoice) -> String {
        switch appearance {
        case .system:
            return "system"
        case .light:
            return "light"
        case .dark:
            return "dark"
        }
    }
}
