// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import Combine
import AuthenticationServices
import SwiftData
import CocoaLumberjackSwift
import Kingfisher
import Auth0
#if !PHI_OSS_BUILD
import Sparkle
#endif
import WebKit
import Settings
import PostHog
import PhiDataCore

extension ApplicationState {
    @MainActor
    static var isAthenaBackgroundHidden: Bool {
        launchRole.startsHidden && (NSApp as? PhiBackgroundApplication)?.promoted != true
    }

    @MainActor
    static func promoteAthenaBrowser() -> Bool {
        guard !launchRole.isDocument else { return false }
        guard isAthenaBackgroundHidden else { return true }
        guard let app = NSApp as? PhiBackgroundApplication, app.promoteBrowser() else { return false }
        AppController.shared?.didPromoteAthenaBrowser()
        return true
    }
}

@objc class AppController: NSObject, NSApplicationDelegate {
    @IBOutlet var window: NSWindow!
    @objc static private(set)var shared: AppController!
    
    @MainActor lazy var tabArchiveCoordinator = TabArchiveCoordinator()

    var settingsWindowController: SettingsWindowController?
    private var allDownloadsWindowController: AllDownloadsWindowController?
    /// The application the settings window took the foreground from, so
    /// closing the window can hand activation back to it.
    var settingsActivationSource: NSRunningApplication?
    /// Whether `settingsWindowController` was built with the Developer pane.
    /// The pane list is fixed at window creation, so this goes stale when the
    /// General-tab "Developer mode" toggle changes while the window is open;
    /// `developerModeDidChange()` consults it to rebuild the window.
    var settingsPanesIncludeDeveloper = false

    var container: ModelContainer?
    #if !PHI_OSS_BUILD
    var updater: SPUUpdater?
    var sparkleUserDriver: PhiSparkleUserDriver?
    /// Replaces an update Sparkle fetched earlier once the feed has a newer build.
    var stagedUpdateRefresh: StagedUpdateRefresh?
    /// Sparkle update state
    var updateState: UpdateState = .idle {
        didSet {
            DispatchQueue.main.async {
                self.updateCheckForUpdateMenuItem()
            }
            if oldValue.isChecking != updateState.isChecking {
                NotificationCenter.default.post(
                    name: .sparkleUpdateCheckingDidChange,
                    object: self,
                    userInfo: ["isChecking": updateState.isChecking]
                )
            }
        }
    }
    #endif
    
    var menuObservation: NSKeyValueObservation?
    /// Refreshes the main menu when the layout mode changes, so the Tab menu's
    /// layout-dependent New Tab title follows it; a layout change swaps no
    /// menu, so `menuObservation` does not see it.
    var layoutModeMenuObservation: NSObjectProtocol?
    /// Layout mode last seen by `layoutModeMenuObservation`; the menu is
    /// refreshed only when this actually changes.
    var lastMenuLayoutMode: LayoutMode?
    var isMainMenuRefreshScheduled = false
    /// Rebuilds flag-gated menu rows once PostHog's flags land — they arrive
    /// after setup, over the network, and every menu built before then read
    /// each flag as off.
    var featureFlagObservation: NSObjectProtocol?
    var applicationActivationObservation: NSObjectProtocol?
    /// True once `PostHogSDK.shared.setup` has run; false for the whole
    /// process when the project token or host is missing.
    var isPostHogConfigured = false
    var profileSpaceSnapshotObservation: AnyCancellable?
    let applicationOpenedThrottle = ApplicationOpenedThrottle()

    // MARK: - Auth0 login gating
    private var pendingLaunchAfterLogin: Bool = true

    /// Polls cold-launch readiness without forwarding before the first regular
    /// Chromium window can safely own or precede the external open.
    private static let coldOpenURLForwardDelay: TimeInterval = 0.5
    /// Upper bound on cold-open forward deferrals (attempts × delay ≈ 4s).
    /// Standard opens then forward as a last resort; Kiosk opens request a
    /// regular window and use the longer bounded wait below.
    private static let coldOpenURLForwardMaxAttempts = 8
    /// A Kiosk cold open also lets multi-window restore visibility settle, but
    /// never holds an external URL forever if no regular window materializes.
    private static let coldKioskOpenForwardMaxAttempts = 30
    private static let postLoginKioskPresentationTimeout: TimeInterval = 10
    private var coldOpenURLForwardWorkItem: DispatchWorkItem?
    private var coldOpenURLForwardAttempts = 0
    private var pendingColdOpenForwardURLs: [ExternalOpenURL] = []
    private var pendingColdOpenRequiresSpaceReadiness = false
    private var pendingColdOpenRequiresVisibleRegularWindow = false
    private var pendingColdOpenRequiresActiveApp = false
    private var requestedRegularWindowForPendingKioskOpen = false
    private var pendingOpenURLsAwaitingBrowserAccess: [ExternalOpenURL] = []
    private var pendingKioskReturns = KioskReturnQueue()
    private var pendingBrowserAccessOpenRequiresRegularWindow = false
    private var pendingHotKioskPresentationInFlight = false
    private var pendingHotKioskPresentationWorkItem: DispatchWorkItem?
    private var screenshotExportTerminationTask: Task<Void, Never>?
    private var hasFinishedLaunching = false
    private var pendingBrowserReopen = false
    private var confirmedAthenaQuit = false
    private var crashFeedbackCoordinator: CrashFeedbackCoordinator?
    /// Cached in `applicationWillFinishLaunching`; weak — owned by `ChromiumLauncher`, not AppController.
    private weak var chromiumBridge: (any PhiChromiumBridgeProtocol)?
    /// The standalone omnibox asking for a new Kiosk's URL; see
    /// `presentNewKioskOmniBox`.
    var kioskLaunchOmniBoxPanel: KioskLaunchOmniBoxPanelController?
    private lazy var kioskGlobalShortcutRegistrar =
        KioskGlobalShortcutRegistrar { [weak self] in
            self?.newKioskWindowFromGlobalShortcut()
        }

    override init() {
        super.init()
        Self.shared = self
        // Opt out of AppKit's window-state restoration. macOS otherwise
        // re-enters native fullscreen on a previously-fullscreen window a few
        // seconds into the next launch (its own Spaces/saved-state restoration),
        // independent of Chromium's restored show-state and the window's
        // `isRestorable` — leaving restored windows fullscreen (and the reconcile
        // then orphans empty fullscreen Spaces). Chromium owns tab/session
        // restore and Phi owns window frame/Space affinity, so AppKit's
        // window-state restoration is redundant here; turning it off makes
        // restored windows come back as normal windows. Set in `init` (before
        // `applicationWillFinishLaunching`) so it lands before AppKit reads it.
        ApplicationState.launchRole.disableWindowRestoration()
    }
    
    @MainActor
    fileprivate func didPromoteAthenaBrowser() {
        #if !PHI_OSS_BUILD && !DEBUG
        // A URL may arrive before applicationDidFinishLaunching sets up updates.
        if hasFinishedLaunching && !ApplicationState.launchRole.isDisposable && updater == nil { setupSparkle() }
        #endif
    }

    /// A normal Phi quit destroys the WebContents in Athena's hidden window.
    /// Give the person a chance to keep Phi alive before closing the tabs
    /// they are using in Athena. Paired updates drain Athena through
    /// `holdForPairedUpdate` and skip this user-quit warning.
    @MainActor
    @objc(confirmAthenaPagesBeforeQuit)
    func confirmAthenaPagesBeforeQuit() -> Bool {
        if confirmedAthenaQuit { return true }
        guard AgentDirectChannelRegistry.shared.hasActiveAthenaPages else { return true }
        #if ATHENA_CANARY_TRIAL
        guard pairedUpdate == .idle else { return true }
        #endif
        let alert = NSAlert()
        alert.messageText = NSLocalizedString(
            "common.quitConfirmation.title", value: "Are you sure you want to quit Phi?",
            comment: "Quit confirmation title")
        alert.informativeText = NSLocalizedString(
            "athena.quit.pages.message",
            value: "Quitting Phi will also close all Phi tabs in Athena.",
            comment: "Quit confirmation explaining what happens to Phi tabs in Athena")
        alert.addButton(withTitle: NSLocalizedString(
            "common.quitConfirmation.quitButton", value: "Quit", comment: "Quit"))
        alert.addButton(withTitle: NSLocalizedString(
            "common.quitConfirmation.cancelButton", value: "Cancel", comment: "Cancel"))
        // A modal quit from AppKit can block the main queue which answers
        // sidebar commands. Keep a slow decision from expiring those requests.
        let channels = AgentDirectChannelRegistry.shared
        channels.sidebarQuitPrompt(visible: true)
        defer { channels.sidebarQuitPrompt(visible: false) }
        #if ATHENA_LIVE_QA
        // The signed, disposable browser has no UI. Its parent may request
        // one refusal before checking the confirmed quit on the same tabs.
        if ApplicationState.launchRole == .backgroundFixture {
            let cancel = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("cancel-quit")
            if FileManager.default.fileExists(atPath: cancel.path) {
                try? FileManager.default.removeItem(at: cancel)
                return false
            }
            // Outlast the five-second sidebar poll deadline on the main queue.
            Thread.sleep(forTimeInterval: 6)
            confirmedAthenaQuit = true
            return true
        }
        #endif
        let confirmed = alert.runModal() == .alertFirstButtonReturn
        confirmedAthenaQuit = confirmed
        return confirmed
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if ApplicationState.launchRole.isDisposable {
            // No login, token recovery, telemetry, updates or Agent listener.
            ChromiumLauncher.sharedInstance().bridge?.applicationDidFinishLaunching(notification)
            hasFinishedLaunching = true
            return
        }
        // Resolve the synchronous browser-access gate before Chromium asks
        // whether its windows may be shown. The async refresh below can still
        // recover a fresher shared credential snapshot afterwards.
        resolveBrowserAccessFromAuthentication(checkChromiumLaunchStatus: true)
        if ApplicationState.shared.isGuest || !PhiBuildCapabilities.supportsAuthentication {
            GuestModePreferences.disableAI()
        }
        let permitsSentinelLaunch: Bool
        if PhiBuildCapabilities.supportsAuthentication {
            LoginController.shared.prepareGuestMigrationRecoveryBeforeChromiumLaunch()
            if ApplicationState.shared.isGuest {
                permitsSentinelLaunch =
                    AuthManager.shared
                        .prepareGuestSessionBoundaryBeforeServiceLaunch(
                            preserveLocalRecoveryCredentials:
                                ApplicationState.shared
                                    .isGuestMigrationRecoveryInProgress
                        )
            } else {
                permitsSentinelLaunch = true
            }
            LoginController.shared.refreshLoginStatusOnLaunching()
        } else {
            permitsSentinelLaunch = true
        }
        
        #if ATHENA_CANARY_TRIAL
        PhiPreferences.AthenaSettings.publishBrowserAI(PhiPreferences.AthenaSettings.browserAIEnabled)
        #if !NIGHTLY_BUILD
        // Requests for Athena queue behind this operation.
        trialAthenaOperation = Task { @MainActor in
            replacedSentinelStopped = await SentinelHelper.stopReplacedSentinel()
        }
        #endif
        #endif
        ChromiumLauncher.sharedInstance().bridge?.applicationDidFinishLaunching(notification)
        hasFinishedLaunching = true
        // The data core (docs/phi-data-core.md) is linked in every build. This
        // call is stateless and opens no store.
        if let core = try? CoreClient.info() {
            AppLogInfo("[PhiDataCore] linked: ABI \(core.abiMajor).\(core.abiMinor), host schema \(core.hostSchema), data schema \(core.dataSchema)")
        }
        if pendingBrowserReopen {
            pendingBrowserReopen = false
            DispatchQueue.main.async { [weak self] in
                guard let self, ApplicationState.isAthenaBackgroundHidden else { return }
                _ = self.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
            }
        }
        MainActor.assumeIsolated {
            tabArchiveCoordinator.start()
            PhiUserDataFolder.removeLeftovers()
        }
        #if PHI_OSS_BUILD
        ChromiumLauncher.sharedInstance().bridge?.setMetricsReportingEnabled(false) { effectiveEnabled in
            if effectiveEnabled {
                AppLogWarn("[OSS] Failed to disable Chromium metrics reporting")
            }
        }
        #endif
        
        #if !PHI_OSS_BUILD
        // Installed here, not with the other PostHog observers: it takes its
        // first reading on subscription, and by now the Space registry is
        // warmed and Chromium has finished launching.
        if isPostHogConfigured {
            observeProfileSpaceCountsForAnalytics()
            AdaptiveDarkModePreference.updateEnabledMirror()
        }
        SentinelTelemetryConsentPublisher.shared.start()
        #endif
        
        ASWebAuthenticationSessionWebBrowserSessionManager.shared.sessionHandler = self
        
        #if !PHI_OSS_BUILD && !DEBUG
        if !ApplicationState.isAthenaBackgroundHidden { setupSparkle() }
        #endif
        setupKinfisherCache()
        
        #if !PHI_OSS_BUILD
        let crashFeedbackCoordinator = CrashFeedbackCoordinator()
        self.crashFeedbackCoordinator = crashFeedbackCoordinator
        SentryService.setup { [weak crashFeedbackCoordinator] context in
            // Delivery resumes after this launch callback has finished.
            DispatchQueue.main.async {
                crashFeedbackCoordinator?.enqueue(context)
            }
        }
        #endif
        
        MemoryUsageMonitor.shared.start()
        ThemeEditorPaletteRenderer.prewarmFields()

        DefaultExtensionManifestWriter.start()
        DispatchQueue.global(qos: .utility).async {
            PiCompanionExtensionCleanup.removeBrokenLink()
        }
        FeedbackOutboxUploader.shared.start()

        // The agent CDP socket listens for the whole app session, whether or
        // not agent browser control is switched on: an agent that connects
        // while it is off gets a consent prompt offering to turn it on, rather
        // than an endpoint that isn't there (see AgentCDPListener).
        AgentCDPListener.shared.start()
        // The Folio app connecting or quitting flips Folio's flag the way a
        // flag load does (see SaveForLaterService.featureEnabled).
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(agentCompanionsDidChange(_:)),
                                               name: .agentCompanionsDidChange,
                                               object: nil)

        NotificationCenter.default.addObserver(self,
                                               selector: #selector(phiWillTryToTerminateApplicationNotification(_:)),
                                               name: Notification.Name("PhiWillTryToTerminateApplicationNotification"),
                                               object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(phiDidCancelTerminateApplicationNotification(_:)),
                                               name: Notification.Name("PhiDidCancelTerminateApplicationNotification"),
                                               object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(loginStatusRefreshCompleted(_:)),
                                               name: .loginStatusRefreshCompleted,
                                               object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(loginCompleted(_:)),
                                               name: .loginCompleted,
                                               object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(browserAccessStateDidChange(_:)),
                                               name: .browserAccessStateDidChange,
                                               object: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(kioskExternalLinkAccessDidChange(_:)),
            name: .kioskExternalLinkAccessDidChange,
            object: nil
        )
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(mainAccountChanged(_:)),
                                               name: .mainAccountChanged,
                                               object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(forwardPendingOpenURLsOnActivation(_:)),
                                               name: NSApplication.didBecomeActiveNotification,
                                               object: nil)
        PictureInPictureActivationHandOff.shared.install()
        SharedFieldEditorUndoCleaner.install()
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(refreshSpacesMenuVisibility),
                                               name: .activeBrowserWindowDidChange,
                                               object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(spaceListDidChange),
                                               name: .spaceListDidChange,
                                               object: nil)
        // The Spaces menu lists the focused window's own Spaces (an agent
        // Space is listed only by the window hosting it), so its position →
        // Space mapping has to follow the focused window, not just the list.
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(spaceListDidChange),
                                               name: .activeBrowserWindowDidChange,
                                               object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(refreshBookmarksMenuVisibility),
                                               name: .activeBrowserWindowDidChange,
                                               object: nil)
        kioskGlobalShortcutRegistrar.start()
        
        #if ATHENA_CANARY_TRIAL
        if permitsSentinelLaunch {
            reconcileTrialAthenaSession()
            if !ApplicationState.isAthenaBackgroundHidden,
               UserDefaults.standard.string(forKey: Self.resumeAthenaKey) != nil {
                UserDefaults.standard.removeObject(forKey: Self.resumeAthenaKey)
                requestTrialAthena(.resumeAfterUpdate)
            }
        }
        #else
        if permitsSentinelLaunch,
           ApplicationState.shared.isAuthenticated {
            AuthenticatedSentinelSessionLifecycle.reconcile()
            Task.detached(priority: .utility) {
                await SentinelVersionGuard.shared.runStartupCheck()
            }
        } else {
            AuthenticatedSentinelSessionLifecycle.reconcile()
            if !permitsSentinelLaunch {
                AppLogError(
                    "Sentinel launch suppressed because the Guest " +
                    "shared-token boundary could not be established"
                )
            }
        }
        #endif
    }

    #if ATHENA_CANARY_TRIAL
    @MainActor var pairedUpdate = PairedUpdateState.idle
    @MainActor private var pendingPairedQuit: Task<Void, Never>?
    @MainActor private var pairedQuitReplies: [(Bool) -> Void] = []
    private static let resumeAthenaKey = "PhiResumeAthenaAfterPairedUpdate"

    @MainActor
    func cancelPairedUpdate() {
        let restore = pairedUpdate == .released && UserDefaults.standard.string(forKey: Self.resumeAthenaKey) != nil
        pairedUpdate = pairedUpdate.next(.cancelled)
        pendingPairedQuit?.cancel()
        if restore {
            UserDefaults.standard.removeObject(forKey: Self.resumeAthenaKey)
            requestTrialAthena(.resumeAfterUpdate)
        }
    }

    // Chromium and AppKit can each be waiting for the same companion to
    // quit. Every hold needs a reply, including during cancellation.
    @MainActor @objc(holdForPairedUpdate:)
    func holdForPairedUpdate(_ completion: @escaping (Bool) -> Void) -> Bool {
        guard pairedUpdate == .staged || pendingPairedQuit != nil else { return false }
        pairedQuitReplies.append(completion)
        guard pendingPairedQuit == nil else { return true }
        pairedUpdate = pairedUpdate.next(.terminate)
        pendingPairedQuit = Task { @MainActor in
            var stopped = false
            do {
                try Task.checkCancellation()
                trialAthenaSessionGeneration += 1
                trialAthenaPreparation?.cancel()
                await trialAthenaOperation?.value
                try Task.checkCancellation()
                // Check the update again after identity verification. Once
                // terminate() is sent, cancellation cannot take it back. Let
                // that wait finish so we know whether to restart Athena.
                stopped = try await Task { @MainActor in
                    try await stopTrialAthena(shouldStop: { pairedUpdate == .draining })
                }.value
                try Task.checkCancellation()
                let identifiers = [AthenaCanaryInstaller.identifier,
                                   AthenaPairIdentity.pageGuestIdentifier]
                let deadline = ContinuousClock.now + .seconds(10)
                while identifiers.contains(where: { id in
                    NSRunningApplication.runningApplications(withBundleIdentifier: id).contains { !$0.isTerminated }
                }) {
                    guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
                    try await Task.sleep(for: .milliseconds(100))
                }
                try Task.checkCancellation()
                guard pairedUpdate == .draining else { throw CancellationError() }
                if stopped {
                    UserDefaults.standard.set(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion"),
                                              forKey: Self.resumeAthenaKey)
                }
                pairedUpdate = pairedUpdate.next(.drained)
                AppLogInfo("Paired update: companion and its hosts have exited")
            } catch {
                pairedUpdate = pairedUpdate.next(.refused)
                if stopped { requestTrialAthena(.resumeAfterUpdate) }
                if !Task.isCancelled {
                    AppLogWarn("Paired update: companion quit did not complete")
                    reportTrialAthenaQuitFailure()
                }
            }
            // Chromium can synchronously retry from a reply.
            let ready = pairedUpdate == .released
            let replies = pairedQuitReplies
            pairedQuitReplies.removeAll()
            pendingPairedQuit = nil
            for reply in replies { reply(ready) }
        }
        return true
    }

    @MainActor
    func holdAppKitForPairedUpdate(_ reply: @escaping (Bool) -> Void) -> Bool {
        holdForPairedUpdate { [self] ready in
            // AppKit has already frozen layout persistence. A refusal before
            // Chromium announces the quit gets no browser cancellation notice.
            if !ready {
                confirmedAthenaQuit = false
                SpaceManager.shared.clearTerminating()
            }
            reply(ready)
        }
    }

    private var trialAthenaOperation: Task<Void, Never>?
    #if !NIGHTLY_BUILD
    /// Whether the replaced 2.x's Sentinel is gone, as found at launch. Athena
    /// never runs beside it on the same account.
    private var replacedSentinelStopped = false
    #endif
    private var trialAthenaPreparation: Task<AthenaCanaryInstaller.Prepared, Error>?
    private var trialAthenaSessionGeneration = 0
    @Published private(set) var preparingTrialAthena = false

    @MainActor
    private func reconcileTrialAthenaSession(onlyIfChanged: Bool = false) {
        guard !ApplicationState.launchRole.isDisposable else { return }
        let change = ApplicationState.shared.reconcileTrialIdentity(subject: AccountController.shared.account?.userID)
        if onlyIfChanged && change == .unchanged { return }
        applyTrialAthenaExtensionPolicy(change)
        // Keep Sidecar's login generation current even before promotion.
        // The hidden browser's parent already owns the companion lifecycle.
        guard !ApplicationState.isAthenaBackgroundHidden else { return }
        guard PhiPreferences.AthenaSettings.mode == .full else { return }
        switch change {
        case .unchanged, .switched:
            break
        case .signedOut:
            requestTrialAthena(.quit)
        case .signedIn:
            requestTrialAthena(PhiPreferences.AthenaSettings.openAtStartup.loadValue() ? .startInBackground : .installOnly)
        }
    }

    @MainActor
    func setTrialAthenaMode(_ mode: PhiPreferences.AthenaSettings.Mode) {
        PhiPreferences.AthenaSettings.mode = mode
        applyTrialAthenaExtensionPolicy()
        requestTrialAthena(mode == .full ? .startInBackground : .quit)
    }

    @MainActor
    private func applyTrialAthenaExtensionPolicy(_ change: ApplicationState.TrialIdentityChange = .unchanged) {
        let bridge = ChromiumLauncher.sharedInstance().bridge
        let enabled = PhiPreferences.AthenaSettings.browserAIEnabled
        PhiPreferences.AthenaSettings.publishBrowserAI(enabled)
        // The Chat button's mark is one login's, in Athena mode only. Sidecar
        // reads the next login's count after the broadcast below.
        if change != .unchanged || !PhiPreferences.AthenaSettings.athenaActive {
            ChatAttentionStore.shared.clear()
        }
        if enabled { bridge?.enablePhiExtensions() }
        if change != .unchanged {
            // Send before disabling Sidecar or creating a replacement panel. The
            // broadcast carries no account or selection data.
            _ = bridge?.broadcastMessageToExtensions(withType: "athenaSidebarIdentityChanged", payload: "{}")
        }
        for window in BrowserWindowControllersManager.shared.getAllWindows() {
            window.browserState.applyTrialSidebarPolicy(enabled: enabled, identity: change)
        }
        if !enabled { bridge?.disablePhiExtensions(false) }
        bridge?.nativeSettingsChanged(PhiPreferences.AISettings.buildConfig())
    }

    enum TrialAthenaRequest {
        case installOnly, startInBackground, openWindow, quit, resumeAfterUpdate

        @MainActor var mayStart: Bool {
            // Restore an independently running companion even in basic mode.
            // This never enables Sidecar, grants a session or changes the mode.
            if self == .resumeAfterUpdate && PhiPreferences.AthenaSettings.mode == .basic {
                return true
            }
            return PhiPreferences.AthenaSettings.athenaActive
        }
    }

    /// Athena stops its Runner asynchronously on quit. Serialize requests so
    /// switching it back on waits for the previous instance to finish exiting.
    @MainActor
    func requestTrialAthena(_ request: TrialAthenaRequest) {
        guard pairedUpdate.permitsLaunch else { return }
        if request == .quit {
            trialAthenaSessionGeneration += 1
            trialAthenaPreparation?.cancel()
        }
        let generation = trialAthenaSessionGeneration
        let previous = trialAthenaOperation
        trialAthenaOperation = Task { @MainActor in
            await previous?.value
            let id = AthenaCanaryInstaller.identifier
            if request == .quit {
                do {
                    _ = try await stopTrialAthena()
                } catch {
                    reportTrialAthenaQuitFailure()
                }
                return
            }
            guard generation == trialAthenaSessionGeneration, request.mayStart else { return }
            #if !NIGHTLY_BUILD
            guard replacedSentinelStopped else {
                reportReplacedSentinel()
                return
            }
            #endif
            let preparation = Task.detached(priority: .userInitiated) {
                try await AthenaCanaryInstaller.prepare(runningInstance: {
                    await self.runningTrialAthena()
                }) { build in
                    try await self.stopTrialAthena(olderThan: build)
                }
            }
            trialAthenaPreparation = preparation
            preparingTrialAthena = true
            defer {
                trialAthenaPreparation = nil
                preparingTrialAthena = false
            }
            do {
                let prepared = try await preparation.value
                guard generation == trialAthenaSessionGeneration, request.mayStart,
                      request != .installOnly || prepared.stoppedOlderInstance else { return }
                let configuration = NSWorkspace.OpenConfiguration()
                if request != .openWindow {
                    guard NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty else { return }
                    configuration.activates = false
                    // Athena's login-item launch path starts its services with the library window closed.
                    let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass),
                                                       eventID: AEEventID(kAEOpenApplication),
                                                       targetDescriptor: nil,
                                                       returnID: AEReturnID(kAutoGenerateReturnID),
                                                       transactionID: AETransactionID(kAnyTransactionID))
                    event.setParam(NSAppleEventDescriptor(boolean: true), forKeyword: keyAELaunchedAsLogInItem)
                    configuration.appleEvent = event
                }
                _ = try await NSWorkspace.shared.openApplication(at: prepared.url, configuration: configuration)
            } catch {
                guard generation == trialAthenaSessionGeneration, request.mayStart else { return }
                AppLogError("Athena preparation or launch failed: \(error)")
                if case AthenaCanaryInstaller.Failure.newerIncompatibleCompanion = error {
                    reportTrialAthenaError(String(format: NSLocalizedString("settings.athena.newerIncompatible",
                        value: "A newer %1$@ uses a different browser setup. Update %2$@ before opening Athena.",
                        comment: "Athena settings - Never overwrite a newer incompatible companion. %1$@ is the Athena app's name, %2$@ the browser's name"),
                        AthenaPairIdentity.appName, AthenaPairIdentity.browserName))
                    return
                }
                reportTrialAthenaError(String(format: NSLocalizedString("settings.athena.openFailed", value: "Phi could not prepare or open %@. Choose Open Athena to try again.", comment: "Athena settings - Error after installation or launch fails, with a retry action. %@ is the Athena app's name"), AthenaPairIdentity.appName))
            }
        }
    }

    /// The built-in Sidecar's request from its notice that Athena is not
    /// reached (`sidecar.openAthena`). The answer says only whether the
    /// request was taken: the sidebar sees Athena come up by connecting.
    @MainActor
    func openTrialAthena(for context: ExtensionMessageContext) -> String {
        struct Request: Decodable {
            let session: UUID
        }
        guard context.senderId == SidecarAIOutputStateStore.extensionId,
              let request = try? JSONDecoder().decode(Request.self, from: Data(context.payload.utf8)),
              ApplicationState.shared.ownsTrialSidebarSession(request.session),
              PhiPreferences.AthenaSettings.athenaActive else {
            return #"{"error":"unavailable"}"#
        }
        // The sidebar needs Athena's services, not its window: an Athena that
        // is not running starts as it does at sign-in. One that runs and is
        // still not reached shows its window, which says how its start goes.
        let running = !NSRunningApplication
            .runningApplications(withBundleIdentifier: AthenaCanaryInstaller.identifier).isEmpty
        requestTrialAthena(running ? .openWindow : .startInBackground)
        return "{}"
    }

    /// The bundle of an Athena that runs and passes the signing requirement,
    /// wherever it runs from.
    @MainActor
    private func runningTrialAthena() async -> URL? {
        let id = AthenaCanaryInstaller.identifier
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: id) where !app.isTerminated {
            let pid = app.processIdentifier
            guard let url = app.bundleURL, await Task.detached(priority: .utility, operation: {
                AgentPeerIdentity.verifiesRunningCompanion(pid: pid, identifier: id)
            }).value else { continue }
            return url
        }
        return nil
    }

    @MainActor
    private func stopTrialAthena(olderThan build: UInt64? = nil,
                                 shouldStop: () -> Bool = { true }) async throws -> Bool {
        let id = AthenaCanaryInstaller.identifier
        let candidates = Set(AthenaCanaryInstaller.candidateURLs.map { $0.resolvingSymlinksInPath() })
        var stopped = false
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: id) {
            if app.isTerminated { continue }
            guard let url = app.bundleURL else { throw CocoaError(.fileReadUnknown) }
            // A downloaded Athena may be running from a read-only App Translocation
            // mount. Verify the running code before asking that instance to quit.
            let pid = app.processIdentifier
            guard await Task.detached(priority: .utility, operation: {
                AgentPeerIdentity.verifiesRunningCompanion(pid: pid, identifier: id)
            }).value else {
                // A process that exited during verification no longer blocks the swap.
                if app.isTerminated || build == nil { continue }
                throw CocoaError(.fileReadNoPermission)
            }
            if let build {
                if try AthenaCanaryInstaller.Build(at: url).reusable(for: build) { continue }
            } else if !candidates.contains(url.resolvingSymlinksInPath()) && !url.pathComponents.contains("AppTranslocation") {
                continue
            }
            try Task.checkCancellation()
            guard shouldStop() else { return stopped }
            guard app.terminate() || app.isTerminated else { throw CocoaError(.userCancelled) }
            let deadline = ContinuousClock.now + .seconds(65)
            while !app.isTerminated && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(200))
            }
            guard app.isTerminated else { throw POSIXError(.ETIMEDOUT) }
            stopped = true
        }
        return stopped
    }

    @MainActor
    private func reportTrialAthenaQuitFailure() {
        reportTrialAthenaError(NSLocalizedString("settings.athena.quitFailed", value: "Athena is still running. Quit it from the Athena menu.", comment: "Athena settings - Error when Athena does not finish quitting"))
    }

    #if !NIGHTLY_BUILD
    /// Nothing else tells someone who never opens Settings why Athena is missing.
    @MainActor
    private func reportReplacedSentinel() {
        let message = NSLocalizedString("settings.athena.replacedSentinelRunning", value: "Phi Sentinel from your previous version of Phi is still running, so Athena can’t start yet. Wait a few minutes, then quit and reopen Phi. If this keeps happening, restart your Mac.", comment: "Athena - Error when the background app of the replaced Phi 2.x does not quit; shown in a browser window, or in Settings when it is open")
        reportTrialAthenaError(message)
        guard settingsWindowController?.window?.isVisible != true else { return }
        OverlayToastCenter.shared.show(
            title: NSLocalizedString("settings.athena.notStarted", value: "Athena didn’t start", comment: "Athena - Title of the notice in a browser window when Athena could not be started"),
            message: message, duration: 20)
    }
    #endif

    @MainActor
    private func reportTrialAthenaError(_ message: String) {
        AppLogError("Athena: \(message)")
        guard let window = settingsWindowController?.window, window.isVisible else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.beginSheetModal(for: window)
    }
    #endif

    func applicationWillFinishLaunching(_ notification: Notification) {
        bindChromiumBridgeIfNeeded()
        if ApplicationState.launchRole.isDisposable {
            UserDefaultsRegistration.registerDefaults()
            MainActor.assumeIsolated { _ = SpaceManager.shared }
            chromiumBridge?.applicationWillFinishLaunching(notification)
            return
        }

        #if ATHENA_CANARY_TRIAL
        #if !NIGHTLY_BUILD
        PhiPreferences.AthenaSettings.adoptSavedAIChoice(isGuest: ApplicationState.shared.isGuest)
        #endif
        PhiPreferences.AthenaSettings.publishBrowserAI(false)
        #endif

        // Register defaults before any settings are read.
        UserDefaultsRegistration.registerDefaults()
        setOpenExternalLinksInKioskEnabled(
            PhiPreferences.GeneralSettings.openExternalLinksInKiosk.loadValue()
        )
        setOpenKioskOnCommandOptionClickEnabled(
            PhiPreferences.GeneralSettings.openKioskOnCommandOptionClick.loadValue()
        )
        
        setupLogging()
        SentinelLanguagePreferenceSync.persistCurrentPreference()
        // Wire the shared keychain store into AppLog so its keychain errors and
        // retry recoveries land in the same log file as the rest of the app.
        // Must happen before any auth flow (login / renew / launch recovery)
        // touches `SharedAuthTokenStore`.
        SharedAuthTokenStore.shared.logDelegate = SharedAuthTokenStoreLogBridge.shared
        AppLogInfo("------------------------------  Starting: \(Self.makeClientString())  ------------------------------")
        recordLaunchVersion()

        // The startup takeover for the user-data removal mechanism runs in
        // main() (UserDataRemovalBootstrap), before Chromium reads any state.

        #if !PHI_OSS_BUILD
        // Set up PostHog before `didFinishLaunchingNotification` fires. If
        // either value is missing the app runs without analytics.
        if let token = PostHogEnv.projectToken.value,
           let host = PostHogEnv.host.value {
            let isMetricsReportingEnabled = chromiumBridge?.isMetricsReportingEnabled() ?? false
            let postHogConfig = PostHogConfig(apiKey: token, host: host)
            // The SDK's lifecycle integration maps `Application Opened` /
            // `Application Backgrounded` to `didBecomeActive` / `didResignActive`,
            // which on macOS is every Cmd-Tab in and out — ~35 pairs per user
            // per day, 265k events a week, none of them a launch. Off; the one
            // launch event we want is captured by hand below.
            postHogConfig.captureApplicationLifecycleEvents = false
            postHogConfig.reuseAnonymousId = false
            #if DEBUG
            postHogConfig.debug = true
            #endif
            postHogConfig.setBeforeSend { event in
                if PostHogIdentityResetPolicy.shouldDiscardAnonymousLaunchLifecycleEvent(
                    eventName: event.event,
                    isGuest: ApplicationState.shared.isGuest,
                    isMetricsReportingEnabled: isMetricsReportingEnabled,
                    distinctId: event.distinctId,
                    anonymousId: PostHogSDK.shared.getAnonymousId()
                ) {
                    return nil
                }
                guard event.event == "Application Opened" else { return event }
                event.properties["layout_mode"] = PhiPreferences.GeneralSettings.loadLayoutMode().rawValue
                event.properties["ai_enabled"] = PhiPreferences.AISettings.phiAIEnabled.loadValue()
                event.properties["is_guest_mode"] = ApplicationState.shared.isGuest
                return event
            }
            PostHogSDK.shared.setup(postHogConfig)
            isPostHogConfigured = true
            // Flags arrive after setup, over the network. Menus built
            // before then read every flag as off, so a flag-gated row
            // (Folio's File menu entries) would stay missing for the whole
            // session even once the flag was known. Schedule a refresh after
            // menu tracking ends so an open menu is not rebuilt in place.
            // Mirage read the same flags at its own boot, usually before
            // they loaded, so it is told the decided Folio state as well.
            featureFlagObservation = NotificationCenter.default.addObserver(
                forName: PostHogSDK.didReceiveFeatureFlags,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.reapplyFolioAvailability()
                }
            }
            AccountController.shared.reconcilePostHogIdentityForAnonymousLaunchIfNeeded(
                isMetricsReportingEnabled: isMetricsReportingEnabled
            )
            captureApplicationInstallOrUpdate()
            captureApplicationOpened()
            observeApplicationActivationForAnalytics()
            captureUserDefaultsSnapshot()
            SaveForLaterService.captureLibrarySnapshot()
        } else {
            AppLogInfo("PostHog: project token or host not set in PostHogConfig.generated.swift; skipping init")
        }
        #endif

        // Warm the Space registry before Chromium's cold-start replay can ask
        // it anything. That replay queries `coldStartEagerWindowIds` from its
        // own stack, and the singleton's first touch is what loads the restore
        // snapshot and seeds the Space list; doing it here means the answer is
        // read from memory instead of built inside the replay. A launch that
        // has no account bound yet warms nothing and the pull answers nil,
        // which is the full replay this app has always done.
        MainActor.assumeIsolated { _ = SpaceManager.shared }

        chromiumBridge?.applicationWillFinishLaunching(notification)
    }
    
    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { tabArchiveCoordinator.stop() }
        crashFeedbackCoordinator?.stop()
        coldOpenURLForwardWorkItem?.cancel()
        coldOpenURLForwardWorkItem = nil
        pendingHotKioskPresentationWorkItem?.cancel()
        pendingHotKioskPresentationWorkItem = nil
        kioskGlobalShortcutRegistrar.invalidate()
        AppLogInfo("-------applicationWillTerminate----")
        MainActor.assumeIsolated {
            LoginController.shared.recordOOBEAppTermination()
            SentinelLanguagePreferenceTerminationCoordinator
                .prepareForPhiTermination()
        }
        MemoryUsageMonitor.shared.stop()
        // Only this callback is past every veto, including beforeunload.
        MainActor.assumeIsolated { AgentDirectChannelRegistry.shared.notifySidebarQuit() }
        AgentCDPListener.shared.stop()
        // Every core mount closes before the process exits, bounded as the
        // clear-data path is (docs/phi-data-core.md, "Closing at termination").
        let closed = AccountDataCore.closeAllAtTermination(within: DataCoreDataGuards.closeBeforeClearing)
        AppLogInfo("[PhiDataCore] mounts closed at termination: \(closed ? "all" : "not within the bound")")
        if let chromiumBridge {
            chromiumBridge.applicationWillTerminate(notification)
        } else {
            AppLogWarn("[AppController] applicationWillTerminate: chromium bridge not cached; using launcher fallback")
            ChromiumLauncher.sharedInstance().bridge?.applicationWillTerminate(notification)
        }
    }
    
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        AppLogInfo("-----------------------------  Quitting: \(Self.makeClientString()) ------------------------------")
        if !MainActor.assumeIsolated({ confirmAthenaPagesBeforeQuit() }) {
            return .terminateCancel
        }
        // Note: on Cmd+Q this fires AFTER Chromium's window teardown; the restore
        // snapshot is frozen earlier, in phiWillTryToTerminateApplicationNotification.
        // Re-assert here as a backstop for any quit path that reaches this hook.
        SpaceManager.shared.markTerminating()
        // Confirmed writes can start while Chromium's own quit confirmation is up.
        // Recheck both export owners after browser teardown, without a late discard veto.
        if Self.inFlightBookmarkExportWrites > 0 || sender.windows.contains(where: {
            ($0.windowController as? ScreenshotEditorWindowController)?.hasConfirmedExport == true
        }) {
            Self.bookmarkExportTerminationPending = true
            MainActor.assumeIsolated { resumeTerminationAfterConfirmedExports() }
            return .terminateLater
        }
        #if ATHENA_CANARY_TRIAL
        if MainActor.assumeIsolated({ holdAppKitForPairedUpdate(sender.reply(toApplicationShouldTerminate:)) }) {
            return .terminateLater
        }
        #endif
        return .terminateNow
    }
    
    /// Uses the existing export termination gate; neither export owner may resume Quit early.
    @MainActor
    func resumeTerminationAfterConfirmedExports() {
        guard Self.bookmarkExportTerminationPending, screenshotExportTerminationTask == nil else { return }
        let editors = NSApp.windows.compactMap { $0.windowController as? ScreenshotEditorWindowController }
            .filter { $0.hasConfirmedExport }
        if !editors.isEmpty {
            screenshotExportTerminationTask = Task { @MainActor [self] in
                for editor in editors { await editor.waitForConfirmedExport() }
                screenshotExportTerminationTask = nil
                resumeTerminationAfterConfirmedExports() // Include writers started during the wait.
            }
            return
        }
        guard Self.inFlightBookmarkExportWrites == 0 else { return }
        Self.bookmarkExportTerminationPending = false
        #if ATHENA_CANARY_TRIAL
        if holdAppKitForPairedUpdate(NSApp.reply(toApplicationShouldTerminate:)) { return }
        #endif
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        return true
    }
    
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Closing the last window keeps the app alive, and the session data
        // behind that close is safe: Chromium defers every close in the
        // window group until SpaceManager reports the teardown settled
        // (windowGroupCloseDidSettle), so a title-bar close stores the same
        // session quitting does and a Dock reopen restores it.
        return false
    }
    
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // Phi's own Launch Services activation after a sign-in callback
        // (`CallbackForegroundReturn`) arrives as a reopen: it must not show the
        // login window, open a browser window or renew credentials.
        if CallbackForegroundReturn.consumeReopenSuppression() {
            AppLogInfo("reopen: ignored, sent by the sign-in callback's activation")
            return false
        }
        if ApplicationState.isAthenaBackgroundHidden {
            // A hidden background browser is only exposed through an explicit
            // user-facing reopen or handback.
            guard ApplicationState.launchRole.promotesOnReopen else { return false }
            guard hasFinishedLaunching else {
                pendingBrowserReopen = true
                return false
            }
            guard ApplicationState.promoteAthenaBrowser() else { return false }
            // A reopen asks for the user's browser. Only an authenticated
            // handback can promote a private sidebar window.
        }
        let canUseBrowser = !PhiBuildCapabilities.supportsAuthentication
            || ApplicationState.shared.canUseBrowser
        if !canUseBrowser {
            if !ApplicationState.shared.isGuestMigrationRecoveryInProgress {
                LoginController.shared.showLoginWindow()
            }
            return true
        } else {
            // Only renew on reopen when the access token is actually close to
            // expiring. Calling `renewCredentials()` on every reopen turned a
            // routine UX gesture into a high-frequency RT-exchange trigger and
            // amplified ferrt risk on stale RTs (see Auth0 incident
            // 2026-04-22). The periodic renew timer still handles long-term
            // freshness; this gate just removes the redundant burst on reopen.
            if ApplicationState.shared.isAuthenticated,
               AuthManager.shared.shouldRenewOnReopen() {
                AuthManager.shared.renewCredentials()
            } else {
                AppLogDebug("reopen: Guest Mode or fresh access token, skipping renew")
            }
            // AppKit has just keyed a window on the current desktop, which
            // may be a picture-in-picture window alone there; the browser
            // window takes key instead and macOS moves to its desktop.
            if PictureInPictureActivationHandOff.shared.applicationShouldHandleReopen() {
                return false
            }
            if SpaceManager.shared.revealBorrowedSidebarWindowOnBrowserReopen() {
                return true
            }
            // With no surviving browser window, spawn the persisted
            // last-active Space ourselves instead of letting Chromium's
            // reopen create the window: Chromium seeds it from its own
            // last-used-profile pref, which the window-close cascade
            // pollutes, and the coordinator then re-resolves the Space to
            // match that profile — reopening on the default Space instead
            // of the one the user closed. See
            // `SpaceManager.reopenOnPersistedSpaceIfWindowless`.
            if SpaceManager.shared.deferReopenDuringHiddenClose() {
                return false
            }
            if SpaceManager.shared.reopenOnPersistedSpaceIfWindowless() {
                return true
            }
            return ChromiumLauncher.sharedInstance().bridge?.applicationShouldHandleReopen(sender, hasVisibleWindows: hasVisibleWindows) ?? false
        }
    }
    
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard ApplicationState.shared.canUseBrowser else {
            return nil
        }
        let menu = ChromiumLauncher.sharedInstance().bridge?.applicationDockMenu(sender)
        return menu
    }
    
    func application(_ application: NSApplication, open urls: [URL]) {
        // First statement: the sender lives in the Apple event AppKit is
        // dispatching right now and is gone once this call returns.
        let sender = ExternalOpenSender.captureCurrent()
        handleExternalOpen(application, urls: urls,
                           sourceAppBundleId: sender.bundleId,
                           source: .system,
                           returnApplication: sender.returnApplication())
    }

    /// Links the Phi Chat app opened, handed over by Chromium
    /// (`PhiChromiumCoordinator.openPhiChatLinks`). External links like those
    /// from other applications, but from none of them, so no App rule applies.
    @MainActor
    func openPhiChatLinks(_ urls: [URL]) {
        handleExternalOpen(NSApp, urls: urls, sourceAppBundleId: nil,
                           source: .phiChat)
    }

    @MainActor
    private func handleExternalOpen(_ application: NSApplication,
                                    urls: [URL],
                                    sourceAppBundleId: String?,
                                    source: ExternalOpenSource,
                                    returnApplication: NSRunningApplication? = nil) {
        let steps = source.steps
        if PhiBuildCapabilities.supportsAuthentication,
           steps.resumesBrowserAuthentication {
            for url in urls where AuthManager.shared.resumeExternalBrowserAuthentication(with: url) {
                return
            }
        }

        // Launch Services can deliver an ordinary URL or file without a
        // reopen. Lift the hidden shell gate before login or window routing,
        // while leaving background opens under macOS activation policy.
        if ApplicationState.isAthenaBackgroundHidden,
           ApplicationState.launchRole.promotesForExternalOpen(urls),
           !ApplicationState.promoteAthenaBrowser() { return }

        // Before the login gate, as macOS does for another application's
        // link unless that link was opened in the background
        // (`ExternalOpenSource.Steps.activatesPhi`). Only the legacy call
        // brings Phi forward from inactive.
        if steps.activatesPhi, !NSApp.isActive {
            AppLogDebug("[coldopen] activating Phi for a Phi Chat open")
            NSApp.activate(ignoringOtherApps: true)
        }

        // AppKit delivers launch URLs between `applicationWillFinishLaunching`
        // and `applicationDidFinishLaunching`, i.e. before the latter resolves
        // the browser-access gate. Until then a signed-in user still reads the
        // persisted default (`.loginRequired`), which presented the login
        // window for a moment and then dismissed it. Resolve the gate on
        // demand, exactly as `applicationDidFinishLaunching` and Chromium's
        // window checks do, so the URL takes its ordinary path.
        if !hasFinishedLaunching {
            resolveBrowserAccessFromAuthentication(checkChromiumLaunchStatus: true)
        }

        let requiresRegularWindowBeforeKiosk =
            PhiPreferences.GeneralSettings.openExternalLinksInKiosk.loadValue()
                && !hasFinishedLaunching
        let opensInKiosk =
            PhiPreferences.GeneralSettings.openExternalLinksInKiosk.loadValue()
        let canOpenBrowser = ApplicationState.shared.canUseBrowser
            && (!opensInKiosk
                || ApplicationState.shared.canOpenExternalLinksInKiosk)

        let requests = urls.map {
            ExternalOpenURL(url: $0, sourceAppBundleId: sourceAppBundleId,
                            source: source, returnApplication: returnApplication)
        }
        if !canOpenBrowser {
            pendingOpenURLsAwaitingBrowserAccess.append(contentsOf: requests)
            pendingBrowserAccessOpenRequiresRegularWindow =
                pendingBrowserAccessOpenRequiresRegularWindow
                    || requiresRegularWindowBeforeKiosk
            if !ApplicationState.shared.canUseBrowser,
               !ApplicationState.shared.isGuestMigrationRecoveryInProgress {
                LoginController.shared.showLoginWindow()
            }
        } else {
            if steps.handlesDeeplinks, let url = urls.first,
               DeeplinkHandler.handle(url) {
                return
            }
            scheduleForwardOpenURLsToChromium(
                application: application,
                requests: requests,
                requiresRegularWindowBeforeKiosk:
                    requiresRegularWindowBeforeKiosk,
                arrivedWithBrowserAccess: true
            )
        }
    }

    /// Forwards `application(_:open:)` URLs to Chromium once the app can
    /// honor Space URL rules for them: a browser window is registered (so
    /// `PhiOpenUrlsInBrowser` doesn't call `Browser::Create` against a
    /// mid-restore session) AND the initial rule snapshot has been pushed to
    /// Chromium's routing table (forwarding earlier would resolve the URL
    /// against an empty table and open it unrouted in the last-active
    /// window). Cold launch retries in `coldOpenURLForwardDelay` steps up to
    /// `coldOpenURLForwardMaxAttempts`. Standard opens then forward as a
    /// last-resort; a cold Kiosk open asks Chromium to surface a regular window
    /// and keeps waiting so the Kiosk activates last. Every open also waits
    /// out a windowless session restore in flight (`mayForwardExternalOpenNow`).
    ///
    /// One open skips the registered-window half: one that arrived with
    /// browser access while the app is windowless with no window on its way
    /// (`SpaceManager.mayForwardExternalOpenWithoutWindow`, which also rules
    /// out a restore in flight). Its own forward creates the window.
    ///
    /// `arrivedWithBrowserAccess` is false for URLs held while browser access
    /// was unavailable. They are flushed from several access-change paths,
    /// some right before or after a post-login Chromium reopen that
    /// SpaceManager does not track, so held URLs always take the ordinary wait.
    private func scheduleForwardOpenURLsToChromium(
        application: NSApplication,
        requests: [ExternalOpenURL],
        requiresRegularWindowBeforeKiosk: Bool,
        arrivedWithBrowserAccess: Bool
    ) {
        let opensInKiosk =
            PhiPreferences.GeneralSettings.openExternalLinksInKiosk.loadValue()
        // Kiosk opens also need the initial rule snapshot because a matching
        // Space rule takes precedence over the external-link Kiosk preference.
        let requiresSpaceReadiness = true

        // Standard opens preserve the existing session-restore behavior so
        // the link lands in the restored active window. A Kiosk cold open
        // waits for Chromium's ordinary launch window instead; starting a
        // second restore here could create an extra regular window.
        if !opensInKiosk,
           requests.contains(where: { $0.source.steps.restoresWhenWindowless }) {
            SpaceManager.shared.beginSessionRestoreForExternalOpenIfEligible()
        }

        let requiresActiveApp =
            requests.contains { $0.source.steps.activatesPhi }
        let isCurrentRequestReady = isReadyToForwardOpenURLs(
            requiresSpaceReadiness: requiresSpaceReadiness,
            requiresVisibleRegularWindow: requiresRegularWindowBeforeKiosk,
            requiresActiveApp: requiresActiveApp
        )

        if !pendingColdOpenForwardURLs.isEmpty {
            pendingColdOpenForwardURLs.append(contentsOf: requests)
            pendingColdOpenRequiresSpaceReadiness =
                pendingColdOpenRequiresSpaceReadiness || requiresSpaceReadiness
            pendingColdOpenRequiresVisibleRegularWindow =
                pendingColdOpenRequiresVisibleRegularWindow
                    || requiresRegularWindowBeforeKiosk
            pendingColdOpenRequiresActiveApp =
                pendingColdOpenRequiresActiveApp || requiresActiveApp
            if isPendingColdOpenBatchReady {
                coldOpenURLForwardWorkItem?.cancel()
                coldOpenURLForwardWorkItem = nil
                forwardPendingOpenURLsToChromium(
                    application: application,
                    label: "coalesced"
                )
            } else {
                scheduleColdOpenForwardRetry(application: application)
            }
            return
        }

        if isCurrentRequestReady {
            forwardOpenURLsToChromium(
                application: application,
                requests: requests,
                label: "immediate"
            )
            return
        }

        // No window is coming for this open to wait for (nothing to restore,
        // nothing spawning, not quitting, no Guest transition): forwarding it
        // is what creates one, and waiting would only run the retries out.
        // Order-dependent: it must stay below the restore begun above, which
        // has already marked itself in flight, and below the queue, whose URLs
        // (a login flush among them) keep their place. It does not wait for
        // Phi to become active either: no window is there to become main, and
        // the one this forward creates activates Phi when it shows.
        let rulesLoaded = SpaceManager.shared.hasLoadedURLRules
        let noWindowComing = SpaceManager.shared.mayForwardExternalOpenWithoutWindow
        if arrivedWithBrowserAccess, rulesLoaded, noWindowComing {
            forwardOpenURLsToChromium(
                application: application,
                requests: requests,
                label: "windowless"
            )
            return
        }
        AppLogDebug(
            "[coldopen] urls wait for a window: "
                + "arrivedWithBrowserAccess=\(arrivedWithBrowserAccess) "
                + "rulesLoaded=\(rulesLoaded) "
                + "windowlessWithNothingComing=\(noWindowComing) "
                + "appActive=\(NSApp.isActive) "
                + "requiresActiveApp=\(requiresActiveApp)"
        )

        pendingColdOpenForwardURLs.append(contentsOf: requests)
        pendingColdOpenRequiresSpaceReadiness =
            pendingColdOpenRequiresSpaceReadiness || requiresSpaceReadiness
        pendingColdOpenRequiresVisibleRegularWindow =
            pendingColdOpenRequiresVisibleRegularWindow
                || requiresRegularWindowBeforeKiosk
        pendingColdOpenRequiresActiveApp =
            pendingColdOpenRequiresActiveApp || requiresActiveApp
        scheduleColdOpenForwardRetry(application: application)
    }

    /// Whether the queued batch (`pendingColdOpenForwardURLs`) may go out, by
    /// the requirements gathered from every open it holds. Coalescing, the
    /// retry and the activation flush all ask this one check.
    private var isPendingColdOpenBatchReady: Bool {
        isReadyToForwardOpenURLs(
            requiresSpaceReadiness: pendingColdOpenRequiresSpaceReadiness,
            requiresVisibleRegularWindow:
                pendingColdOpenRequiresVisibleRegularWindow,
            requiresActiveApp: pendingColdOpenRequiresActiveApp
        )
    }

    private func isReadyToForwardOpenURLs(
        requiresSpaceReadiness: Bool,
        requiresVisibleRegularWindow: Bool,
        requiresActiveApp: Bool
    ) -> Bool {
        let windows = BrowserWindowControllersManager.shared
        return Self.mayForwardExternalOpenNow(
            hasLoadedURLRules: SpaceManager.shared.hasLoadedURLRules,
            opensInKiosk:
                PhiPreferences.GeneralSettings.openExternalLinksInKiosk.loadValue(),
            hasWindow: windows.getFirstAvailableWindowId() != nil,
            requiresSpaceReadiness: requiresSpaceReadiness,
            requiresVisibleRegularWindow: requiresVisibleRegularWindow,
            hasVisibleRegularBrowserWindow:
                windows.hasVisibleRegularBrowserWindow,
            isSessionRestoreInFlight:
                SpaceManager.shared.isSessionRestoreInFlight,
            requiresActiveApp: requiresActiveApp,
            isAppActive: NSApp.isActive
        )
    }

    /// The rule behind `isReadyToForwardOpenURLs`. Pure and static so it is
    /// pinned by table (`ExternalOpenForwardReadinessTests`).
    ///
    /// A windowless session restore in flight holds every open, not only a
    /// cold Kiosk one, even once a restored window exists. Forwarded
    /// mid-restore, the link's Show is dropped by
    /// `SpaceManager.presentHostedWindow`, so Phi is not brought to the front,
    /// and Chromium picks the window by its last-used profile at the moment of
    /// the forward, before the restored windows have settled.
    ///
    /// `requiresActiveApp`: the batch holds a source that activates Phi
    /// itself (`ExternalOpenSource.Steps.activatesPhi`). Activation lands
    /// asynchronously, and only once it has does a window become main and
    /// Chromium's last-used profile follow it.
    static func mayForwardExternalOpenNow(
        hasLoadedURLRules: Bool,
        opensInKiosk: Bool,
        hasWindow: Bool,
        requiresSpaceReadiness: Bool,
        requiresVisibleRegularWindow: Bool,
        hasVisibleRegularBrowserWindow: Bool,
        isSessionRestoreInFlight: Bool,
        requiresActiveApp: Bool,
        isAppActive: Bool
    ) -> Bool {
        let spaceReady = !requiresSpaceReadiness
            || (hasLoadedURLRules && (opensInKiosk || hasWindow))
        let regularWindowReady = !requiresVisibleRegularWindow
            || hasVisibleRegularBrowserWindow
        let restoreSettled = !isSessionRestoreInFlight
        let activeAppReady = !requiresActiveApp || isAppActive
        return spaceReady && regularWindowReady && restoreSettled
            && activeAppReady
    }

    private func scheduleColdOpenForwardRetry(application: NSApplication) {
        guard coldOpenURLForwardWorkItem == nil else {
            AppLogDebug("[coldopen] urls appended to pending bridge forward queue")
            return
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.coldOpenURLForwardWorkItem = nil
            self.coldOpenURLForwardAttempts += 1
            let isReady = self.isPendingColdOpenBatchReady
            if !isReady,
               self.pendingColdOpenRequiresVisibleRegularWindow {
                if !BrowserWindowControllersManager.shared
                        .hasVisibleRegularBrowserWindow,
                   !self.requestedRegularWindowForPendingKioskOpen,
                   self.coldOpenURLForwardAttempts
                        >= Self.coldOpenURLForwardMaxAttempts {
                    self.requestedRegularWindowForPendingKioskOpen = true
                    ChromiumLauncher.sharedInstance().bridge?
                        .applicationShouldHandleReopen(
                            NSApp,
                            hasVisibleWindows: false
                        )
                }
                if self.coldOpenURLForwardAttempts
                    < Self.coldKioskOpenForwardMaxAttempts {
                    self.scheduleColdOpenForwardRetry(application: application)
                    return
                }
            }
            if !isReady,
               self.coldOpenURLForwardAttempts < Self.coldOpenURLForwardMaxAttempts {
                self.scheduleColdOpenForwardRetry(application: application)
                return
            }
            let label = isReady ? "deferred" : "deferred-timeout"
            self.forwardPendingOpenURLsToChromium(application: application, label: label)
        }
        coldOpenURLForwardWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.coldOpenURLForwardDelay, execute: work)
        AppLogDebug("[coldopen] urls call bridge scheduled in \(Self.coldOpenURLForwardDelay)s (attempt \(coldOpenURLForwardAttempts + 1)/\(Self.coldOpenURLForwardMaxAttempts))")
    }

    /// Forwards the queued batch as soon as Phi becomes active, instead of on
    /// the next retry, unless something else still holds it. A batch waiting
    /// for activation (a Phi Chat link) is what this is for. AppKit posts
    /// this after the window that became main, so Chromium's last-used
    /// profile already follows it.
    @objc private func forwardPendingOpenURLsOnActivation(_ notification: Notification) {
        guard !pendingColdOpenForwardURLs.isEmpty,
              isPendingColdOpenBatchReady else { return }
        coldOpenURLForwardWorkItem?.cancel()
        coldOpenURLForwardWorkItem = nil
        forwardPendingOpenURLsToChromium(application: NSApp, label: "activated")
    }

    /// Forwards the queued batch and clears the queue with every flag it
    /// gathered. The caller cancels a scheduled retry first.
    private func forwardPendingOpenURLsToChromium(application: NSApplication,
                                                  label: String) {
        let urlsToForward = pendingColdOpenForwardURLs
        pendingColdOpenForwardURLs.removeAll()
        coldOpenURLForwardAttempts = 0
        pendingColdOpenRequiresSpaceReadiness = false
        pendingColdOpenRequiresVisibleRegularWindow = false
        pendingColdOpenRequiresActiveApp = false
        requestedRegularWindowForPendingKioskOpen = false
        forwardOpenURLsToChromium(application: application,
                                  requests: urlsToForward, label: label)
    }

    private func forwardOpenURLsToChromium(application: NSApplication,
                                           requests: [ExternalOpenURL],
                                           label: String) {
        AppLogDebug("[coldopen] urls call bridge (\(label))")
        let opensInKiosk =
            PhiPreferences.GeneralSettings.openExternalLinksInKiosk.loadValue()
        let hasLoadedURLRules = SpaceManager.shared.hasLoadedURLRules
        AppLogDebug(
            "[ExternalKioskRouting] forward label=\(label) count=\(requests.count) "
                + "kioskPreference=\(opensInKiosk) "
                + "rulesLoaded=\(hasLoadedURLRules)"
        )
        // An App rule wins over every host/URL rule and over the Kiosk
        // preference for an external open. Matched URLs are opened here,
        // exempt from Chromium's host routing; the rest continue below.
        let unclaimedRequests = hasLoadedURLRules
            ? MainActor.assumeIsolated {
                routeExternalOpensBySourceAppRules(requests)
            }
            : requests
        guard !unclaimedRequests.isEmpty else { return }
        guard hasLoadedURLRules else {
            AppLogDebug(
                "[ExternalKioskRouting] bypassing URL Rule evaluation; "
                    + "forwarding directly to Chromium"
            )
            forwardOpenURLsDirectlyToChromium(
                application: application,
                requests: unclaimedRequests
            )
            return
        }
        guard opensInKiosk else {
            let requestsForChromium = MainActor.assumeIsolated {
                routeExternalOpensBySpaceRules(unclaimedRequests)
            }
            if !requestsForChromium.isEmpty {
                forwardOpenURLsDirectlyToChromium(
                    application: application,
                    requests: requestsForChromium
                )
            }
            return
        }

        let requestsForChromium = MainActor.assumeIsolated {
            let rules = SpaceManager.shared.allRules
            AppLogDebug(
                "[ExternalKioskRouting] evaluating \(unclaimedRequests.count) URL(s) "
                    + "against \(rules.count) rule(s)"
            )
            var requestsForChromium: [ExternalOpenURL] = []
            var urlsByTargetSpaceId: [String: [String]] = [:]
            for request in unclaimedRequests {
                let url = request.url
                let urlSummary = "\(url.scheme ?? "unknown")://"
                    + "\(url.host ?? "no-host")"
                let matchingRule = URLRouter.matchingRule(
                    for: url,
                    rules: rules
                )
                let matchedTarget = matchingRule?.spaceId ?? "none"
                let decision = ExternalKioskURLRuleResolver.decision(
                    for: url,
                    rules: rules
                )
                let decisionSummary: String
                switch decision {
                case .useKiosk:
                    decisionSummary = "useKiosk"
                case let .useKioskWithSpaceIdentity(targetSpaceId):
                    decisionSummary = "useKioskWithSpaceIdentity:\(targetSpaceId)"
                case let .ask(defaultSpaceId):
                    decisionSummary = "ask:\(defaultSpaceId)"
                case let .openInSpace(targetSpaceId):
                    decisionSummary = "openInSpace:\(targetSpaceId)"
                }
                AppLogDebug(
                    "[ExternalKioskRouting] url=\(urlSummary) "
                        + "matchedTarget=\(matchedTarget) "
                        + "decision=\(decisionSummary)"
                )
                switch decision {
                case .useKiosk:
                    requestsForChromium.append(request)
                case let .useKioskWithSpaceIdentity(targetSpaceId):
                    openExternalURLInKiosk(
                        url,
                        usingIdentityFromSpaceId: targetSpaceId,
                        returnApplication: request.returnApplication
                    )
                case let .ask(defaultSpaceId):
                    askForExternalURLRuleDestination(
                        url,
                        defaultSpaceId: defaultSpaceId,
                        returnApplication: request.returnApplication
                    )
                case let .openInSpace(targetSpaceId):
                    urlsByTargetSpaceId[targetSpaceId, default: []]
                        .append(url.absoluteString)
                }
            }
            for (targetSpaceId, urlStrings) in urlsByTargetSpaceId {
                SpaceManager.shared.openExternalURLs(
                    urlStrings,
                    inURLRuleTargetSpaceId: targetSpaceId
                )
            }
            return requestsForChromium
        }
        if !requestsForChromium.isEmpty {
            forwardOpenURLsDirectlyToChromium(
                application: application,
                requests: requestsForChromium
            )
        }
    }

    /// With the Kiosk preference off, opens every request whose URL rule
    /// silently targets a Space in that Space and returns the rest, in order,
    /// for Chromium. Left to Chromium, the rule is resolved against the
    /// last-active window, and `SpaceManager.routeAskedURL` then switches that
    /// window to the target Space even while another window shows it: a link
    /// from another application has no source window to keep.
    /// `SpaceManager.openExternalURLs` opens it in a window already showing
    /// the Space instead. "Ask every time" and Kiosk targets, and URLs no rule
    /// matches, keep Chromium's path. Only live targets match, as only they
    /// reach Chromium's table (`SpaceManager.pushRoutingTableToChromium`).
    @MainActor
    private func routeExternalOpensBySpaceRules(
        _ requests: [ExternalOpenURL]
    ) -> [ExternalOpenURL] {
        let manager = SpaceManager.shared
        let rules = manager.allRules.filter {
            manager.isLiveURLRuleTarget($0.spaceId)
        }
        guard !rules.isEmpty else { return requests }

        var unmatched: [ExternalOpenURL] = []
        var urlsByTargetSpaceId: [String: [String]] = [:]
        for request in requests {
            guard let rule = URLRouter.matchingRule(for: request.url, rules: rules),
                  case let .openInSpace(targetSpaceId) =
                    ExternalKioskURLRuleResolver.sourceAppRuleDecision(for: rule) else {
                unmatched.append(request)
                continue
            }
            AppLogInfo(
                "[ExternalLinks] URL rule url=\(request.url.scheme ?? "unknown")://"
                    + "\(request.url.host ?? "no-host") "
                    + "decision=openInSpace:\(targetSpaceId)"
            )
            urlsByTargetSpaceId[targetSpaceId, default: []]
                .append(request.url.absoluteString)
        }
        for (targetSpaceId, urlStrings) in urlsByTargetSpaceId {
            manager.openExternalURLs(urlStrings,
                                     inURLRuleTargetSpaceId: targetSpaceId)
        }
        return unmatched
    }

    /// Opens every request whose sender matches an App rule and returns the
    /// requests no App rule claimed, in order, for the ordinary external-open
    /// path. A rule whose target is not live is ignored, exactly as
    /// `SpaceManager.pushRoutingTableToChromium` leaves it out of Chromium's
    /// table. See docs/url-rules.md.
    @MainActor
    private func routeExternalOpensBySourceAppRules(
        _ requests: [ExternalOpenURL]
    ) -> [ExternalOpenURL] {
        let manager = SpaceManager.shared
        let appRules = manager.allRules.filter {
            $0.sourceAppBundleId != nil && manager.isLiveURLRuleTarget($0.spaceId)
        }
        guard !appRules.isEmpty else { return requests }

        var unmatched: [ExternalOpenURL] = []
        var urlsByTargetSpaceId: [String: [String]] = [:]
        for request in requests {
            guard let bundleId = request.sourceAppBundleId,
                  let rule = URLRouter.matchingSourceAppRule(bundleId: bundleId,
                                                             rules: appRules) else {
                unmatched.append(request)
                continue
            }
            let urlSummary = "\(request.url.scheme ?? "unknown")://"
                + "\(request.url.host ?? "no-host")"
            switch ExternalKioskURLRuleResolver.sourceAppRuleDecision(for: rule) {
            case let .ask(defaultSpaceId):
                AppLogInfo(
                    "[ExternalLinks] App rule sender=\(bundleId) url=\(urlSummary) "
                        + "decision=ask:\(defaultSpaceId)"
                )
                askForExternalURLRuleDestination(request.url,
                                                  defaultSpaceId: defaultSpaceId,
                                                  returnApplication: request.returnApplication)
            case .useKiosk, .useKioskWithSpaceIdentity:
                AppLogInfo(
                    "[ExternalLinks] App rule sender=\(bundleId) url=\(urlSummary) "
                        + "decision=kiosk"
                )
                if !openNewKioskWindow(url: request.url.absoluteString,
                                       bringToFront: false,
                                       returnApplication: request.returnApplication) {
                    AppLogWarn(
                        "[ExternalLinks] App rule Kiosk open failed; "
                            + "using the ordinary external-open path"
                    )
                    unmatched.append(request)
                }
            case let .openInSpace(targetSpaceId):
                AppLogInfo(
                    "[ExternalLinks] App rule sender=\(bundleId) url=\(urlSummary) "
                        + "decision=openInSpace:\(targetSpaceId)"
                )
                urlsByTargetSpaceId[targetSpaceId, default: []]
                    .append(request.url.absoluteString)
            }
        }
        for (targetSpaceId, urlStrings) in urlsByTargetSpaceId {
            manager.openExternalURLs(urlStrings,
                                     inURLRuleTargetSpaceId: targetSpaceId)
        }
        return unmatched
    }

    @MainActor
    private func openExternalURLInKiosk(
        _ url: URL,
        usingIdentityFromSpaceId targetSpaceId: String,
        returnApplication: NSRunningApplication?
    ) {
        let manager = SpaceManager.shared
        let profileId = manager.profileId(
            forURLRuleTargetSpaceId: targetSpaceId
        )
        let activeProfileId = BrowserWindowControllersManager.shared
            .activeWindowController?.profileId ?? "none"
        AppLogDebug(
            "[ExternalKioskRouting] resolved identity targetSpace=\(targetSpaceId) "
                + "targetProfile=\(profileId ?? "none") "
                + "activeProfile=\(activeProfileId)"
        )
        guard let profileId, !profileId.isEmpty else {
            AppLogWarn(
                "[ExternalKioskRouting] URL Rule target Space has no available "
                    + "profile identity: \(targetSpaceId)"
            )
            manager.openExternalURLs(
                [url.absoluteString],
                inURLRuleTargetSpaceId: targetSpaceId
            )
            return
        }
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
            AppLogWarn(
                "[ExternalKioskRouting] Chromium bridge unavailable for "
                    + "targetSpace=\(targetSpaceId) targetProfile=\(profileId)"
            )
            manager.openExternalURLs(
                [url.absoluteString],
                inURLRuleTargetSpaceId: targetSpaceId
            )
            return
        }

        AppLogDebug(
            "[ExternalKioskRouting] requesting profile load "
                + "targetSpace=\(targetSpaceId) targetProfile=\(profileId)"
        )
        bridge.ensureProfileLoaded(profileId) { success in
            AppLogDebug(
                "[ExternalKioskRouting] profile load completed "
                    + "targetSpace=\(targetSpaceId) "
                    + "targetProfile=\(profileId) success=\(success)"
            )
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    AppController.shared?.finishOpeningExternalURLInKiosk(
                        url,
                        targetSpaceId: targetSpaceId,
                        profileId: profileId,
                        profileLoadSucceeded: success,
                        returnApplication: returnApplication
                    )
                }
            }
        }
    }

    @MainActor
    private func finishOpeningExternalURLInKiosk(
        _ url: URL,
        targetSpaceId: String,
        profileId: String,
        profileLoadSucceeded: Bool,
        returnApplication: NSRunningApplication?
    ) {
        let manager = SpaceManager.shared
        guard profileLoadSucceeded else {
            AppLogWarn(
                "[ExternalKioskRouting] Failed to load URL Rule target profile "
                    + "\(profileId); opening in Space \(targetSpaceId)"
            )
            manager.openExternalURLs(
                [url.absoluteString],
                inURLRuleTargetSpaceId: targetSpaceId
            )
            return
        }
        guard openNewKioskWindow(
            url: url.absoluteString,
            bringToFront: false,
            profileId: profileId,
            preferredSpaceId: targetSpaceId,
            returnApplication: returnApplication
        ) else {
            AppLogWarn(
                "[ExternalKioskRouting] Failed to open Kiosk with URL Rule profile "
                    + "\(profileId); opening in Space \(targetSpaceId)"
            )
            manager.openExternalURLs(
                [url.absoluteString],
                inURLRuleTargetSpaceId: targetSpaceId
            )
            return
        }
        AppLogDebug(
            "[ExternalKioskRouting] Kiosk open succeeded "
                + "targetSpace=\(targetSpaceId) targetProfile=\(profileId)"
        )
    }

    /// While windowless this restores the session before it looks for a
    /// window, so that a restored window hosts the chooser. The path with the
    /// Kiosk preference off already runs in that order (chromium ADR 0020).
    private func askForExternalURLRuleDestination(
        _ url: URL,
        defaultSpaceId: String,
        returnApplication: NSRunningApplication?
    ) {
        assert(Thread.isMainThread)
        SpaceManager.shared.runAfterWindowlessRestore(
            entry: "external link's Ask rule"
        ) { [weak self] in
            self?.askForExternalURLRuleDestinationPastRestoreGate(
                url,
                defaultSpaceId: defaultSpaceId,
                returnApplication: returnApplication
            )
        }
    }

    private func askForExternalURLRuleDestinationPastRestoreGate(
        _ url: URL,
        defaultSpaceId: String,
        returnApplication: NSRunningApplication?
    ) {
        let controllers = BrowserWindowControllersManager.shared
            .getAllWindows()
        // A hosted shell is visible for every session of its slot; only the
        // presented one can host the chooser.
        let sourceController = controllers.first(where: {
            $0.browserType == .normal && $0.isPresentedOrLegacy && $0.window?.isVisible == true
        }) ?? controllers.first(where: {
            $0.isPresentedOrLegacy && $0.window?.isVisible == true
        }) ?? controllers.first
        guard let sourceController else {
            // There is no window to host the chooser. Use the rule's default
            // destination: a Kiosk default opens a Kiosk (the Space opener
            // rejects the Kiosk id), any other default opens that Space.
            AppLogWarn(
                "[ExternalLinks] Ask rule has no source window; "
                    + "opening in default destination \(defaultSpaceId)"
            )
            MainActor.assumeIsolated {
                if defaultSpaceId == SpaceManager.kioskRuleTargetId {
                    if !openNewKioskWindow(url: url.absoluteString,
                                           bringToFront: false,
                                           returnApplication: returnApplication) {
                        AppLogWarn(
                            "[ExternalLinks] Ask rule Kiosk default failed; "
                                + "using the ordinary external-open path"
                        )
                        forwardOpenURLsDirectlyToChromium(
                            application: NSApp,
                            requests: [ExternalOpenURL(
                                url: url, sourceAppBundleId: nil, source: .system,
                                returnApplication: returnApplication
                            )]
                        )
                    }
                    return
                }
                // Past the gate: this ask already passed it, and a second
                // pass after the watchdog would restore again.
                SpaceManager.shared.openExternalURLsPastRestoreGate(
                    [url.absoluteString],
                    inURLRuleTargetSpaceId: defaultSpaceId
                )
            }
            return
        }
        PhiChromiumCoordinator.shared.askSpace(
            forURL: url.absoluteString,
            defaultSpaceId: defaultSpaceId,
            sourceWindowId: Int64(sourceController.windowId),
            sourceIsNewTab: false
        )
    }

    private func forwardOpenURLsDirectlyToChromium(
        application: NSApplication,
        requests: [ExternalOpenURL]
    ) {
        if PhiPreferences.GeneralSettings.openExternalLinksInKiosk.loadValue() {
            for request in requests {
                guard let returnApplication = request.returnApplication else { continue }
                pendingKioskReturns.add(request.url, returningTo: returnApplication)
            }
        }
        ChromiumLauncher.sharedInstance().bridge?.application(
            application,
            open: requests.map(\.url)
        )
    }

    @MainActor
    func claimKioskReturnApplication(forTabURL url: String) -> NSRunningApplication? {
        pendingKioskReturns.claim(forTabURL: url)
    }
    
    func application(_ application: NSApplication, willContinueUserActivityWithType userActivityType: String) -> Bool {
        return ChromiumLauncher.sharedInstance().bridge?.application(application, willContinueUserActivityWithType: userActivityType) ?? false
    }
    
    func application(_ application: NSApplication, continue userActivity: NSUserActivity, restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        if userActivity.activityType == NSUserActivityTypeBrowsingWeb,
           let url = userActivity.webpageURL,
           PhiPreferences.GeneralSettings.openExternalLinksInKiosk.loadValue() ||
            (ApplicationState.isAthenaBackgroundHidden && ApplicationState.launchRole.promotesForExternalOpen([url])) {
            // Handoff is not an Apple event open, so it has no sender.
            handleExternalOpen(application, urls: [url], sourceAppBundleId: nil,
                               source: .system)
            restorationHandler([])
            return true
        }
        return ChromiumLauncher.sharedInstance().bridge?.application(application, continue: userActivity, restorationHandler: restorationHandler) ?? false
    }
    
    @MainActor
    @objc func phiWillTryToTerminateApplicationNotification(_ notification: Notification) {
        crashFeedbackCoordinator?.suspendForTermination()
        tabArchiveCoordinator.stop()
        // Posted (synchronously, main thread) by phi_app_controller_mac.mm's
        // -tryToTerminateApplication once the quit is past the confirm sheet and
        // the in-progress-downloads prompt, BEFORE chrome::CloseAllBrowsers()
        // tears the windows down. This is the only quit signal that fires ahead
        // of that teardown cascade (the AppKit applicationWillTerminate hook runs
        // after it). Freeze the restore snapshot here so the closing windows
        // can't drain it — the next launch then regroups restored windows into
        // their slots and re-enters fullscreen. One refusal is still ahead of
        // the teardown, a page's beforeunload prompt; it lifts the freeze again
        // through phiDidCancelTerminateApplicationNotification below.
        SpaceManager.shared.markTerminating()
    }

    @MainActor
    @objc func phiDidCancelTerminateApplicationNotification(_ notification: Notification) {
        confirmedAthenaQuit = false
        #if ATHENA_CANARY_TRIAL
        if pairedUpdate == .released {
            cancelPairedUpdate()
            pairedUpdate = pairedUpdate.next(.stage)
        }
        #endif
        // Posted (synchronously, main thread) by phi_app_controller_mac.mm when a
        // beforeunload prompt answered "stay" calls off a quit it had announced
        // above. No window has closed by then — Chromium asks every window's
        // handlers before it closes the first — so the frozen layout is still
        // the live one: lift the freeze and let layout changes persist again.
        // Nothing is written here; a change refused during the freeze is still
        // pending and lands with the next write.
        SpaceManager.shared.clearTerminating()
        crashFeedbackCoordinator?.resumeAfterCancelledTermination()
        tabArchiveCoordinator.start()
    }

    /// Re-applies `SaveForLaterService.featureEnabled` once it may have
    /// changed — PostHog's flags landing, or the Folio app connecting or
    /// quitting: the flag-gated menu rows are rebuilt (after menu tracking
    /// ends), and Mirage is told the decided state so its highlight menu and
    /// site-action auto-save follow.
    @MainActor
    func reapplyFolioAvailability() {
        refreshPrefGatedMenuItems()
        SaveForLaterService.broadcastArmedState()
    }

    /// Posted on the main thread by `AgentDirectChannelRegistry`.
    @MainActor
    @objc private func agentCompanionsDidChange(_ notification: Notification) {
        reapplyFolioAvailability()
    }

    @objc private func loginStatusRefreshCompleted(_ notification: Notification) {
        resolveBrowserAccessFromAuthentication(checkChromiumLaunchStatus: false)
        Task { @MainActor in
            self.flushPendingOpenURLsAwaitingBrowserAccess()
        }
    }

    @objc private func loginCompleted(_ notification: Notification) {
        if !PhiBuildCapabilities.supportsAuthentication {
            ApplicationState.shared.enterGuestMode()
        } else if LoginController.shared.isLoggedin() {
            ApplicationState.shared.markSignedIn()
        } else {
            resolveBrowserAccessFromAuthentication(checkChromiumLaunchStatus: false)
        }
        Task { @MainActor in
            self.flushPendingOpenURLsAwaitingBrowserAccess()
        }
    }

    @objc private func browserAccessStateDidChange(_ notification: Notification) {
        #if ATHENA_CANARY_TRIAL
        // Browser access is published synchronously on main. Sign-out closes
        // windows in this same turn; do not wait for UserDefaults or a Task.
        MainActor.assumeIsolated {
            if hasFinishedLaunching { reconcileTrialAthenaSession() }
        }
        #endif
        Task { @MainActor in
            #if !ATHENA_CANARY_TRIAL
            AuthenticatedSentinelSessionLifecycle.reconcile()
            #endif
            guard ApplicationState.shared.canUseBrowser,
                  !ApplicationState.shared
                    .isGuestAccountPromotionInProgress else {
                return
            }

            let pendingKioskOwnsPostLoginPresentation =
                self.shouldSuppressPostLoginRegularWindowForPendingKioskOpen
            self.flushPendingOpenURLsAwaitingBrowserAccess()
            ChromiumLauncher.sharedInstance().bridge?.notifyRebuildMenuAfterLogin()

            // Guest entry can happen before Chromium has created a dangling
            // window. Ask Chromium to create/reopen one only when neither a
            // live nor a dangling browser already exists.
            if !pendingKioskOwnsPostLoginPresentation,
               BrowserWindowControllersManager.shared.getFirstAvailableWindowId() == nil {
                ChromiumLauncher.sharedInstance().bridge?
                    .applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
            }
        }
    }

    @objc private func kioskExternalLinkAccessDidChange(
        _ notification: Notification
    ) {
        Task { @MainActor in
            self.flushPendingOpenURLsAwaitingBrowserAccess()
        }
    }

    @objc private func mainAccountChanged(_ notification: Notification) {
        #if ATHENA_CANARY_TRIAL
        let wasSignedIn = ApplicationState.shared.isAuthenticated
        #endif
        resolveBrowserAccessFromAuthentication(checkChromiumLaunchStatus: false)
        #if ATHENA_CANARY_TRIAL
        // A direct A -> B switch does not publish a browser-access edge.
        if wasSignedIn && ApplicationState.shared.isAuthenticated && hasFinishedLaunching {
            MainActor.assumeIsolated { reconcileTrialAthenaSession(onlyIfChanged: true) }
        }
        #endif
    }

    private func bindChromiumBridgeIfNeeded() {
        if chromiumBridge == nil {
            chromiumBridge = ChromiumLauncher.sharedInstance().bridge
        }
    }

    func setOpenExternalLinksInKioskEnabled(_ enabled: Bool) {
        bindChromiumBridgeIfNeeded()
        guard let chromiumBridge,
              chromiumBridge.responds(
                to: #selector(
                    PhiChromiumBridgeProtocol
                        .setOpenExternalLinksInKioskEnabled(_:)
                )
              ) else {
            AppLogWarn(
                "[ExternalLinks] Chromium bridge does not support Kiosk routing"
            )
            return
        }
        chromiumBridge.setOpenExternalLinksInKioskEnabled(enabled)
    }

    func setOpenKioskOnCommandOptionClickEnabled(_ enabled: Bool) {
        bindChromiumBridgeIfNeeded()
        guard let chromiumBridge,
              chromiumBridge.responds(
                to: #selector(
                    PhiChromiumBridgeProtocol
                        .setOpenKioskOnCommandOptionClickEnabled(_:)
                )
              ) else {
            AppLogWarn(
                "[Kiosk] Chromium bridge does not support Command-Option link routing"
            )
            return
        }
        chromiumBridge.setOpenKioskOnCommandOptionClickEnabled(enabled)
    }

    func setOpenKioskWithGlobalShortcutEnabled(_ enabled: Bool) {
        kioskGlobalShortcutRegistrar.setEnabled(enabled)
    }

    var kioskGlobalShortcutStatus: KioskGlobalShortcutRegistrar.Status {
        kioskGlobalShortcutRegistrar.status
    }

    func suspendKioskGlobalShortcutForRecording() -> () -> Void {
        kioskGlobalShortcutRegistrar.suspendForShortcutRecording()
    }

    @MainActor
    var shouldSuppressPostLoginRegularWindowForPendingKioskOpen: Bool {
        pendingHotKioskPresentationInFlight
            || (PhiPreferences.GeneralSettings.openExternalLinksInKiosk.loadValue()
                && !pendingOpenURLsAwaitingBrowserAccess.isEmpty
                && !pendingBrowserAccessOpenRequiresRegularWindow)
    }

    @MainActor
    private func claimPostLoginPresentationForHotKioskOpen() {
        pendingHotKioskPresentationInFlight = true
        pendingHotKioskPresentationWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.pendingHotKioskPresentationInFlight else {
                return
            }
            self.pendingHotKioskPresentationInFlight = false
            self.pendingHotKioskPresentationWorkItem = nil
            guard ApplicationState.shared.canUseBrowser,
                  BrowserWindowControllersManager.shared
                    .getFirstAvailableWindowId() == nil else {
                return
            }
            ChromiumLauncher.sharedInstance().bridge?
                .applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
        }
        pendingHotKioskPresentationWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.postLoginKioskPresentationTimeout,
            execute: work
        )
    }

    @MainActor
    func externalLinkPresentationWindowDidOpen() {
        guard pendingHotKioskPresentationInFlight else { return }
        pendingHotKioskPresentationInFlight = false
        pendingHotKioskPresentationWorkItem?.cancel()
        pendingHotKioskPresentationWorkItem = nil
    }

    @MainActor
    private func flushPendingOpenURLsAwaitingBrowserAccess() {
        guard !pendingOpenURLsAwaitingBrowserAccess.isEmpty else {
            return
        }

        let opensInKiosk =
            PhiPreferences.GeneralSettings.openExternalLinksInKiosk.loadValue()
        guard ApplicationState.shared.canUseBrowser,
              (!opensInKiosk
                || ApplicationState.shared.canOpenExternalLinksInKiosk) else {
            return
        }

        var requests = pendingOpenURLsAwaitingBrowserAccess
        pendingOpenURLsAwaitingBrowserAccess.removeAll()
        let requiresRegularWindowBeforeKiosk =
            pendingBrowserAccessOpenRequiresRegularWindow
        pendingBrowserAccessOpenRequiresRegularWindow = false
        // Only an open from macOS may be a deeplink. One that is takes the
        // other macOS opens held with it, as before; Phi Chat links held
        // beside them still open.
        if let first = requests.first(where: { $0.source.steps.handlesDeeplinks }),
           DeeplinkHandler.handle(first.url) {
            requests.removeAll { $0.source.steps.handlesDeeplinks }
            guard !requests.isEmpty else { return }
        }
        if opensInKiosk && !requiresRegularWindowBeforeKiosk {
            claimPostLoginPresentationForHotKioskOpen()
        }
        scheduleForwardOpenURLsToChromium(
            application: NSApp,
            requests: requests,
            requiresRegularWindowBeforeKiosk:
                requiresRegularWindowBeforeKiosk,
            arrivedWithBrowserAccess: false
        )
    }

    private func resolveBrowserAccessFromAuthentication(
        checkChromiumLaunchStatus: Bool
    ) {
        guard PhiBuildCapabilities.supportsAuthentication else {
            ApplicationState.shared.enterGuestMode()
            return
        }

        // A persisted Guest choice deliberately outranks credentials that were
        // staged but never committed. LoginController performs the one
        // identity-bound recovery when a migration journal exists; ordinary
        // browser-access probes must not revive that session.
        let isPersistedGuest = ApplicationState.shared.isGuest
        let isAuthenticated: Bool
        if isPersistedGuest {
            isAuthenticated = false
        } else {
            isAuthenticated = checkChromiumLaunchStatus
                ? AuthManager.shared.checkLoginStatusOnChromiumLaunch()
                : LoginController.shared.isLoggedin()
        }
        ApplicationState.shared.resolveInitialAccess(
            isAuthenticationBlocked: AuthManager.shared.isAccountDeletionInProgress,
            hasRecoverableLoginSession: isPersistedGuest
                ? false
                : AuthManager.shared.hasRecoverableLoginSession(),
            isAuthenticated: isAuthenticated
        )
    }
}

extension AppController {
    static var clientString: String?
    static func makeClientString() -> String {
        if clientString != nil { return clientString! }

        let preferredLang: String = {
            if let id = Locale.preferredLanguages.first, let lang = id.split(separator: "-").first {
                return String(lang)
            }
            return Locale.current.language.languageCode?.identifier ?? "en"
        }()

        let country = (Locale.current as NSLocale).object(forKey: .countryCode) as? String ?? "US"
        let localeStr = "\(preferredLang)-\(country)"

        let info = Bundle.main.infoDictionary ?? [:]
        let buildVersion = info["CFBundleVersion"] as? String ?? "0"
        let marketingVersion = info["CFBundleShortVersionString"] as? String ?? "0"

        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"

        let marketingWithChannel = marketingVersion

        let name = "Phi /\(buildVersion) \(marketingWithChannel) (\(localeStr)); MacOS/\(osVersion);"
        clientString = name
        return name
    }
}

extension AppController {
    private func setupKinfisherCache() {
        FaviconDataProvider.setupCache()
    }
}

extension AppController: ASWebAuthenticationSessionWebBrowserSessionHandling {
    func begin(_ request: ASWebAuthenticationSessionRequest!) {
        ChromiumLauncher.sharedInstance().bridge?.beginHandling(request)
    }
    
    func cancel(_ request: ASWebAuthenticationSessionRequest!)  {
        ChromiumLauncher.sharedInstance().bridge?.cancel(request)
    }
}

extension AppController {
    func showAllDownloads() {
        if allDownloadsWindowController == nil {
            let controller = AllDownloadsWindowController()
            controller.onClose = { [weak self] in self?.allDownloadsWindowController = nil }
            allDownloadsWindowController = controller
        }
        allDownloadsWindowController?.showWindow(nil)
        allDownloadsWindowController?.window?.makeKeyAndOrderFront(nil)
    }
}

/// Works around a system bug. SwiftUI text fields in every window edit through
/// one shared field editor. A window that goes away mid-edit leaves its typing
/// in that editor's undo history, and Undo in the next field replays it against
/// text that is gone, which throws `NSRangeException`.
@MainActor
enum SharedFieldEditorUndoCleaner {
    static func install() {
        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: nil) { notification in
            guard let window = notification.object as? NSWindow else { return }
            MainActor.assumeIsolated { removeTypingHistory(in: window) }
        }
        // Ending a sheet does not close it, and the notification names only its
        // parent; the sheet is hidden by now.
        center.addObserver(forName: NSWindow.didEndSheetNotification, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated {
                for window in NSApp.windows where !window.isVisible && !window.isMiniaturized {
                    removeTypingHistory(in: window)
                }
            }
        }
    }

    private static func removeTypingHistory(in window: NSWindow) {
        guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else { return }
        editor.undoManager?.removeAllActions()
    }
}
