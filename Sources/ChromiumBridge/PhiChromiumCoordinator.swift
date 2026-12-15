// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import Combine
import Foundation
import PostHog
import SwiftUI
@objc class PhiChromiumCoordinator: NSObject {
    @objc static var shared = PhiChromiumCoordinator()

    @MainActor private var sidebarSources: [Int: SidebarInspectionPanel] = [:]
    @MainActor private var sidebarInspectors: [Int: SidebarInspectionPanel] = [:]

    /// App-scoped download events for aggregate views spanning browser windows.
    let downloadEvents = PassthroughSubject<ChromiumDownloadEvent, Never>()

    /// Live ask-Space overlays keyed by the source windowId, so a second
    /// match for the same window queues behind (rather than stacks on or
    /// replaces) the prompt and dismissal can tear the right one down.
    private var activeChoosers: [Int64: NSWindow] = [:]
    private typealias AuthSelection = (requestID: UUID, host: String?, finish: (String?) -> Void)
    private var authReadinessWaits: [UUID: AnyCancellable] = [:]
    private var authRestoreWaits: [UUID: () -> Void] = [:]
    // Chromium window IDs are positive. Windowless authentication prompts
    // share one standalone chooser and its FIFO, just like a hosted chooser.
    private static let windowlessChooserID: Int64 = -1
    private var activeAuthSelections: [Int64: AuthSelection] = [:]
    /// Ask requests that arrived while a chooser was already up for the same
    /// source window, in arrival order. One chooser is shown at a time; the
    /// next one is presented when the current one is answered or declined, so
    /// no asked URL is silently replaced. Dropped (with a warning) only when
    /// the source window closes, since nothing is left to host them.
    private var pendingChooserRequests: [Int64: [(urlString: String,
                                                  defaultSpaceId: String,
                                                  sourceIsNewTab: Bool,
                                                  ordinaryNewTab: Bool,
                                                  auth: AuthSelection?)]] = [:]
    /// `willClose` observers for the source windows hosting an active chooser,
    /// keyed the same way. Drained in lockstep with `activeChoosers` so a
    /// source window closing mid-prompt can't leak its overlay NSWindow (the
    /// overlay is `isReleasedWhenClosed = false` and AppKit only detaches it
    /// from the parent, it doesn't drop our dictionary reference).
    private var chooserCloseObservers: [Int64: NSObjectProtocol] = [:]
    /// How each active chooser resolves as declined ("keep it here"), keyed
    /// the same way; used when its Space leaves the shell unanswered.
    private var chooserDeclines: [Int64: () -> Void] = [:]
    /// Crash payloads that arrived before their (cross-window-dragged) tab was
    /// created on the Mac side, keyed by Chromium tab guid. Drained by
    /// `BrowserState.handleNewTabFromChromium` when the tab appears.
    private var pendingCrashBuffer: [Int: CrashPageData] = [:]

    /// True while a backup import is creating Chromium profiles; read via the
    /// bridge by preinstalled apps to defer extension preinstall. Main-thread only.
    var isBackupImportInProgress = false

    /// Sign-out and account switch (`.mainAccountChanged`). The legacy sync key layer and sync
    /// engine that this coordinator built and tore down here are removed on the data core's
    /// branch (docs/phi-data-core.md, "The removal of the legacy layers"); what stays is the part
    /// of their teardown that did not depend on them: after a sign-out the launch snapshot's
    /// mirror describes nothing, and Chromium is told to pull the Profiles' sync info again
    /// (signed out, it gets nil, which closes its sync gate).
    @MainActor
    func accountDidChange() {
        if AccountController.shared.account == nil {
            DataCoreLaunchAnalytics.reset()
        }
        ChromiumLauncher.sharedInstance().bridge?.notifyPhiSyncKeysChanged?()
    }
}

extension PhiChromiumCoordinator: PhiChromiumBridgeDelegate {
    func shouldEnablePhiExtensions() -> Bool {
        #if ATHENA_CANARY_TRIAL
        PhiPreferences.AthenaSettings.browserAIEnabled
        #else
        PhiBuildCapabilities.supportsAI && PhiPreferences.AISettings.phiAIEnabled.loadValue()
        #endif
    }

    /// Chromium is about to replay a profile's session at cold start and is
    /// asking which windows to rebuild now. Answered from the restore
    /// snapshot already in memory; nil keeps the full replay. Synchronous by
    /// contract — the replay is waiting on this stack.
    func coldStartEagerWindowIds() -> [NSNumber]? {
        MainActor.assumeIsolated { SpaceManager.shared.coldStartEagerWindowIds() }
    }

    func coldStartRestorePlan() -> [String: [NSNumber]]? {
        MainActor.assumeIsolated { SpaceManager.shared.coldStartRestorePlan() }
    }

    /// Which profiles own this cold start's eager windows, so the replay can
    /// start with one that will hand a window back. Same gate, classification
    /// and tick as the plan above; nil keeps Chromium's stored order.
    func coldStartPreferredProfiles() -> [String]? {
        MainActor.assumeIsolated { SpaceManager.shared.coldStartPreferredProfiles() }
    }

    /// What that replay actually parked, per profile, as it happens.
    func coldStartParkedGhostWindows(
        _ parkedWindowIdsByProfileId: [String: [NSNumber]]
    ) {
        let windowIdsByProfileId = parkedWindowIdsByProfileId.mapValues {
            $0.map(\.intValue)
        }
        MainActor.assumeIsolated {
            SpaceManager.shared.applyColdStartParkedGhostReceipt(
                windowIdsByProfileId: windowIdsByProfileId)
        }
    }

    /// The receipt with the replay half: the same parked registry, plus
    /// which profile's replay this receipt settles and the saved window ids
    /// that replay matched — the cold-start repair hook. A framework that
    /// knows this selector calls it INSTEAD of the plain one above.
    func coldStartParkedGhostWindows(
        _ parkedWindowIdsByProfileId: [String: [NSNumber]],
        replayedForProfile profileBasename: String,
        replayedWindowIds: [NSNumber]
    ) {
        let windowIdsByProfileId = parkedWindowIdsByProfileId.mapValues {
            $0.map(\.intValue)
        }
        MainActor.assumeIsolated {
            SpaceManager.shared.applyColdStartReplayReceipt(
                windowIdsByProfileId: windowIdsByProfileId,
                reportingProfileId: profileBasename,
                replayedWindowIds: replayedWindowIds.map(\.intValue))
        }
    }

    /// Source of truth for the browser-process DevTools gate that blocks
    /// remote-debugging clients from the user's own Spaces. Read live per gated
    /// command, so the Settings toggle applies without a relaunch.
    func agentUserSpaceOperationsEnabled() -> Bool {
        PhiPreferences.AgentSpaces.userSpaceOperationsEnabled
    }

    /// A CDP client drove a tab in one of the user's own Spaces. The app has no
    /// other way to see this — page automation rides a socket it handed to
    /// Chromium — so the mask follows these reports rather than a driver's
    /// goodwill. Delivered on the UI thread, which is the main thread.
    func agentDidOperateUserSpaceTab(_ tabId: Int64, windowId: Int64, sessionId: Int64) {
        guard Thread.isMainThread else {
            assertionFailure("agentDidOperateUserSpaceTab off the main thread")
            return
        }
        MainActor.assumeIsolated {
            AgentUserSpaceDriveRegistry.shared.didOperate(
                tabId: tabId.intValue, windowId: windowId.intValue, sessionId: sessionId)
        }
    }

    /// The same session is working on the tab without driving it. Only keeps
    /// an existing mask alive — a reading agent never claims a page.
    func agentDidObserveUserSpaceTab(_ tabId: Int64, windowId: Int64, sessionId: Int64) {
        guard Thread.isMainThread else {
            assertionFailure("agentDidObserveUserSpaceTab off the main thread")
            return
        }
        MainActor.assumeIsolated {
            AgentUserSpaceDriveRegistry.shared.didObserve(
                tabId: tabId.intValue, windowId: windowId.intValue, sessionId: sessionId)
        }
    }

    /// That driving session ended — the real close event behind the mask, as
    /// opposed to the idle timeout that would otherwise be the only signal.
    func agentDidStopOperatingUserSpaceTab(_ tabId: Int64, sessionId: Int64) {
        guard Thread.isMainThread else {
            assertionFailure("agentDidStopOperatingUserSpaceTab off the main thread")
            return
        }
        MainActor.assumeIsolated {
            AgentUserSpaceDriveRegistry.shared.didStop(
                tabId: tabId.intValue, sessionId: sessionId)
        }
    }

    func isBackupImporting() -> Bool { isBackupImportInProgress }

    /// The "New tab behavior" setting, read live: New Tab Page lets Chromium
    /// refill an emptied window and seed a new one with a tab; Omnibox makes
    /// it enter placeholder mode instead, and the session controller opens
    /// the omnibox over it (`openOmniBoxForEmptyWindowIfConfigured`).
    func shouldAutoCreateTabInEmptyWindow() -> Bool {
        PhiPreferences.GeneralSettings.openNewTabPageOnCmdT.loadValue()
    }

    func shouldAutoInstallICloudPasswords() -> Bool {
        PhiPreferences.PasswordManagerSettings.autoInstallICloudPasswords.loadValue()
    }

    @objc(isShortHighlightLinkEnabled)
    func isShortHighlightLinkEnabled() -> Bool {
        PhiPreferences.GeneralSettings.shortHighlightLinksEnabled.loadValue()
    }

    func isAutoPictureInPictureEnabled() -> Bool {
        PhiPreferences.GeneralSettings.loadAutoPictureInPictureMode() != .off
    }

    func isAutoPipParkEnabled() -> Bool {
        PhiPreferences.GeneralSettings.loadAutoPictureInPictureMode() == .parked
    }

    @objc(isPictureInPictureOnFullscreenDesktopsEnabled)
    func isPictureInPictureOnFullscreenDesktopsEnabled() -> Bool {
        PhiPreferences.GeneralSettings.loadPictureInPictureOnFullscreenDesktops()
    }
    
    func handleExtensionMessage(_ type: String, payload: String, requestId: String, senderId: String) -> String? {
        return ExtensionMessageRouter.shared.handle(type: type, payload: payload, requestId: requestId, senderId: senderId)
    }

    func toggleChatSidebar(_ show: NSNumber?) {
        toggleChatSidebar(show, windowId: -1)
    }

    /// `windowId` is the calling tab's Browser window (-1 without a tab). In
    /// hosted mode the active controller is the Space on screen, which a tab
    /// in a background Space calling this is not.
    func toggleChatSidebar(_ show: NSNumber?, windowId: Int64) {
        let manager = BrowserWindowControllersManager.shared
        let owner = windowId >= 0 ? manager.getBrowserState(for: Int(windowId)) : nil
        guard let state = owner ?? manager.activeWindowController?.browserState else {
            return
        }
        if let show {
            state.toggleAIChat(!show.boolValue)
        } else {
            state.toggleAIChat()
        }
    }

    func showFeedbackDialog() {
        BrowserWindowControllersManager.shared.activeWindowController?.showFeedbackWindow()
    }

    func downloadEventOccurred(_ eventType: DownloadEventType, guid: String,
                               downloadItem: (any DownloadItemWrapper)?, profileId: String,
                               isOffTheRecord: Bool) {
        let eventName: String
        switch eventType {
        case .created: eventName = "CREATED"
        case .updated: eventName = "UPDATED"
        case .completed: eventName = "COMPLETED"
        case .cancelled: eventName = "CANCELLED"
        case .interrupted: eventName = "INTERRUPTED"
        case .paused: eventName = "PAUSED"
        case .resumed: eventName = "RESUMED"
        case .removed: eventName = "REMOVED"
        case .destroyed: eventName = "DESTROYED"
        case .opened: eventName = "OPENED"
        @unknown default: eventName = "UNKNOWN"
        }
        
        if let item = downloadItem {
            AppLogDebug("📥 [Download] Event: \(eventName), GUID: \(guid), File: \(item.fileNameToReportUser), Progress: \(item.percentComplete)%, State: \(item.state), Speed: \(item.currentSpeed) B/s")
        } else {
            AppLogDebug("📥 [Download] Event: \(eventName), GUID: \(guid), Item: nil")
        }

        downloadEvents.send(.init(eventType: eventType, guid: guid, wrapper: downloadItem,
                                  profileId: profileId, isOffTheRecord: isOffTheRecord))
        
        // Downloads are profile-scoped, so every open window needs the update.
        for controller in BrowserWindowControllersManager.shared.getAllWindows() {
            guard controller.browserState.profileId == profileId,
                  controller.browserState.isIncognito == isOffTheRecord else { continue }
            controller.browserState.downloadsManager.handleDownloadEvent(
                eventType: eventType,
                guid: guid,
                wrapper: downloadItem,
                profileId: profileId
            )
        }
    }
    
    func keyEquivalentOverride(forCommand commandId: Int32) -> [String : Any]? {
        let id = Int(commandId)

        guard let state = Shortcuts.chromiumOverrideState(for: id) else {
            return nil
        }
        
        if state.inheritsDefaults {
            return ["excludedKeyEquivalents": state.excludedKeys.map { key in
                let equivalent = key.menuKeyEquivalent
                return ["keyEquivalent": equivalent.characters,
                        "modifierFlags": equivalent.modifiers.rawValue] as [String: Any]
            }]
        }
        if let key = state.key {
            let menuKey = key.menuKeyEquivalent
            return [
                "keyEquivalent": menuKey.characters,
                "modifierFlags": menuKey.modifiers.rawValue
            ]
        } else {
            return [
                "keyEquivalent": "",
                "modifierFlags": 0
            ]
        }
    }
    
    func getNativeSettings() -> String {
        return PhiPreferences.AISettings.buildConfig()
    }
    
    func handleDeeplink(withUrlString urlString: String, windowId: Int64) -> Bool {
        return DeeplinkHandler.handle(urlString)
    }

    /// The Phi Chat app's links, which Chromium hands over as external links
    /// (chromium ADR 0019). Taken whatever the app's state: the external-open
    /// path decides what happens to them. A batch with a link `URL` cannot
    /// hold is declined whole, and Chromium opens it itself.
    func openPhiChatLinks(_ urlStrings: [String]) -> Bool {
        let urls = urlStrings.compactMap(URL.init(string:))
        guard urls.count == urlStrings.count,
              let appController = AppController.shared else { return false }
        MainActor.assumeIsolated { appController.openPhiChatLinks(urls) }
        return true
    }

    func resolveAuthenticationKiosk(for url: URL, requestID: UUID,
                                    completion: @escaping (PhiAuthenticationKioskDecision, String?, Bool) -> Void) {
        MainActor.assumeIsolated {
            let manager = SpaceManager.shared
            guard manager.hasLoadedURLRules, let storeID = manager.storeIdentifier,
                  canOpenExternalLinksInKiosk() else {
                waitForAuthenticationReadiness(requestID: requestID, manager: manager) { [weak self] sameStore in
                    guard let self, sameStore else {
                        completion(.unavailable, nil, false)
                        return
                    }
                    resolveAuthenticationKiosk(for: url, requestID: requestID, completion: completion)
                }
                LoginController.shared.orderFrontLoginWindowIfNeeded()
                return
            }
            let finish: (String?) -> Void = { [weak self] spaceID in
                guard let spaceID else {
                    completion(.canceled, nil, false)
                    return
                }
                guard self?.canOpenExternalLinksInKiosk() == true,
                      manager.acceptsStoreAction(from: storeID), manager.isLiveURLRuleTarget(spaceID) else {
                    completion(.unavailable, nil, false)
                    return
                }
                if spaceID == SpaceManager.kioskRuleTargetId {
                    completion(.proceed, nil, false)
                } else if SpaceManager.isIncognitoSpaceId(spaceID) {
                    completion(.proceed, SpaceManager.incognitoProfileId, true)
                } else {
                    let profile = manager.profileId(forURLRuleTargetSpaceId: spaceID)
                    completion(profile?.isEmpty == false ? .proceed : .unavailable, profile, false)
                }
            }
            let rules = manager.allRules.filter { manager.isLiveURLRuleTarget($0.spaceId) }
            switch ExternalKioskURLRuleResolver.decision(for: url, rules: rules) {
            case .useKiosk:
                finish(SpaceManager.kioskRuleTargetId)
            case let .useKioskWithSpaceIdentity(target), let .openInSpace(target):
                finish(target)
            case let .ask(defaultSpaceId):
                authRestoreWaits[requestID] = { [weak self] in
                    guard let self, manager.acceptsStoreAction(from: storeID) else {
                        completion(.unavailable, nil, false)
                        return
                    }
                    let controllers = BrowserWindowControllersManager.shared
                    let candidates = [controllers.activeWindowController].compactMap { $0 } + controllers.getAllWindows()
                    presentAuthenticationChooser(candidates: candidates, requestURL: url, defaultSpaceId: defaultSpaceId,
                                                 requestID: requestID, finish: finish)
                }
                manager.runAfterWindowlessRestore(entry: "authentication Ask rule") { [weak self] in
                    self?.authRestoreWaits.removeValue(forKey: requestID)?()
                }
            }
        }
    }

    @MainActor
    func presentAuthenticationChooser(candidates: [BrowserWindowController], requestURL: URL, defaultSpaceId: String,
                                      requestID: UUID, finish: @escaping (String?) -> Void) {
        let hosts = candidates.filter(\.isPresentedOrLegacy)
        let source = hosts.first { $0.window?.isVisible == true }
            ?? hosts.first { $0.window?.isMiniaturized == true }
        if let window = source?.window, window.isMiniaturized {
            window.deminiaturize(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        presentChooser(forURL: "", defaultSpaceId: defaultSpaceId,
                       sourceWindowId: source.map { Int64($0.windowId) } ?? Self.windowlessChooserID,
                       sourceIsNewTab: false,
                       auth: (requestID, requestURL.host(), finish))
    }

    @MainActor
    func waitForAuthenticationReadiness(requestID: UUID, manager: SpaceManager,
                                        timeout: DispatchQueue.SchedulerTimeType.Stride = .seconds(300),
                                        completion: @escaping (Bool) -> Void) {
        let originalStore = manager.storeIdentifier
        let center = NotificationCenter.default
        // Deliver after the binding transaction, including @Published's willSet.
        let readiness = manager.$hasLoadedURLRules.map { _ in () }
            .merge(with: center.publisher(for: .browserAccessStateDidChange).map { _ in () },
                   center.publisher(for: .kioskExternalLinkAccessDidChange).map { _ in () })
            .receive(on: DispatchQueue.main)
            .map { false }
        let deadline = Just(true).delay(for: timeout, scheduler: DispatchQueue.main)
        authReadinessWaits[requestID] = readiness.merge(with: deadline)
            .sink { [weak self] expired in
                guard let self, authReadinessWaits[requestID] != nil else { return }
                if expired {
                    authReadinessWaits.removeValue(forKey: requestID)
                    completion(false)
                    return
                }
                guard manager.hasLoadedURLRules, let currentStore = manager.storeIdentifier,
                      canOpenExternalLinksInKiosk() else { return }
                authReadinessWaits.removeValue(forKey: requestID)
                completion(originalStore == nil || originalStore == currentStore)
            }
    }

    func cancelAuthenticationKioskSelection(_ requestID: UUID) {
        MainActor.assumeIsolated {
            authReadinessWaits.removeValue(forKey: requestID)
            authRestoreWaits.removeValue(forKey: requestID)
            for (windowID, queue) in pendingChooserRequests {
                if let index = queue.firstIndex(where: { $0.auth?.requestID == requestID }) {
                    var remaining = queue
                    remaining.remove(at: index)
                    pendingChooserRequests[windowID] = remaining.isEmpty ? nil : remaining
                    return
                }
            }
            if let windowID = activeAuthSelections.first(where: { $0.value.requestID == requestID })?.key {
                dismissChooser(windowId: windowID)
                presentNextQueuedChooser(windowId: windowID)
            }
        }
    }

    /// A navigation matched a Space URL rule whose action is "ask every time"
    /// and Chromium cancelled it. Dims the source window and presents the
    /// destination chooser (current Space first, Kiosk in a separate final
    /// section); opens the URL in the chosen destination, or keeps it in the
    /// source window if the user declines. Owns the prompt + routing so
    /// Chromium stays out of the UI and Space-window lifecycle. A request for
    /// a window that already shows a chooser waits in that window's FIFO queue.
    func askSpace(forURL urlString: String, defaultSpaceId: String, sourceWindowId: Int64, sourceIsNewTab: Bool) {
        Task { @MainActor in
            self.presentChooser(forURL: urlString,
                                defaultSpaceId: defaultSpaceId,
                                sourceWindowId: sourceWindowId,
                                sourceIsNewTab: sourceIsNewTab)
        }
    }

    @objc(askSpaceForURL:defaultSpaceId:sourceWindowId:sourceIsNewTab:ordinaryNewTab:)
    func askSpace(forURL urlString: String, defaultSpaceId: String, sourceWindowId: Int64,
                  sourceIsNewTab: Bool, ordinaryNewTab: Bool) {
        Task { @MainActor in
            self.presentChooser(forURL: urlString, defaultSpaceId: defaultSpaceId,
                                sourceWindowId: sourceWindowId, sourceIsNewTab: sourceIsNewTab,
                                ordinaryNewTab: ordinaryNewTab)
        }
    }

    @MainActor
    private func presentChooser(forURL urlString: String, defaultSpaceId: String, sourceWindowId: Int64, sourceIsNewTab: Bool, ordinaryNewTab: Bool = false, auth: AuthSelection? = nil) {
        if activeChoosers[sourceWindowId] != nil {
            pendingChooserRequests[sourceWindowId, default: []].append(
                (urlString: urlString,
                 defaultSpaceId: defaultSpaceId,
                 sourceIsNewTab: sourceIsNewTab, ordinaryNewTab: ordinaryNewTab, auth: auth))
            return
        }
        let manager = SpaceManager.shared
        let spaces = manager.spaces
        let standalone = auth != nil && sourceWindowId == Self.windowlessChooserID
        let controller = BrowserWindowControllersManager.shared.controller(for: Int(sourceWindowId))
        let sourceWindow = controller?.window
        guard standalone || (sourceWindow != nil && (auth != nil || !spaces.isEmpty)) else {
            if let auth {
                auth.finish(nil)
                return
            }
            // A Kiosk default with no source Browser: the Kiosk sentinel in
            // `routeAskedURL` inherits the source Browser's profile, which
            // is gone, so open a Kiosk directly and fall back to the default
            // Space if that fails.
            if defaultSpaceId == SpaceManager.kioskRuleTargetId,
               BrowserWindowControllersManager.shared
                   .controller(for: Int(sourceWindowId)) == nil {
                if AppController.shared?.openNewKioskWindow(
                    url: urlString, bringToFront: false) != true {
                    AppLogWarn("[SpaceChooser] Kiosk default failed without a source window; opening in the default Space")
                    manager.routeAskedURL(urlString,
                                          toSpaceId: manager.currentDefaultSpaceId,
                                          sourceWindowId: sourceWindowId,
                                          sourceIsNewTab: sourceIsNewTab, ordinaryNewTab: ordinaryNewTab)
                }
                return
            }
            // No Spaces to choose from, or the source window is gone — fall
            // back to the rule's default Space rather than dropping the URL.
            manager.routeAskedURL(urlString,
                                  toSpaceId: spaces.isEmpty ? nil : defaultSpaceId,
                                  sourceWindowId: sourceWindowId,
                                  sourceIsNewTab: sourceIsNewTab, ordinaryNewTab: ordinaryNewTab)
            return
        }
        // Hosted mode: `window` is the shell, which shows another Space
        // while this one is in the background (an agent Space navigating,
        // a redirect after a switch). Nobody can answer for it, so the
        // navigation stays where it started, as a decline would keep it.
        guard standalone || controller?.isPresentedOrLegacy == true else {
            if let auth {
                auth.finish(nil)
                return
            }
            AppLogInfo("[SpaceChooser] source window \(sourceWindowId) is not on screen; keeping the URL in its Space")
            manager.routeAskedURL(urlString,
                                  toSpaceId: nil,
                                  sourceWindowId: sourceWindowId,
                                  sourceIsNewTab: sourceIsNewTab, ordinaryNewTab: ordinaryNewTab)
            return
        }

        // List the current Space first, then the rest in their order.
        // Live Incognito Spaces collapse into ONE generic "Incognito"
        // choice: its id is the rules' generic target, which
        // `routeAskedURL` resolves to the first live Incognito Space —
        // creating one when none exists — so the choice is always
        // offered. It leads when the navigation started in an Incognito
        // Space (that Space is then the resolution target) and trails
        // the user Spaces otherwise.
        let currentSpaceId = controller?.spaceId ?? manager.currentDefaultSpaceId
        let currentIsIncognito = SpaceManager.isIncognitoSpaceId(currentSpaceId)
        let userSpaces = spaces.filter { !SpaceManager.isIncognitoSpaceId($0.spaceId) }
        var ordered = userSpaces.filter { $0.spaceId == currentSpaceId }
            + userSpaces.filter { $0.spaceId != currentSpaceId }
        let incognitoTarget = manager.incognitoRuleTargetSpace()
        if currentIsIncognito {
            ordered.insert(incognitoTarget, at: 0)
        } else {
            ordered.append(incognitoTarget)
        }
        // Kiosk is an action destination, not a Space. Keep it last and
        // visually separate from all regular/Incognito Space choices.
        ordered.append(manager.kioskRuleTargetSpace())

        // Resolve each Space's theme (pinned theme + custom overlay
        // opacity) for the source window's appearance, so a row's tint
        // matches what that Space actually looks like.
        let appearance = (sourceWindow?.effectiveAppearance ?? NSApp.effectiveAppearance).phiAppearance
        let items: [SpaceChooserItem] = ordered.map { space in
            if space.spaceId == SpaceManager.kioskRuleTargetId {
                return SpaceChooserItem(
                    id: space.spaceId,
                    name: space.name,
                    iconName: space.iconName,
                    isCurrent: false,
                    startsSection: true,
                    themeColor: Color.primary.opacity(0.08),
                    textColor: .primary)
            }
            let theme = manager.resolvedTheme(forSpaceId: space.spaceId)
            let themeNSColor = theme.color(for: .themeColor, appearance: appearance)
            // Contrast is computed on the opaque color, then the row is
            // tinted with the theme's overlay opacity (the Opacity setting)
            // so the item background is translucent like the box.
            let legible: NSColor = themeNSColor.isLight() ? .black : .white
            let opacity = theme.windowOverlayOpacity(for: appearance)
            // The generic Incognito choice is "current" whenever the
            // navigation started in any Incognito Space — that Space is
            // what the choice resolves to.
            let isCurrent = !standalone && (space.spaceId == currentSpaceId
                || (currentIsIncognito && space.spaceId == SpaceManager.incognitoRuleTargetId))
            return SpaceChooserItem(
                id: space.spaceId,
                name: space.name,
                iconName: space.iconName,
                isCurrent: isCurrent,
                startsSection: false,
                themeColor: Color(nsColor: themeNSColor.withAlphaComponent(opacity)),
                textColor: Color(nsColor: legible))
        }

        // The box's translucency follows the current Space's resolved
        // overlay opacity, so it matches the window it sits over.
        let currentTheme = manager.resolvedTheme(forSpaceId: currentSpaceId)
        let boxBackground = Color(
            nsColor: currentTheme.color(for: .windowOverlayBackground, appearance: appearance))

        let resolve = auth?.finish ?? { chosen in
            manager.routeAskedURL(urlString, toSpaceId: chosen, sourceWindowId: sourceWindowId,
                                  sourceIsNewTab: sourceIsNewTab, ordinaryNewTab: ordinaryNewTab)
        }
        let chooser = SpaceChooserView(items: items, defaultSpaceId: defaultSpaceId, boxBackground: boxBackground,
                                       isStandalone: standalone, authenticationHost: auth?.host) { [weak self] chosen in
            if let auth, self?.activeAuthSelections[sourceWindowId]?.requestID != auth.requestID { return }
            self?.dismissChooser(windowId: sourceWindowId)
            resolve(chosen)
            self?.presentNextQueuedChooser(windowId: sourceWindowId)
        }

        let hosting = NSHostingView(rootView: chooser)
        let overlay = SpaceChooserOverlayWindow(
            contentRect: sourceWindow?.frame ?? NSRect(origin: .zero, size: hosting.fittingSize),
            styleMask: standalone ? [.titled, .closable] : .borderless,
            backing: .buffered,
            defer: false)
        overlay.isReleasedWhenClosed = false
        overlay.contentView = hosting
        if let sourceWindow {
            overlay.isOpaque = false
            overlay.backgroundColor = .clear
            overlay.hasShadow = false
            overlay.setFrame(sourceWindow.frame, display: false)
            sourceWindow.addChildWindow(overlay, ordered: .above)
        } else {
            overlay.title = NSLocalizedString("sidebar.spaceChooser.signInTitle", value: "Choose a Space to sign in",
                                              comment: "Title of the standalone Space chooser for a sign-in request")
            overlay.level = .floating
            overlay.center()
        }
        overlay.makeKeyAndOrderFront(nil)
        self.activeChoosers[sourceWindowId] = overlay
        activeAuthSelections[sourceWindowId] = auth
        self.chooserDeclines[sourceWindowId] = { resolve(nil) }
        // Tear the prompt down if the source window closes underneath it,
        // so a stranded entry can't accumulate for the session. The token
        // is removed in `dismissChooser`. Hosted mode watches the source
        // Space's own Browser window: the shell outlives it.
        self.chooserCloseObservers[sourceWindowId] = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: controller?.lifecycleWindow ?? sourceWindow ?? overlay,
            queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    let selection = self?.activeAuthSelections[sourceWindowId]
                    self?.dismissChooser(windowId: sourceWindowId)
                    selection?.finish(nil)
                    if standalone {
                        self?.presentNextQueuedChooser(windowId: sourceWindowId)
                    } else {
                        self?.dropQueuedChoosers(windowId: sourceWindowId)
                    }
                }
            }
    }

    /// Presents the oldest queued ask for `windowId` once its chooser was
    /// answered. A request that resolves without a chooser (its window left
    /// the screen, so it is kept in place) moves straight on to the next one.
    @MainActor
    private func presentNextQueuedChooser(windowId: Int64) {
        while activeChoosers[windowId] == nil,
              var queue = pendingChooserRequests[windowId],
              !queue.isEmpty {
            let next = queue.removeFirst()
            pendingChooserRequests[windowId] = queue.isEmpty ? nil : queue
            presentChooser(forURL: next.urlString,
                           defaultSpaceId: next.defaultSpaceId,
                           sourceWindowId: windowId,
                           sourceIsNewTab: next.sourceIsNewTab, ordinaryNewTab: next.ordinaryNewTab, auth: next.auth)
        }
    }

    /// The source window closed with asks still queued behind its chooser.
    /// There is no window left to host them, so they are dropped and logged.
    @MainActor
    private func dropQueuedChoosers(windowId: Int64) {
        guard let queue = pendingChooserRequests.removeValue(forKey: windowId),
              !queue.isEmpty else { return }
        for request in queue { request.auth?.finish(nil) }
        AppLogWarn("[SpaceChooser] source window \(windowId) closed; dropping \(queue.count) queued ask prompt(s)")
    }

    /// The user picked a Space from the web-content right-click "Open link as"
    /// submenu. Open `urlString` in that Space, reusing the ask-Space routing
    /// path which activates (cold-spawning if needed) the target Space's window
    /// and opens the URL there, bypassing Space URL routing for the re-open.
    func openLink(inSpace spaceId: String, url urlString: String, sourceWindowId: Int64) {
        Task { @MainActor in
            // Right-click "Open link as <Space>" always originates from a real
            // page (you right-clicked a link), never a new tab — so no in-place
            // open / NTP reset.
            SpaceManager.shared.routeAskedURL(urlString,
                                              toSpaceId: spaceId,
                                              sourceWindowId: sourceWindowId,
                                              sourceIsNewTab: false)
        }
    }

    /// A silent Space URL rule auto-routed `urlString` to `spaceId`, a Space
    /// the source window is not in, so Chromium cancelled the navigation and
    /// asked us to surface the Space. Reuse the ask-Space routing path, which
    /// activates (cold-spawning if needed) the target Space's window in the
    /// source window's slot and opens the URL there, bypassing Space URL
    /// routing for the re-open so the same rule doesn't re-match in a loop.
    func routeURL(inSpace spaceId: String, url urlString: String, sourceWindowId: Int64) {
        Task { @MainActor in
            // Silent auto-route to a Space the source window is not in. The stranded
            // source NTP (if any) is reset on the Chromium side via
            // `refreshNewTabInWindow`, so pass false here to avoid resetting it
            // twice; this path is always a Space switch, never an in-place open.
            SpaceManager.shared.routeAskedURL(urlString,
                                              toSpaceId: spaceId,
                                              sourceWindowId: sourceWindowId,
                                              sourceIsNewTab: false)
        }
    }

    @objc(routeURLInSpace:url:sourceWindowId:ordinaryNewTab:sourceIsNewTab:)
    func routeURL(inSpace spaceId: String, url urlString: String, sourceWindowId: Int64,
                  ordinaryNewTab: Bool, sourceIsNewTab: Bool) {
        Task { @MainActor in
            SpaceManager.shared.routeAskedURL(urlString, toSpaceId: spaceId,
                                              sourceWindowId: sourceWindowId,
                                              sourceIsNewTab: sourceIsNewTab,
                                              ordinaryNewTab: ordinaryNewTab)
        }
    }

    /// A Space URL rule routed a new-tab navigation to a different Space (the
    /// URL opened elsewhere). Reset the source window's active new-tab page back
    /// to a clean state. Used by the auto-route-to-an-open-window path, which is
    /// handled entirely on the Chromium side and so signals the refresh here.
    func refreshNewTab(inWindow windowId: Int64) {
        Task { @MainActor in
            SpaceManager.shared.refreshActiveNewTab(inWindow: windowId)
        }
    }

    /// Tears down the ask-Space overlay for `windowId`, if any, and returns
    /// key focus to the parent window. Always called on the main thread (the
    /// presenting Task and the SwiftUI button actions both run there).
    /// Hosted mode: the chooser's Space is leaving the shell with the prompt
    /// unanswered. The overlay belongs to the shell, so it would stay over the
    /// next Space; resolve it the way a decline does.
    func declineChooser(windowId: Int64) {
        guard let decline = chooserDeclines[windowId] else { return }
        dismissChooser(windowId: windowId)
        decline()
        // The Space is leaving the shell, so nobody can answer the asks queued
        // behind this one either; keep each URL in its Space, in order.
        let queued = pendingChooserRequests.removeValue(forKey: windowId) ?? []
        for request in queued {
            if let auth = request.auth {
                auth.finish(nil)
                continue
            }
            MainActor.assumeIsolated {
                SpaceManager.shared.routeAskedURL(request.urlString,
                                                  toSpaceId: nil,
                                                  sourceWindowId: windowId,
                                                  sourceIsNewTab: request.sourceIsNewTab,
                                                  ordinaryNewTab: request.ordinaryNewTab)
            }
        }
    }

    private func dismissChooser(windowId: Int64) {
        activeAuthSelections.removeValue(forKey: windowId)
        chooserDeclines.removeValue(forKey: windowId)
        if let token = chooserCloseObservers.removeValue(forKey: windowId) {
            NotificationCenter.default.removeObserver(token)
        }
        guard let overlay = activeChoosers.removeValue(forKey: windowId) else { return }
        let parent = overlay.parent
        parent?.removeChildWindow(overlay)
        overlay.orderOut(nil)
        parent?.makeKey()
    }
    
    func importStarted(_ browserType: BrowserType) {
        AppLogDebug("importStarted type: \(browserType)")
    }
    
    func importItemProgress(_ browserType: BrowserType, started: Bool) {
        AppLogDebug("importItemProgress type: \(browserType), started: \(started)")
    }
    
    func importCompleted(_ browserType: BrowserType, success: Bool) {
        AppLogDebug("importCompleted type: \(browserType), success: \(success)")
        
        NotificationCenter.default.post(
            name: .browserImportCompleted,
            object: nil,
            userInfo: [
                "browserType": browserType.rawValue,
                "success": success
            ]
        )
    }
    
    func canShowChromiumWindow() -> Bool {
        guard PhiBuildCapabilities.supportsAuthentication else {
            return true
        }

        if ApplicationState.shared.isGuest {
            let canUseBrowser = ApplicationState.shared.canUseBrowser
            AppLogDebug(
                "🌐 [Chromium] persisted Guest browser access check: " +
                "\(canUseBrowser)"
            )
            return canUseBrowser
        }

        let isAuthenticated = AuthManager.shared.checkLoginStatusOnChromiumLaunch()
        ApplicationState.shared.resolveInitialAccess(
            isAuthenticationBlocked: AuthManager.shared.isAccountDeletionInProgress,
            hasRecoverableLoginSession: AuthManager.shared.hasRecoverableLoginSession(),
            isAuthenticated: isAuthenticated
        )
        let canUseBrowser = ApplicationState.shared.canUseBrowser
        AppLogDebug(
            "🌐 [Chromium] browser access check: \(canUseBrowser), " +
            "authenticated: \(ApplicationState.shared.isAuthenticated)"
        )
        return canUseBrowser
    }

    func canOpenExternalLinksInKiosk() -> Bool {
        guard PhiBuildCapabilities.supportsAuthentication else {
            return true
        }
        return ApplicationState.shared.canOpenExternalLinksInKiosk
    }

    func isPhiGuestMode() -> Bool {
        !PhiBuildCapabilities.supportsAuthentication
            || ApplicationState.shared.isGuest
    }

    func isMemoryCollectionEnabled(forProfileId profileId: String) -> Bool {
        MainActor.assumeIsolated { ProfileMemoryCollection.isEnabled(profileID: profileId) }
    }

    /// Returns the current Phi account identity from the same per-account
    /// profile cache used by the Mac account settings page. The ID-token
    /// identity covers the short window before the init prefetch completes.
    func getPhiAccountInfo() -> [String: Any]? {
        guard PhiBuildCapabilities.supportsAuthentication else { return nil }
        guard ApplicationState.shared.isAuthenticated else { return nil }
        guard let account = AccountController.shared.account else { return nil }
        let profile: Profile? = account.userDefaults.codableValue(
            forKey: AccountUserDefaults.DefaultsKey.cachedProfile.rawValue
        )

        var info: [String: Any] = [:]
        if let profile, profile.auth0_id == account.userID {
            if !profile.name.isEmpty { info["nickname"] = profile.name }
            if !profile.email.isEmpty { info["email"] = profile.email }
        } else if let user = account.userInfo {
            if let name = user.name, !name.isEmpty { info["nickname"] = name }
            if let email = user.email, !email.isEmpty { info["email"] = email }
        }
        if let avatarPNG = AccountController.shared.avatarPNG(for: account) {
            info["avatarPNG"] = avatarPNG
        }
        return info.isEmpty ? nil : info
    }

    /// Sync identity belongs to the native session, not to its renewable bearer
    /// token. In particular, a reauthentication grace session remains signed in.
    func getPhiSyncAccountInfo() -> [String: Any]? {
        guard Thread.isMainThread else {
            assertionFailure("getPhiSyncAccountInfo off the main thread")
            return nil
        }
        return MainActor.assumeIsolated {
            guard PhiBuildCapabilities.supportsAuthentication,
                  !ApplicationState.shared.isGuest,
                  !AuthManager.shared.isAccountDeletionInProgress else { return [:] }
            if ApplicationState.shared.isAuthenticated,
               let account = AccountController.shared.account {
                return ["subject": account.userID, "email": account.userInfo?.email ?? ""]
            }
            // During launch the persisted session can precede AccountController
            // hydration. Do not report a sign-out while it is being restored.
            return AuthManager.shared.hasRecoverableLoginSession() ? nil : [:]
        }
    }

    /// Hot path: Chromium pulls per-profile sync info synchronously on the UI
    /// thread. Mirror `showCrashPage`'s assert-and-skip convention rather than
    /// trapping if it ever arrives off-main.
    ///
    /// On the data core's integration branch it answers from the core (step
    /// A6): the passphrase that the signed-in account's mount holds for the
    /// Profile in memory (`AccountDataCore.chromiumKeys`), with the Profile of
    /// the account from the same answer, in the legacy layer's keys. Nil for
    /// the guest, the open-source build and a Profile without a held
    /// passphrase.
    @objc(getPhiProfileSyncInfo:)
    func getPhiProfileSyncInfo(_ profileId: String) -> [String: Any]? {
        guard Thread.isMainThread else {
            assertionFailure("getPhiProfileSyncInfo off the main thread")
            return nil
        }
        guard PhiBuildCapabilities.supportsAuthentication, !ApplicationState.shared.isGuest,
              let account = AccountController.shared.account,
              let info = account.dataCore.chromiumKeys.info(for: profileId) else { return nil }
        return ["uuid": info.accountProfile, "passphrase": info.passphrase]
    }

    func showLoginUI() {
        guard PhiBuildCapabilities.supportsAuthentication else { return }
        AppLogInfo("🌐 [Chromium] showLoginUI called by Chromium")
        Task { @MainActor in
            LoginController.shared.showLoginWindow()
        }
    }

    /// The settings page asked to export the signed-in account's data. The
    /// native side owns the access token, verification UI and Oblivion calls.
    func startPhiAccountDataExport() {
        guard ApplicationState.shared.isAuthenticated else {
            AppLogWarn(
                "🌐 [Chromium] Ignoring account data export without an " +
                "authenticated browser session"
            )
            return
        }
        AppLogInfo("🌐 [Chromium] startPhiAccountDataExport called by Chromium")
        Task { @MainActor in
            AccountDataExportController.shared.start()
        }
    }

    /// The settings page asked to delete the Phi account and its data. The
    /// hop off this call is required: presenting from inside it would run a
    /// sheet while a Chromium message handler is still on the stack.
    func startPhiAccountDeletion() {
        guard ApplicationState.shared.isAuthenticated else {
            AppLogWarn(
                "🌐 [Chromium] Ignoring account deletion without an " +
                "authenticated browser session"
            )
            return
        }
        AppLogInfo("🌐 [Chromium] startPhiAccountDeletion called by Chromium")
        Task { @MainActor in
            AccountDeletionController.shared.start()
        }
    }
    
    func metricsReportingEnabledChanged(_ enabled: Bool) {
        AccountController.shared.metricsReportingEnabledChanged(enabled)
        #if !PHI_OSS_BUILD
        SentinelTelemetryConsentPublisher.shared.metricsReportingEnabledChanged(
            enabled
        )
        #endif
    }

    func captureAnalyticsEvent(_ eventName: String, module: String, properties: [String: Any]) {
        // Delivered synchronously on the browser main thread by contract
        // (PhiChromiumBridgeHeader.h); assume rather than hop so events keep
        // their capture order.
        MainActor.assumeIsolated {
            ChromiumAnalyticsRelay.shared.relay(
                eventName: eventName, module: module, properties: properties
            )
        }
    }

    func getAuth0AccessTokenSyncly() -> String {
        guard PhiBuildCapabilities.supportsAuthentication else { return "" }
        guard ApplicationState.shared.isAuthenticated else {
            AppLogDebug("🌐 [Chromium] getAuth0AccessTokenSyncly called without an authenticated browser session")
            return ""
        }
        let token = AuthManager.shared.getAccessTokenSyncly() ?? ""
        let hasToken = !token.isEmpty
        AppLogDebug("🌐 [Chromium] getAuth0AccessTokenSyncly called - hasToken: \(hasToken)")
        return token
    }
    
    func mainBrowserWindowCreated(_ window: NSWindow, type browserType: ChromiumBrowserType, profileId: String, windowId: Int64) {
        // Legacy entry point kept for framework/client version skew: a Phi
        // Framework built before `restoredFromWindowId` was added calls this
        // selector. Zero means "not a session-restore re-creation", so the
        // restore-snapshot claim below never fires on this path.
        mainBrowserWindowCreated(window,
                                 type: browserType,
                                 profileId: profileId,
                                 windowId: windowId,
                                 restoredFromWindowId: 0)
    }

    func mainBrowserWindowCreated(_ window: NSWindow, type browserType: ChromiumBrowserType, profileId: String, windowId: Int64, restoredFromWindowId: Int64) {
        // Legacy entry point kept for framework/client version skew: a Phi
        // Framework built before `restoredSpaceId` was added calls this
        // selector. Nil means "not a tab-restore re-creation", so the
        // restored-Space branch below never fires on this path.
        mainBrowserWindowCreated(window,
                                 type: browserType,
                                 profileId: profileId,
                                 windowId: windowId,
                                 restoredFromWindowId: restoredFromWindowId,
                                 restoredSpaceId: nil)
    }

    func mainBrowserWindowCreated(_ window: NSWindow, type browserType: ChromiumBrowserType, profileId: String, windowId: Int64, restoredFromWindowId: Int64, restoredSpaceId: String?, restoredClosedWindowId: Int64) {
        mainBrowserWindowCreated(
            window,
            type: browserType,
            profileId: profileId,
            windowId: windowId,
            restoredFromWindowId: restoredFromWindowId,
            restoredSpaceId: restoredSpaceId,
            restoredClosedWindowId: restoredClosedWindowId,
            presentationContext: nil
        )
    }

    func mainBrowserWindowCreated(_ window: NSWindow, type browserType: ChromiumBrowserType, profileId: String, windowId: Int64, restoredFromWindowId: Int64, restoredSpaceId: String?, restoredClosedWindowId: Int64, presentationContext: [String: Any]?) {
        // Framework built before the window-close fields were added.
        mainBrowserWindowCreated(
            window,
            type: browserType,
            profileId: profileId,
            windowId: windowId,
            restoredFromWindowId: restoredFromWindowId,
            restoredSpaceId: restoredSpaceId,
            restoredClosedWindowId: restoredClosedWindowId,
            presentationContext: presentationContext,
            windowCloseId: nil,
            isWindowCloseFront: false
        )
    }

    func mainBrowserWindowCreated(_ window: NSWindow, type browserType: ChromiumBrowserType, profileId: String, windowId: Int64, restoredFromWindowId: Int64, restoredSpaceId: String?, restoredClosedWindowId: Int64, presentationContext: [String: Any]?, windowCloseId: String?, isWindowCloseFront: Bool) {
        if let windowCloseId {
            AppLogInfo("🌐 [Chromium] window \(windowId) is a member of window close \(windowCloseId) (front=\(isWindowCloseFront))")
        }
        // The undo stack rebuilt the whole window saved as
        // `restoredClosedWindowId`, and Chromium dropped its parked record for
        // that id before making this call. Retire this side's half first, so
        // the placement below — and the snapshot persist a window arrival
        // triggers — never runs against a record describing a window the user
        // is looking at.
        //
        // Deliberately its own field rather than `restoredFromWindowId`: that
        // one is matched against the restore snapshot
        // (`claimRestoredWindow`), and this window claims no saved slot — it
        // is a brand-new group the stack built. Feeding it there would consume
        // the entry's index and re-point the slot the entry belongs to.
        if restoredClosedWindowId > 0 {
            SpaceManager.shared.retireRebuiltParkedGhost(
                windowId: Int(restoredClosedWindowId))
        }
        handleMainBrowserWindowCreated(
            window,
            type: browserType,
            profileId: profileId,
            windowId: windowId,
            restoredFromWindowId: restoredFromWindowId,
            restoredSpaceId: restoredSpaceId,
            windowCloseId: windowCloseId,
            presentationContext: presentationContext
        )
    }

    func mainBrowserWindowCreated(_ window: NSWindow, type browserType: ChromiumBrowserType, profileId: String, windowId: Int64, restoredFromWindowId: Int64, restoredSpaceId: String?) {
        handleMainBrowserWindowCreated(
            window,
            type: browserType,
            profileId: profileId,
            windowId: windowId,
            restoredFromWindowId: restoredFromWindowId,
            restoredSpaceId: restoredSpaceId,
            windowCloseId: nil,
            presentationContext: nil
        )
    }

    /// Undo Close has brought back every member of the window close
    /// `windowCloseId` (ADR 0013); no later window joins its Window.
    @objc func windowCloseSetDidSettle(_ windowCloseId: String) {
        SpaceManager.shared.windowCloseSetDidSettle(windowCloseId)
    }

    /// How long after discarding a window on a profile no Space uses the app
    /// is checked for being left without any window. Long enough for a cold
    /// start's other profiles to have replayed theirs.
    private static let discardedWindowReplacementDelay: TimeInterval = 2

    /// Retires a normal window Chromium opened on a profile no Space is bound
    /// to (`SpaceManager.hasNoSpace(boundTo:)`): it gets no slot, no session
    /// and no shell, is kept off screen, and is closed through Chromium.
    ///
    /// Registered as unmanaged so the tab and extension events Chromium keeps
    /// routing for it until the close lands are dropped quietly. The close is
    /// deferred a turn: this runs inside `Browser::Create`, and closing there
    /// would re-enter a Browser still under construction. Chromium's
    /// post-construction `Show()` runs in that gap, which is why the window
    /// is made transparent first rather than ordered out.
    ///
    /// A member of a window close (`recordsNothing`) is closed without going
    /// back on the recently-closed list: its Space is gone (ADR 0013).
    private func discardWindowOnProfileWithoutSpace(_ window: NSWindow, windowId: Int64, profileId: String,
                                                    recordsNothing: Bool) {
        AppLogWarn("🌐 [Chromium] No Space is bound to profile \(profileId); closing window \(windowId) instead of presenting it as another profile's Space")
        discardWindow(window, windowId: windowId, recordsNothing: recordsNothing)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.discardedWindowReplacementDelay) {
            SpaceManager.shared.openPersistedSpaceIfDiscardLeftNoWindow()
        }
    }

    /// Keeps a window that gets no slot off screen, registers it as
    /// unmanaged and closes it through Chromium a turn later; see
    /// `discardWindowOnProfileWithoutSpace` for why each step is needed.
    private func discardWindow(_ window: NSWindow, windowId: Int64, recordsNothing: Bool) {
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        BrowserWindowControllersManager.shared.registerUnmanagedWindow(window, windowId: Int(windowId))
        DispatchQueue.main.async {
            if !SpaceManager.closeDiscardedWindow(windowId: windowId, recordsNothing: recordsNothing,
                                                  bridge: ChromiumLauncher.sharedInstance().bridge) {
                window.close()
            }
        }
    }

    private func handleMainBrowserWindowCreated(_ window: NSWindow, type browserType: ChromiumBrowserType, profileId: String, windowId: Int64, restoredFromWindowId: Int64, restoredSpaceId: String?, windowCloseId: String?, presentationContext: [String: Any]?) {
        AppLogInfo("🌐 [Chromium] mainBrowserWindowCreated called - windowId: \(windowId), restoredFrom: \(restoredFromWindowId), restoredSpace: \(restoredSpaceId ?? "nil"), type: \(browserType.rawValue)")
        // This callback runs synchronously inside Browser::Create; hosted
        // sessions defer their activation push to Chromium while it is set.
        BrowserWindowControllersManager.shared.isInsideWindowCreatedCallback = true
        defer { BrowserWindowControllersManager.shared.isInsideWindowCreatedCallback = false }

        guard browserType == .normal || browserType == .incognito
                || browserType == .incognitoSpace || browserType == .shadow
                || browserType == .agentSpace || browserType == .kiosk
                || browserType == .kioskIncognito else {
            AppLogInfo("🌐 [Chromium] Ignoring unsupported window type: \(browserType.rawValue)")
            // The framework keeps routing tab and extension events for this
            // window (e.g. the Phi Chat web-app window); let EventBus drop them
            // quietly instead of logging a missing window for each one.
            BrowserWindowControllersManager.shared.registerUnmanagedWindow(window, windowId: Int(windowId))
            return
        }

        if browserType == .normal {
            SpaceManager.shared
                .observeNormalWindowProfileForDefaultSpace(profileId)
        }

        // Check Chromium window availability BEFORE creating a controller.
        let canUseBrowser = canShowChromiumWindow()

        // Chromium has no concept of Spaces or slots. Resolve which slot
        // (i.e. which user-perceived browser window) this Chromium window
        // belongs to, and what Space it should be tagged with:
        //   1. If some slot has a pending spawn intent for this windowId,
        //      that slot owns the window and the intent carries the spaceId
        //      — covers the "user clicked a Space pip, Chromium spawned a
        //      window for us" path, and stays correct even if the user
        //      clicked another Space in the gap before this async callback.
        //   2. Otherwise this is a Chromium-initiated window: Cmd+N from
        //      the macOS menu bar, session restore, target=_blank with
        //      new-window disposition, etc. Always create a NEW slot so
        //      the new window is its own independent "window group" — if
        //      we attached to the existing keySlot, the new controller
        //      would silently overwrite `keySlot.windowsBySpaceId[spaceId]`
        //      and orphan the original window, leaving its sidebar
        //      routing pip clicks to the wrong window. The new slot
        //      inherits the keySlot's current Space for "Cmd+N opens in
        //      the same context" continuity.
        //
        // Whatever path resolves it, the Space must be bound to the
        // window's actual Chromium profile: pinned tabs and bookmarks are
        // loaded from the controller's profileId, so tagging a window with
        // another profile's Space surfaces that profile's pinned tabs
        // inside the Space. `spaceId(boundTo:preferring:)` re-resolves any
        // inconsistent pair — the spawn path requested the Space's own
        // profile so it's a pass-through there, but the fallback and
        // restore paths pair Chromium's profile with a Swift-chosen Space
        // and the two can disagree.
        let resolvedSlot: SpaceWindowSlot?
        let spaceId: String
        // Tracks whether this window came back as one of several windows of a
        // group — through Chromium session restore, or Undo Close of a Window
        // that closed as a whole — the paths that surface several windows into
        // one slot, and so the ones that need the sibling concealment below.
        var isRestoredWindow = false
        var waitsForChromiumShow = true
        // Incognito Space windows take the same slot-resolution path as
        // normal ones: they are spawned by a slot with a pending spawn
        // intent, and `spaceId(boundTo:preferring:)` passes through because
        // the synthetic Incognito Space's profileId IS the wire id Chromium
        // reports for them. Standalone incognito stays orthogonal below.
        // Agent Space windows resolve the same way — registered into a slot via
        // the pending-spawn claim from `spawnHiddenWindow` so the user can later
        // switch to them; they differ only in that Chromium never Show()s them
        // (agent-mode browsers), so the window stays ordered out until surfaced.
        if browserType == .normal || browserType == .incognitoSpace || browserType == .agentSpace {
            if let claim = SpaceManager.shared.claimPendingSpawn(forWindowId: Int(windowId)) {
                waitsForChromiumShow = false
                resolvedSlot = claim.slot
                spaceId = SpaceManager.shared.spaceId(boundTo: profileId,
                                                      preferring: claim.spaceId)
            } else if browserType == .normal,
                      SpaceManager.shared.hasNoSpace(boundTo: profileId) {
                // A window Chromium opened on its own, on a profile no Space
                // is bound to. Every branch below would pair it with a Space
                // of another profile, so it is never given a slot.
                discardWindowOnProfileWithoutSpace(window, windowId: windowId, profileId: profileId,
                                                   recordsNothing: windowCloseId != nil)
                return
            } else if SpaceManager.shared.discardsWindowCloseMember(
                restoredSpaceId: restoredSpaceId, profileId: profileId, windowCloseId: windowCloseId) {
                // A member of a Window Undo Close is bringing back whose Space
                // was deleted or moved to another Profile since, or is an
                // Agent Space (ADR 0013). Every branch below would put its
                // tabs into another Space; it goes instead, recording nothing,
                // and the rest of the Window comes back without it.
                AppLogInfo("🌐 [Chromium] window \(windowId) of window close \(windowCloseId ?? "") has no Space to return to (\(restoredSpaceId ?? "nil")); closing it without recording")
                discardWindow(window, windowId: windowId, recordsNothing: true)
                return
            } else if let restoredSpace = SpaceManager.shared.restoredSpaceTarget(
                restoredSpaceId, profileId: profileId) {
                // Tab-restore path ("Reopen Closed Window"): the restore entry
                // carried the Space its window belonged to, so honor it instead
                // of inheriting the active Space. Ranked above the
                // session-restore claim below because a Space stamped into the
                // entry is exact, where that claim's zero-id branch only
                // profile-matches a snapshot.
                //
                // A NEW slot, not the key slot: joining the key slot would
                // register this window as a non-active sibling Space and hide
                // it, so the reopen would look like nothing happened. Its own
                // slot opens on the restored Space and is visible.
                //
                // Members of one Window that closed as a whole (ADR 0013)
                // share that new slot: the first to arrive — the front one,
                // which Chromium re-creates first — mints it on its Space, the
                // rest join it as concealed siblings, the way session restore
                // puts a saved group back.
                spaceId = restoredSpace
                resolvedSlot = SpaceManager.shared.slotForTabRestoredWindow(
                    spaceId: spaceId, windowCloseId: windowCloseId)
                isRestoredWindow = windowCloseId != nil
            } else if let restored = SpaceManager.shared.claimRestoredWindow(
                forRestoredFromWindowId: Int(restoredFromWindowId),
                profileId: profileId,
                arrivingWindowId: Int(windowId)) {
                // Session-restore path: Chromium replays each saved window
                // as a separate `mainBrowserWindowCreated` callback with no
                // pending spawn, reporting the PREVIOUS session's windowId
                // as `restoredFromWindowId` (the per-run `windowId` never
                // matches the persisted snapshot). Without this lookup every
                // restored window would inherit `keySlot.activeSpaceId` and
                // tabs from non-active Spaces would migrate into the active
                // one.
                resolvedSlot = restored.slot
                spaceId = SpaceManager.shared.spaceId(boundTo: profileId,
                                                      preferring: restored.spaceId)
                // Chromium also rebuilds a parked window by itself, to put a
                // closed tab back into it. Its record is retired here: no
                // activation asked for the window, so nothing else would.
                let restoreInFlight = SpaceManager.shared.isSessionRestoreInFlight
                isRestoredWindow = SpaceManager.isSessionReplay(
                    restoreInFlight: restoreInFlight,
                    wasParked: !restoreInFlight && SpaceManager.shared.retireRebuiltParkedGhost(
                        windowId: Int(restoredFromWindowId)))
                if !isRestoredWindow {
                    SpaceManager.shared.awaitRestoredTabs(windowId: Int(windowId), spaceId: spaceId)
                }
                // Where a restored window ends up is decided in three steps —
                // which snapshot entry claimed it, what that entry said its
                // visible Space was, and the profile-consistency re-resolve
                // above — and today a wrong landing Space leaves no record of
                // which one of them was wrong. All three go on this one line,
                // stated positively so the reading never rests on a line being
                // absent.
                AppLogInfo("🌐 [Chromium] restore attribution: restoredFrom=\(restoredFromWindowId) claimed by \(restored.matchedBy.rawValue) → space=\(spaceId) (claimed=\(restored.spaceId), snapshot entry active=\(restored.entryActiveSpaceId ?? "nil"))")
            } else {
                let initial = SpaceManager.shared.keySlot?.activeSpaceId
                    ?? SpaceManager.shared.persistedActiveSpaceId
                    ?? SpaceManager.shared.currentDefaultSpaceId
                // Correct BEFORE creating the slot so it starts on the
                // resolved Space and the window surfaces as the slot's
                // active window below. The mint variant also steers off a
                // Space whose window is parked as a lazy-restore ghost —
                // this is the one path that CREATES a window for the Space
                // it answers, and a fresh window there would stand beside
                // the parked record as a doubled Space.
                spaceId = SpaceManager.shared.fallbackMintSpaceId(boundTo: profileId,
                                                                  preferring: initial)
                resolvedSlot = SpaceManager.shared.createSlot(initialSpaceId: spaceId)
                // The other half of the attribution line above, and the one
                // that matters: a window Chromium replayed but no snapshot
                // entry claimed lands on whatever `initial` seeded — the key
                // slot's Space, else the persisted one, else the default —
                // which is the wrong-Space symptom itself. Logged for every
                // window taking this branch, ordinary Cmd+N included
                // (`restoredFrom=0` with no restore running names those), so
                // the judgement never has to rest on a missing line.
                AppLogInfo("🌐 [Chromium] restore attribution: restoredFrom=\(restoredFromWindowId) claimed nothing in the snapshot → space=\(spaceId) (minted preferring=\(initial))")
            }
        } else {
            // Incognito / shadow windows are orthogonal to Spaces.
            resolvedSlot = nil
            spaceId = SpaceManager.shared.persistedActiveSpaceId ?? SpaceManager.shared.currentDefaultSpaceId
        }

        let switchTiming = resolvedSlot?.timingForHostedSpawn(spaceId: spaceId)
        switchTiming?.mark("window_callback.attributed")
        defer { switchTiming?.mark("window_callback.return") }
        if canUseBrowser,
           let resolvedSlot,
           let dormant = resolvedSlot.dormantSession(forWindowId: Int(windowId)) {
            // The Browser was spawned under a window id the slot reserved for
            // a session it built ahead of time: that session takes the
            // window instead of a new controller being made for it.
            switchTiming?.mark("dormant.browser_attach.begin")
            MainActor.assumeIsolated {
                dormant.attachChromiumWindow(window)
            }
            switchTiming?.mark("dormant.browser_attach.end")
            AppLogInfo("🌐 [Chromium] Hosted session attached to its dormant session — spaceId=\(spaceId), presented=\(dormant.isPresented)")
            return
        }

        let kioskPresentation = KioskWindowPresentationRequest(bridgeContext: presentationContext)
        if canUseBrowser,
           BrowserWindowControllersManager.shared.findControllerWith(window: window) == nil {
            // Restored sibling-Space windows must be concealed for the whole
            // restore burst — Chromium's post-construction Show()/re-orders
            // (and the startup activation of the last-used profile's browser)
            // undo any eager orderOut, but alpha survives them all. The mark
            // must precede the controller init: slot registration runs inside
            // it, and the conceal has to land before the registration-time
            // tab-group enrollment (a transparent window selected into the
            // shared group frame blanks the visible active window). Revealed
            // by the slot's visibility reconcile once the burst settles.
            //
            // Which windows qualify is `SpaceWindowSlot.concealsRestoredSibling`;
            // having a slot at all is the call site's question and stays here.
            if let resolvedSlot,
               SpaceWindowSlot.concealsRestoredSibling(
                   isRestoredWindow: isRestoredWindow,
                   slotActiveSpaceId: resolvedSlot.activeSpaceId,
                   windowSpaceId: spaceId) {
                resolvedSlot.markRestoredSiblingForConcealment(spaceId: spaceId)
            }
            // The NSWindow callback is synchronous on Chromium's UI thread;
            // register its state before the first tab event can be delivered.
            // Hosted-window mode: a slot-bound window is never shown by
            // Chromium. Its session presents into the slot's shell, and the
            // Chromium NSWindow only carries the Browser's lifecycle.
            let hosted = BrowserWindowControllersManager.isHostedSession(
                browserType: browserType, slot: resolvedSlot)
            switchTiming?.mark("native_session.create.begin")
            let mainWindowController = MainActor.assumeIsolated {
                BrowserWindowControllersManager.shared.createWindowController(
                    window: hosted
                        ? resolvedSlot!.prepareShellForChromiumWindow(
                            windowId: Int(windowId), frame: window.frame,
                            waitsForShow: waitsForChromiumShow && !isRestoredWindow).window
                        : window,
                    windowId: Int(windowId),
                    browserType: browserType,
                    profileId: profileId,
                    spaceId: spaceId,
                    slot: resolvedSlot,
                    presentationRequest: kioskPresentation,
                    chromiumWindow: hosted ? window : nil
                )
            }
            switchTiming?.mark("native_session.create.end")
            MainActor.assumeIsolated {
                AppController.shared?.externalLinkPresentationWindowDidOpen()
            }
            // Do NOT force key/front for the active window here. Chromium's
            // BrowserWindow Show() / ShowInactive() runs post-ctor on this same
            // NSWindow and drives visibility + activation with the correct
            // intent; forcing makeKeyAndOrderFront here made
            // chrome.windows.create({focused:false}) come to the foreground (the
            // focused param was effectively ignored).
            if mainWindowController.isHosted {
                // Nothing to order out: the slot presented (or kept
                // concealed) the session at registration, and no Chromium
                // Show() will ever re-order a hosted window on screen.
                AppLogInfo("🌐 [Chromium] Hosted session registered — spaceId=\(spaceId), presented=\(mainWindowController.isPresented)")
            } else if browserType != .shadow {
                // A standalone Incognito window: adopted as its own NSWindow,
                // shown by Chromium. Restored windows are surfaced before the
                // deferred autosave tick in MainSplitViewController can run
                // (the main thread is busy replaying the session), so their
                // first visible frame would show the default sidebar width
                // and jump later. Adopt the persisted split position now,
                // ahead of any Show().
                if isRestoredWindow {
                    (mainWindowController as? SpaceSessionWindowController)?.mainSplitViewController
                        .adoptAutosavedSplitPositionNow()
                }
            } else {
                AppLogInfo("🌐 Shadow window controller initialized but hidden.")
            }
            AppLogInfo("🌐 [Chromium] ✅ Window controller created with browser access")
        } else {
            AppLogInfo("🌐 [Chromium] Browser access unavailable, adding dangling window")
            BrowserWindowControllersManager.shared.addDanglingWindow(
                window,
                windowId: Int(windowId),
                browserType: browserType,
                profileId: profileId,
                spaceId: spaceId,
                slot: resolvedSlot,
                isWebAuthenticationSession: kioskPresentation == .webAuthenticationSession
            )
            
            if !ApplicationState.shared.isGuestMigrationRecoveryInProgress {
                DispatchQueue.main.async {
                    LoginController.shared.showLoginWindow(activatingApp: true)
                }
                AppLogInfo("🌐 [Chromium] ✅ Window stored as dangling, login window will be shown")
            } else {
                // Launch recovery owns its identity-bound reauthentication
                // presentation after the async credential refresh completes.
                AppLogInfo(
                    "🌐 [Chromium] ✅ Window stored as dangling; Guest migration " +
                    "recovery owns login presentation"
                )
            }
        }
    }
    
    var extensionChangedCallback: (([[AnyHashable : Any]], Int64) -> Void)? {
        return { extensions ,windowId in
            EventBus.shared.send(ExtensionEvent(browserId: windowId.intValue, action: .extensionChanged(info: extensions)))
        }
    }

    /// Hosted-window mode: Chromium asked to show or activate a hosted
    /// browser window. Present that window's Space in its slot instead.
    @objc func windowRequestedPresentation(_ windowId: Int64) {
        windowRequestedPresentation(windowId, activate: true)
    }

    @objc func windowRequestedPresentation(_ windowId: Int64, activate: Bool) {
        MainActor.assumeIsolated {
            guard !ApplicationState.isAthenaBackgroundHidden else { return }
            // A temporary Space belongs to Athena until explicit handback.
            // Chromium's startup Show must not activate its bootstrap shell.
            // Handback presents the chosen session directly in AgentDirectChannel.
            if ApplicationState.isTemporarySpace && !AgentDirectChannelRegistry.returnedTemporarySpace { return }
            SpaceManager.shared.presentHostedWindow(windowId: Int(windowId), activate: activate)
        }
    }

    /// Hosted-window mode: Chromium changed a hosted browser's fullscreen
    /// state; the shell presenting it follows.
    @objc func windowRequestedFullscreen(_ fullscreen: Bool, forWindowId windowId: Int64) {
        windowRequestedFullscreen(fullscreen, forWindowId: windowId, targetDisplayId: -1)
    }

    @objc func windowRequestedFullscreen(_ fullscreen: Bool, forWindowId windowId: Int64,
                                        targetDisplayId: Int64) {
        MainActor.assumeIsolated {
            guard let controller = BrowserWindowControllersManager.shared.controller(for: Int(windowId))
                    as? SpaceSessionWindowController else {
                // No session follows this Browser (still dangling before
                // login, or already gone): end Chromium's pending transition.
                SpaceSessionWindowController.completeHostedFullscreenTransition(windowId: Int(windowId))
                return
            }
            controller.requestShellFullscreen(fullscreen, targetDisplayId: targetDisplayId)
        }
    }

    // Explicit @objc so the optional-protocol selectors are guaranteed visible
    // to the ObjC bridge's respondsToSelector: dispatch (matches the codebase's
    // tabRelationshipSnapshotChanged precedent).
    @objc func badgeInfoChanged(_ info: [AnyHashable : Any]) {
        let windowId = (info["windowId"] as? NSNumber)?.intValue ?? 0
        EventBus.shared.send(ExtensionEvent(browserId: windowId, action: .badgeChanged(info: info)))
    }

    @objc func actionIconChanged(_ info: [AnyHashable : Any]) {
        let windowId = (info["windowId"] as? NSNumber)?.intValue ?? 0
        EventBus.shared.send(ExtensionEvent(browserId: windowId, action: .iconChanged(info: info)))
    }

    /// Renderer crash page arrived for `tabId` in `windowId` (both pre-resolved
    /// by Chromium; the WebContents may be mid-teardown). Resolve the tab and
    /// install the crash state synchronously so show/hide stay ordered. Must be
    /// `@objc`: this is an optional protocol selector and Chromium gates the
    /// whole crash page on `respondsToSelector:` for it.
    @objc func showCrashPage(_ tabId: Int64, windowId: Int64, data: [AnyHashable : Any]) {
        // Runs on Chromium's UI/main thread today (= AppKit main = MainActor), but
        // that isn't type-enforced. Mirror tabWillBeRemove: assert and skip rather
        // than trap if it ever arrives off-main — a crash notification must never
        // take down the browser process.
        guard Thread.isMainThread else {
            assertionFailure("showCrashPage off the main thread; skipping crash page")
            return
        }
        MainActor.assumeIsolated {
            guard let windowController = BrowserWindowControllersManager.shared
                    .getAllWindows()
                    .first(where: { $0.windowId == Int(windowId) }),
                  let tab = windowController.browserState.resolveTab(Int(tabId)) else {
                // Cross-window drag can replay a crash before the destination
                // window's tab exists on the Mac side. Buffer it; the tab's
                // creation (BrowserState.handleNewTabFromChromium) drains it.
                pendingCrashBuffer[Int(tabId)] = CrashPageData(dictionary: data)
                return
            }
            tab.crashState = CrashPageData(dictionary: data)
        }
    }

    /// Remove and return a buffered crash payload for a tab that has now been
    /// created (cross-window drag). Returns nil if none was buffered.
    func drainPendingCrash(tabId: Int) -> CrashPageData? {
        pendingCrashBuffer.removeValue(forKey: tabId)
    }

    /// Renderer recovered (committed a non-crashed navigation). Clear the crash
    /// state for `tabId`. Optional selector → `@objc` required.
    @objc func hideCrashPage(_ tabId: Int64, windowId: Int64) {
        guard Thread.isMainThread else {
            assertionFailure("hideCrashPage off the main thread; skipping crash page teardown")
            return
        }
        MainActor.assumeIsolated {
            guard let windowController = BrowserWindowControllersManager.shared
                    .getAllWindows()
                    .first(where: { $0.windowId == Int(windowId) }),
                  let tab = windowController.browserState.resolveTab(Int(tabId)) else {
                // The crash may have been buffered before the tab existed (a
                // cross-window drag replays show before creation). Recovery can
                // arrive in that same pre-creation window — drop the stale
                // payload so the tab's later creation doesn't replay a crash the
                // renderer has already recovered from.
                pendingCrashBuffer.removeValue(forKey: Int(tabId))
                return
            }
            // Clear immediately by design: a renderer crash is rare, and a brief
            // blank while the page reloads usefully signals the reload is under
            // way (rather than looking stuck). No fixed delay / staleness token
            // is needed — bridge show/hide run synchronously and in order here.
            tab.crashState = nil
        }
    }
    
    /// Builds the (Tab, NativeTabCreationContext) pair from one
    /// newTabCreatedWithInfo-shaped bridge payload. Shared by the per-tab
    /// path and the restored-window snapshot path (T3A) so the two parses
    /// cannot drift.
    private func makeTab(fromBridgeInfo tabInfo: [AnyHashable: Any],
                         windowId: Int64) -> (tab: Tab, context: NativeTabCreationContext) {
        let title = tabInfo["title"] as? String
        let url = tabInfo["url"] as? String
        let index = tabInfo["index"] as? Int ?? -1
        let id = tabInfo["id"] as? Int ?? -1
        let active = false // fixeme
        let contentView = tabInfo["webView"] as? (WebContentWrapper & NSObject)
        let customGuid = tabInfo["customGuid"] as? String
        // Empty string means "not in any group" — the chromium bridge always
        // emits the key, so absence (older builds) is also treated as none.
        let groupIdHex = (tabInfo["groupIdHex"] as? String).flatMap {
            $0.isEmpty ? nil : $0
        }
        let tab = Tab(guid: id,
                      url: url,
                      isActive: active,
                      index: index,
                      title: title,
                      webContentView: contentView,
                      customGuid: customGuid,
                      windowId: Int(windowId))
        // Apply the group affiliation eagerly so the sidebar's first render
        // after `tabs.append(tab)` already places this tab inside its group —
        // no transient "outside group" frame for tabs created directly into a
        // group (createTabInGroup, future regroup-on-create flows).
        if let groupIdHex {
            tab.groupToken = groupIdHex
        }
        if let customTitle = tabInfo["customTitle"] as? String, !customTitle.isEmpty {
            tab.applyStoredTitle(customTitle)
        }
        if let customIcon = tabInfo["customIcon"] as? String, !customIcon.isEmpty {
            tab.customIcon = customIcon
        }
        tab.restoredAIChatPanel = (tabInfo["aiChatPanelRecord"] as? String)
            .flatMap(AIChatPanelRecord.init(encoded:))
        let creationPayload = (tabInfo["creationContext"] as? [AnyHashable: Any]) ?? tabInfo
        let creationContext = NativeTabCreationContext(dictionary: creationPayload)
        return (tab, creationContext)
    }

    func newTabCreated(withInfo tabInfo: [AnyHashable : Any], windowId: Int64) {
        AppLogDebug("[Tab] newTabCreated: \(tabInfo) \n, windowId: \(windowId)")

        let (tab, creationContext) = makeTab(fromBridgeInfo: tabInfo, windowId: windowId)
        if tab.url?.hasPrefix("view-source:") == true, Thread.isMainThread,
           MainActor.assumeIsolated({
               showSidebarSource(tab, openerID: creationContext.openerTabId ?? creationContext.sourceTabId)
           }) { return }
        let id = tab.guid
        AppLogDebug(
            "[NativeTab] mac newTabCreated " +
            "tabId=\(id) windowId=\(windowId) index=\(tab.index) " +
            "creationPayload=\((tabInfo["creationContext"] as? [AnyHashable: Any]) ?? tabInfo)"
        )
        // Claims an agent's pending user-Space open, if this is one; every
        // other tab creation falls straight through.
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                AgentUserSpaceDriveRegistry.shared.noteTabCreated(
                    tabId: id, windowId: windowId.intValue)
                if let opener = creationContext.openerTabId ?? creationContext.sourceTabId,
                   creationContext.creationKind == .linkForeground || creationContext.creationKind == .linkBackground {
                    AgentDirectChannelRegistry.shared.sidebarChildCreated(
                        tab, openerID: opener, foreground: creationContext.isActiveAtCreation)
                }
            }
        }
        if BrowserWindowControllersManager.shared.hasDanglingWindow(for: windowId.intValue) {
            BrowserWindowControllersManager.shared.addPendingTabToDanglingWindow(tab, windowId: windowId.intValue)
            AppLogInfo("🪟 [Chromium] Tab added to dangling window pending tabs - windowId: \(windowId), tabGuid: \(id)")
        } else {
            EventBus.shared
                .send(TabEvent(browserId: windowId.intValue,
                               action: .newTabWithContext(tab, context: creationContext)))
        }
    }

    /// One restored saved window delivered as a single batch (T3A snapshot
    /// seam). Called SYNCHRONOUSLY inside Chromium's session-restore replay
    /// stack: parse, take ownership, and apply the whole payload here in the
    /// same stack (T3B) — data and the visible list no longer wait for the
    /// main queue to drain the replay backlog. Deliberately NOT routed
    /// through EventBus (T3A amendment decision 1). The applied transaction
    /// must never call back into Chromium synchronously; BrowserState's
    /// snapshot transaction owns that discipline.
    @objc(tabsInsertedSnapshot:windowId:)
    func tabsInsertedSnapshot(_ snapshot: [String: Any], windowId: Int64) {
        let infos = (snapshot["tabs"] as? [[AnyHashable: Any]]) ?? []
        let items = infos.map { makeTab(fromBridgeInfo: $0, windowId: windowId) }
        guard !items.isEmpty else { return }
        var payload = BrowserState.RestoredWindowSnapshot(
            tabs: items,
            activeTabId: NativeTabCreationContext.intValue(snapshot["activeTabId"]),
            splitActions: parseSplitActions(fromBridgeEvents: snapshot["splitEvents"]))
        if let indices = snapshot["indices"] as? [NSNumber: NSNumber] {
            payload.indices = Dictionary(uniqueKeysWithValues: indices.map { ($0.key.intValue, $0.value.intValue) })
        }
        if let info = snapshot["relationships"] as? [AnyHashable: Any],
           let version = snapshot["relationshipVersion"] {
            payload.relationships = NativeTabRelationshipSnapshot(dictionary: [
                "windowId": windowId, "version": version,
                "openerByTabId": info["openerByTabId"] ?? info,
                "resetOnActiveChangeTabIds": info["resetOnActiveChangeTabIds"] ?? [],
            ], fallbackWindowId: windowId.intValue)
        }
        // Duplicate commands may still be on Chromium's mutation stack. Apply
        // the owned payload after it unwinds, just like ordinary tab events.
        EventBus.shared.send(TabEvent(browserId: windowId.intValue,
                                      action: .tabsInserted(payload)))
    }

    @objc(restoredWindowSnapshot:windowId:)
    func restoredWindowSnapshot(_ snapshot: [String: Any], windowId: Int64) {
        let tabInfos = (snapshot["tabs"] as? [[AnyHashable: Any]]) ?? []
        let items = tabInfos.map { makeTab(fromBridgeInfo: $0, windowId: windowId) }
        let activeTabId = snapshot["activeTabId"] as? Int
        let splitActions = parseSplitActions(fromBridgeEvents: snapshot["splitEvents"])

        guard !items.isEmpty else { return }

        if BrowserWindowControllersManager.shared.hasDanglingWindow(for: windowId.intValue) {
            // Pre-login dangling window: mirror the per-tab path's dangling
            // semantics (tabs buffered; split/active events were never
            // buffered for dangling windows).
            for item in items {
                BrowserWindowControllersManager.shared
                    .addPendingTabToDanglingWindow(item.tab, windowId: windowId.intValue)
            }
            AppLogInfo("🪟 [Chromium] Restored snapshot buffered to dangling window - windowId: \(windowId), tabs: \(items.count)")
            return
        }

        let payload = BrowserState.RestoredWindowSnapshot(tabs: items,
                                                          activeTabId: activeTabId,
                                                          splitActions: splitActions)
        // T3B: apply synchronously in this replay stack. The bridge calls on
        // Chromium's UI thread (= AppKit main = MainActor) but that isn't
        // type-enforced — mirror showCrashPage's assert-and-degrade rather
        // than trap; the off-main fallback keeps the T3A task shape so the
        // window still restores.
        guard Thread.isMainThread else {
            assertionFailure("restoredWindowSnapshot off the main thread; deferring application")
            Task { @MainActor in
                self.applyRestoredWindowSnapshot(payload, windowId: windowId)
            }
            return
        }
        MainActor.assumeIsolated {
            applyRestoredWindowSnapshot(payload, windowId: windowId)
        }
    }

    @MainActor
    private func applyRestoredWindowSnapshot(_ payload: BrowserState.RestoredWindowSnapshot,
                                             windowId: Int64) {
        guard let browserState = BrowserWindowControllersManager.shared
            .getBrowserState(for: windowId.intValue) else {
            // Same drop semantics as a queued event whose window closed:
            // the payload (tabs + wrappers) is simply released.
            AppLogWarn("Window not found for restored snapshot: \(windowId)")
            return
        }
        browserState.handleRestoredWindowSnapshot(payload)
    }

    /// Decodes the snapshot's buffered split events into the same actions
    /// the individual split delegate methods would have sent.
    private func parseSplitActions(fromBridgeEvents events: Any?) -> [SplitEvent.SplitAction] {
        guard let dicts = events as? [[AnyHashable: Any]], !dicts.isEmpty else { return [] }
        return dicts.compactMap { event in
            guard let type = event["type"] as? String,
                  let splitId = event["splitId"] as? String else {
                AppLogError("[Split] restored snapshot: malformed split event \(event)")
                return nil
            }
            switch type {
            case "created":
                guard let tabIds = Self.bridgeIntList(event["tabIds"]), tabIds.count >= 2,
                      let layout = event["layout"] as? String,
                      let fractions = Self.bridgeDoubleList(event["fractions"]) else {
                    AppLogError("[Split] restored snapshot: malformed created event \(event)")
                    return nil
                }
                return .created(splitId: splitId,
                                tabIds: tabIds,
                                layout: parseBridgeLayout(layout),
                                fractions: fractions,
                                title: event["title"] as? String,
                                icon: event["icon"] as? String)
            case "visualsChanged":
                guard let layout = event["layout"] as? String,
                      let fractions = Self.bridgeDoubleList(event["fractions"]) else {
                    AppLogError("[Split] restored snapshot: malformed visualsChanged event \(event)")
                    return nil
                }
                return .visualsChanged(splitId: splitId,
                                       layout: parseBridgeLayout(layout),
                                       fractions: fractions,
                                       title: event["title"] as? String,
                                       icon: event["icon"] as? String)
            case "contentsChanged":
                guard let tabIds = Self.bridgeIntList(event["tabIds"]), tabIds.count >= 2 else {
                    AppLogError("[Split] restored snapshot: malformed contentsChanged event \(event)")
                    return nil
                }
                return .contentsChanged(splitId: splitId, tabIds: tabIds)
            case "removed":
                return .removed(splitId: splitId)
            default:
                AppLogError("[Split] restored snapshot: unknown split event type \(type)")
                return nil
            }
        }
    }

    /// Tab ids as the bridge sends them (NSNumber boxes).
    static func bridgeIntList(_ raw: Any?) -> [Int]? {
        guard let numbers = raw as? [NSNumber] else { return nil }
        return numbers.map { $0.intValue }
    }

    /// Pane shares as the bridge sends them (NSNumber boxes).
    static func bridgeDoubleList(_ raw: Any?) -> [Double]? {
        guard let numbers = raw as? [NSNumber] else { return nil }
        return numbers.map { $0.doubleValue }
    }

    @objc(tabRelationshipSnapshotChanged:windowId:version:)
    func tabRelationshipSnapshotChanged(_ snapshotInfo: [AnyHashable : Any], windowId: Int64, version: Int64) {
        AppLogDebug("[Tab] tabRelationshipSnapshotChanged: \(snapshotInfo), windowId: \(windowId)")
        let openerByTabId = (snapshotInfo["openerByTabId"] as? [AnyHashable: Any]) ?? snapshotInfo
        let resetOnActiveChangeTabIds = (snapshotInfo["resetOnActiveChangeTabIds"] as? [Any]) ?? []
        AppLogDebug(
            "[NativeTab] mac relationshipSnapshot " +
            "windowId=\(windowId) version=\(version) " +
            "openerByTabId=\(openerByTabId) " +
            "resetOnActiveChangeTabIds=\(resetOnActiveChangeTabIds)"
        )
        guard let snapshot = NativeTabRelationshipSnapshot(
            dictionary: [
                "windowId": windowId,
                "version": version,
                "openerByTabId": openerByTabId,
                "resetOnActiveChangeTabIds": resetOnActiveChangeTabIds,
            ],
            fallbackWindowId: windowId.intValue
        ) else {
            AppLogWarn("[Tab] Failed to parse relationship snapshot for windowId: \(windowId)")
            return
        }
        EventBus.shared.send(
            TabEvent(
                browserId: windowId.intValue,
                action: .updateTabRelationships(snapshot)
            )
        )
    }
    
    // Legacy frameworks still send one removal event from this callback.
    func tabWillBeRemove(_ tabId: Int64, windowId: Int64) {
        tabWillDetach(tabId, windowId: windowId)
        EventBus.shared.send(TabEvent(browserId: windowId.intValue,
                                      action: .closeTab(tabId.intValue)))
    }

    @objc(tabWillDetach:windowId:)
    func tabWillDetach(_ tabId: Int64, windowId: Int64) {
        AppLogDebug("tabWillBeRemove: \(tabId)")
        // Detach the closing tab's native view from Peek or Reader SYNCHRONOUSLY,
        // before the async EventBus close dispatch. This bridge callback runs on
        // the UI/main thread inside Chromium's synchronous close turn while the
        // WebContents is still alive; the EventBus close (FIFO main-queue dispatch) runs
        // only AFTER Chromium has destroyed it. MainActor.assumeIsolated mirrors
        // windowDidEnterPlaceholderMode's synchronous-detach pattern.
        // The contract above holds today (BrowserThread::UI = the AppKit main thread =
        // MainActor), but it isn't type-enforced. Assert it; if Chromium ever delivers
        // this off-main, skip the detach rather than trapping — the EventBus close
        // below must still fire.
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                if sidebarSources[tabId.intValue]?.windowID == windowId.intValue {
                    sidebarSources.removeValue(forKey: tabId.intValue)?.invalidate()
                }
                if sidebarInspectors[tabId.intValue]?.windowID == windowId.intValue {
                    sidebarInspectors.removeValue(forKey: tabId.intValue)?.invalidate()
                }
                // nil window (already torn down) → nothing to detach.
                let controller = BrowserWindowControllersManager.shared
                    .controller(for: windowId.intValue) as? SpaceSessionWindowController
                // If the closing tab is hosted by the Peek panel, detach its
                // native view now, while the WebContents is still alive — the
                // async EventBus close below runs after Chromium destroyed it.
                controller?.peekPanelControllerIfLoaded?
                    .detachContentIfHosting(tabId: tabId.intValue)
                // Same rule for a closing reader-overlay surface tab.
                controller?.readerPanelControllersIfLoaded
                    .forEach { $0.detachContentIfHosting(tabId: tabId.intValue) }
                // And for the Library's Folio pane tab: dropping it from the
                // state detaches its native view from the pane now.
                controller?.browserState.libraryPaneTabWillBeRemoved(tabId.intValue)
            }
        } else {
            assertionFailure("tabWillBeRemove off the main thread; skipping the synchronous detach")
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                AgentUserSpaceDriveRegistry.shared.tabWasRemoved(tabId: tabId.intValue)
                // Chromium writes a closed tab's recently-closed entry once this
                // returns, before the EventBus close below runs.
                BrowserWindowControllersManager.shared.getBrowserState(for: windowId.intValue)?
                    .splitPaneWillBeRemoved(tabId.intValue)
            }
        }
    }

    @objc(tabsRemovedSnapshot:windowId:)
    func tabsRemovedSnapshot(_ snapshot: [String: Any], windowId: Int64) {
        let action = Self.decodeTabRemovalSnapshot(snapshot)
        EventBus.shared.send(TabEvent(browserId: windowId.intValue, action: action))
    }

    static func decodeTabRemovalSnapshot(_ snapshot: [String: Any]) -> TabEvent.TabAction {
        let removals = (snapshot["removals"] as? [[String: Any]]) ?? []
        let nativeIndices = (snapshot["indices"] as? [NSNumber: NSNumber]) ?? [:]
        let indices = Dictionary(uniqueKeysWithValues: nativeIndices.map {
            ($0.key.intValue, $0.value.intValue)
        })
        let activeTabId = NativeTabCreationContext.intValue(snapshot["activeTabId"])
        // Moves also remove source-window state; Chromium owns destination contents.
        let ids = removals.compactMap { NativeTabCreationContext.intValue($0["id"]) }
        // The recently-closed entry a close left behind, so Undo can restore the page's history.
        var restoreEntryIds: [Int: Int] = [:]
        var movedIds: Set<Int> = []
        for removal in removals {
            guard let id = NativeTabCreationContext.intValue(removal["id"]) else { continue }
            if let entryId = NativeTabCreationContext.intValue(removal["restoreEntryId"]) {
                restoreEntryIds[id] = entryId
            }
            if (removal["isDeleted"] as? Bool) == false { movedIds.insert(id) }
        }
        return .tabsRemoved(ids, indices: indices, activeTabId: activeTabId,
                            restoreEntryIds: restoreEntryIds, movedIds: movedIds)
    }

    func getWebContentSuperView() -> NSView? {
        return nil
    }
    
    
    func tabTitleUpdated(_ tabId: Int64, title: String, windowId: Int64) {
        // Stamped with the send time: see `Tab.takePageTitle(_:sentAt:)`.
        EventBus.shared
            .send(TabEvent(browserId: windowId.intValue,
                           action: .updateTabTitle(tabId: tabId.intValue, newTitle: title,
                                                   sentAt: DispatchTime.now().uptimeNanoseconds)))
    }
    
    @objc func initApplication() {
        enum _Store {
            static var app: AppController?
        }
        let controller = AppController()
        _Store.app = controller
        if ApplicationState.startsHidden {
            NSApp = PhiBackgroundApplication.shared
            guard NSApp is PhiBackgroundApplication, NSApp.setActivationPolicy(.accessory) else { exit(59) }
        } else {
            NSApp = PhiApplication.shared
        }
        NSApp.delegate = controller
        if !ApplicationState.isAthenaDocumentGuest { controller.startObservingMainMenu() }
        if ApplicationState.isAthenaPage {
            // Subscribe before dispatching startup. A quit can arrive before
            // Chromium finishes creating the hidden browser window.
            if ApplicationState.isAthenaDocumentGuest {
                MainActor.assumeIsolated { _ = AthenaPagePool.shared }
            }
            DispatchQueue.main.async { AthenaPageGuest.start() }
        }
        #if PHI_OSS_BUILD && PHI_LAYER_PROBE
        DispatchQueue.main.async { RemoteLayerProbe.start() }
        #endif

        NotificationCenter.default.addObserver(
            forName: .phiAuthSessionDidChange, object: nil, queue: .main
        ) { _ in
            // Optional-chained twice: the bridge may not be up yet, and an
            // older framework may not implement the selector — both degrade
            // to Chromium's 30s poll.
            ChromiumLauncher.sharedInstance().bridge?.notifyPhiAuthStateChanged?()
        }

        // Sign-out and account switch. `.mainAccountChanged` is the minimal
        // signal that covers both: every sign-out path nils
        // `AccountController.account` (AccountSettingViewController's logout
        // and AuthManager's unrecoverable-session reset), and every sign-in /
        // switch assigns it. `.phiAuthSessionDidChange` is deliberately NOT
        // used here — it also fires on routine token renewal.
        NotificationCenter.default.addObserver(
            forName: .mainAccountChanged, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in PhiChromiumCoordinator.shared.accountDidChange() }
        }
        // Another account has its own memory switches: Lexington must not keep
        // the previous account's answer until its next re-read.
        NotificationCenter.default.addObserver(
            forName: .mainAccountChanged, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                ProfileMemoryCollection.notifyChanged(
                    profileIDs: ProfileManager.shared.profiles.map(\.profileId))
            }
        }
    }
    
    @MainActor
    func runQuitConfirmAlert() -> Bool {
        // A key browser window hosts the confirmation as its sheet. Any other
        // key window (picture in picture, Task Manager, a tool panel) would
        // only squeeze it, so the alert then stands on its own instead.
        let keyWindow = NSApp.keyWindow
        let hostWindow = keyWindow?.windowController is BrowserWindowController
            ? keyWindow
            : nil
        return PhiAlert.runQuitAlert(relativeTo: hostWindow)
    }
    
    func activeTabChanged(_ tabId: Int64, index: Int32, windowId: Int64) {
        if Thread.isMainThread, MainActor.assumeIsolated({
            sidebarSources[tabId.intValue]?.windowID == windowId.intValue
        }) { return }
        AppLogDebug("[Tab]: activeTabChanged: \(tabId), atIndex:\(index), window:\(windowId)")
        EventBus.shared
            .send(TabEvent(browserId: windowId.intValue,
                         action: .focusTabWithTabId(tabId.intValue)))
    }
    
    func tabIndicesUpdated(_ tabIndices: [NSNumber : NSNumber], windowId: Int64) {
        AppLogDebug("[Tab] tabIndicesUpdated: \(tabIndices), window:\(windowId)")
        let map: [Int: Int] = tabIndices.reduce(into: [:]) { partialResult, element in
            partialResult[element.key.intValue] = element.value.intValue
        }
        let targetWindowId: Int?
        if windowId != 0 {
            targetWindowId = windowId.intValue
        } else {
            // Chromium could not resolve the owning window (or the embedded
            // framework predates it sending one). Routing a full-strip map to
            // the active window is a guess: it silently drops the correction
            // for whichever window actually moved, so make it visible.
            targetWindowId = BrowserWindowControllersManager.shared.activeWindowController?.windowId
            AppLogWarn(
                "[NativeTab] tabIndices arrived without a windowId; " +
                "falling back to the active window \(targetWindowId.map(String.init) ?? "nil")"
            )
        }
        guard let targetWindowId else {
            return
        }
        EventBus.shared
            .send(TabEvent(browserId: targetWindowId,
                         action: .updateTabIndex(map)))
    }

    // =========================================================================
    // DevTools embedding
    // =========================================================================

    // Chromium's native View Source creates a separate foreground tab. Keep
    // that exact WebContents (including its original cache/isolation state)
    // out of the main tab presentation so the owner keeps its remote view.
    @MainActor
    private func showSidebarSource(_ source: Tab, openerID: Int?) -> Bool {
        let id = source.guid
        let window = source.windowId
        guard id >= 0, sidebarSources[id] == nil,
              let url = source.url, let view = source.webContentView,
              let original = AgentDirectChannelRegistry.shared.sidebarSourceOwner(
                windowID: window, url: url, openerID: openerID),
              original.guid != id, original.webContentView !== view else { return false }
        sidebarSources[id] = SidebarInspectionPanel(windowID: window, tabID: id,
            title: url, view: view) { [weak self, source] in
            self?.sidebarSources[id] = nil
            source.webContentWrapper?.close()
        }
        return true
    }

    @MainActor
    private func showSidebarInspector(_ view: NSView, tabID: Int, windowID: Int) -> Bool {
        if let panel = sidebarInspectors[tabID], panel.windowID == windowID {
            panel.present(view)
            return true
        }
        guard let tab = AgentDirectChannelRegistry.shared.sidebarInspectionTab(
            windowID: windowID, tabID: tabID), tab.webContentView !== view else { return false }
        sidebarInspectors[tabID] = SidebarInspectionPanel(windowID: windowID, tabID: tabID,
            title: "DevTools", view: view) { [weak self, weak tab] in
            self?.sidebarInspectors[tabID] = nil
            // Chromium delivers detach synchronously when toggled. Never
            // target a different tab if local focus changed in the meantime.
            guard let tab, tab.guid == tabID, tab.webContentWrapper?.isDevToolsOpen == true,
                  BrowserWindowControllersManager.shared.controller(for: windowID)?.browserState.focusingTab === tab
            else { return }
            ChromiumLauncher.sharedInstance().bridge?.executeCommand(
                Int32(CommandWrapper.IDC_DEV_TOOLS.rawValue), windowId: Int64(windowID))
        }
        return true
    }

    /// Called by Chromium when DevTools has attached (docked) to a tab.
    func devToolsDidAttach(toTab tabId: Int64, windowId: Int64, devToolsView: NSView) {
        if Thread.isMainThread, MainActor.assumeIsolated({
            showSidebarInspector(devToolsView, tabID: tabId.intValue, windowID: windowId.intValue)
        }) { return }
        guard let windowController = BrowserWindowControllersManager.shared
            .getAllWindows()
            .first(where: { $0.windowId == Int(windowId) }) else { return }
        windowController.handleDevToolsDidAttach(tabId: Int(tabId), devToolsView: devToolsView)
    }

    /// Called by Chromium when DevTools has detached from a tab (closed or undocked).
    func devToolsDidDetach(fromTab tabId: Int64, windowId: Int64) {
        if Thread.isMainThread, MainActor.assumeIsolated({
            guard sidebarInspectors[tabId.intValue]?.windowID == windowId.intValue else { return false }
            sidebarInspectors.removeValue(forKey: tabId.intValue)?.invalidate()
            return true
        }) { return }
        guard let windowController = BrowserWindowControllersManager.shared
            .getAllWindows()
            .first(where: { $0.windowId == Int(windowId) }) else { return }
        windowController.handleDevToolsDidDetach(tabId: Int(tabId))
    }

    /// Called by Chromium when the inspected page bounds change.
    func updateInspectedPageBounds(_ bounds: CGRect, forTabId tabId: Int64, windowId: Int64, hideInspectedContents hide: Bool) {
        if Thread.isMainThread, MainActor.assumeIsolated({
            sidebarInspectors[tabId.intValue]?.windowID == windowId.intValue
        }) { return }
        guard let windowController = BrowserWindowControllersManager.shared
            .getAllWindows()
            .first(where: { $0.windowId == Int(windowId) }) else { return }
        windowController.handleUpdateInspectedPageBounds(tabId: Int(tabId), bounds: bounds, hide: hide)
    }

    // =========================================================================
    // Tab first paint
    // =========================================================================

    /// Called by Chromium when a tab has completed its first visually non-empty paint.
    func tabReady(toDisplay tabId: Int64, windowId: Int64) {
        EventBus.shared
            .send(TabEvent(browserId: windowId.intValue,
                           action: .tabReadyToDisplay(tabId.intValue)))
    }

    // =========================================================================
    // Content fullscreen (HTML5 requestFullscreen)
    // =========================================================================

    /// Called when a tab enters or exits HTML5 content fullscreen.
    /// Routed through EventBus to the owning BrowserState, which drives the
    /// re-parent of that tab's hostView to cover the window.
    func tabContentFullscreenChanged(_ tabId: Int64,
                                     windowId: Int64,
                                     isFullscreen: Bool) {
        AppLogDebug("[Fullscreen] tabContentFullscreenChanged: tabId=\(tabId), windowId=\(windowId), isFullscreen=\(isFullscreen)")
        EventBus.shared
            .send(TabEvent(browserId: windowId.intValue,
                           action: .tabContentFullscreenChanged(
                               tabId: tabId.intValue,
                               isFullscreen: isFullscreen)))
    }

    // =========================================================================
    // Placeholder mode (last-tab close → chrome://dino shell)
    //
    // Mirrors the Chromium-side bridge in
    // chrome/browser/phinomenon/phi_app_bridge/PhiChromiumBridgeHeader.h.
    // The synchronous detach contract (spec §9.1) requires the BrowserState
    // state flip + NSView detach to complete BEFORE returning to Chromium,
    // hence MainActor.assumeIsolated rather than Task { @MainActor in ... }.
    // =========================================================================

    func windowDidEnterPlaceholderMode(_ windowId: Int64,
                                       placeholderView wrapper: any WebContentWrapper) {
        AppLogInfo("🦖 [Coordinator] enterPlaceholderMode windowId=\(windowId)")
        guard let windowController = BrowserWindowControllersManager.shared
                .getAllWindows()
                .first(where: { $0.windowId == Int(windowId) }) else {
            AppLogWarn("🦖 [Coordinator] no controller for windowId=\(windowId)")
            return
        }
        // Placeholder mode means the last-tab close did NOT close the window,
        // so the tab-driven-close marker `Tab.close()` armed for this Space
        // predicts an auto-close that will never happen. Cancel it here —
        // before the cast below, which can fail and would otherwise leave a
        // live marker to misclassify the user's next genuine close of this
        // window as a hand-off to a sibling Space.
        windowController.slot?.cancelTabDrivenClose(for: windowController.spaceId)
        guard let nsWrapper = wrapper as? (WebContentWrapper & NSObject) else {
            AppLogWarn("🦖 [Coordinator] wrapper cast failed")
            return
        }
        // Synchronous (NOT Task { @MainActor in ... }) so state flips before
        // returning to Chromium.
        MainActor.assumeIsolated {
            windowController.browserState.enterPlaceholderMode(wrapper: nsWrapper)
        }
    }

    func windowDidExitPlaceholderMode(_ windowId: Int64) {
        AppLogInfo("🦖 [Coordinator] exitPlaceholderMode windowId=\(windowId)")
        guard let windowController = BrowserWindowControllersManager.shared
                .getAllWindows()
                .first(where: { $0.windowId == Int(windowId) }) else {
            AppLogWarn("🦖 [Coordinator] no controller for windowId=\(windowId)")
            return
        }
        MainActor.assumeIsolated {
            windowController.browserState.exitPlaceholderMode()
        }
    }

    // =========================================================================
    // Extension side panel (Chromium → Mac)
    //
    // Mirrors the Chromium-side contract in PhiChromiumBridgeHeader.h:
    // non-nil info+wrapper = adopt the panel NSView (open / content change),
    // nil = closed. The close leg shares placeholder mode's synchronous
    // detach contract, hence MainActor.assumeIsolated rather than an async
    // hop — Chromium destroys the outgoing panel view right after this
    // bridge callback returns.
    // =========================================================================

    func extensionSidePanelChanged(_ windowId: Int64,
                                   info: [String: Any]?,
                                   panelView wrapper: (any WebContentWrapper)?) {
        guard let windowController = BrowserWindowControllersManager.shared
                .getAllWindows()
                .first(where: { $0.windowId == Int(windowId) }) else {
            // Normal during window teardown: Chromium pushes the close from
            // the browser's pre-destruction sweep after the Mac side already
            // dropped the window controller.
            AppLogInfo("[ExtSidePanel] [Coordinator] no controller for windowId=\(windowId) (info=\(info == nil ? "nil" : "set"))")
            return
        }

        let panelState: BrowserState.ExtensionSidePanelState?
        if let info, let wrapper {
            guard let nsWrapper = wrapper as? (WebContentWrapper & NSObject) else {
                AppLogWarn("[ExtSidePanel] [Coordinator] wrapper cast failed windowId=\(windowId)")
                return
            }
            panelState = BrowserState.ExtensionSidePanelState(
                extensionId: info["extensionId"] as? String ?? "",
                displayName: info["displayName"] as? String ?? "",
                iconPNG: info["iconPNG"] as? Data,
                wrapper: nsWrapper
            )
        } else {
            panelState = nil
        }

        // Synchronous (NOT Task { @MainActor in ... }) so the outgoing NSView
        // is out of the hierarchy before returning to Chromium.
        MainActor.assumeIsolated {
            windowController.browserState.updateExtensionSidePanel(panelState)
        }
    }

    // =========================================================================
    // Content surface (Chromium → Mac)
    //
    // Same addressing and synchronous hop as the extension side panel: sent
    // right after mainBrowserWindowCreated for the same windowId, once per
    // Space instance and only while PhiContentSurface is on.
    // =========================================================================

    func contentSurfaceCreated(_ windowId: Int64, hostingView: NSView) {
        let manager = BrowserWindowControllersManager.shared
        guard let windowController = manager.getAllWindows()
                .first(where: { $0.windowId == Int(windowId) }) else {
            // Sent once per Space instance: a window created before browser
            // access keeps it until it is materialized, as it keeps its tabs.
            if manager.hasDanglingWindow(for: Int(windowId)) {
                manager.addContentSurfaceToDanglingWindow(hostingView, windowId: Int(windowId))
                return
            }
            AppLogWarn("[ContentSurface] [Coordinator] no controller for windowId=\(windowId)")
            return
        }
        MainActor.assumeIsolated {
            windowController.browserState.adoptContentSurface(hostingView)
        }
    }

    // =========================================================================
    // Tab groups (Chromium → Mac)
    //
    // Forwards all 5 bridge callbacks through EventBus, matching the
    // dispatch shape used by TabEvent. The actual state
    // updates happen in `BrowserState.handleTabGroup*`.
    // =========================================================================

    private func decodeGroupColor(_ wire: String, context: String) -> GroupColor {
        if let color = GroupColor(rawValue: wire) {
            return color
        }
        AppLogWarn(
            "[TAB_GROUPS] unknown wire color \"\(wire)\" in \(context); falling back to .grey"
        )
        return .grey
    }

    /// Routes a tab-group action: if the destination window is dangling
    /// (created pre-login, no BrowserState yet), the action is buffered
    /// for replay after `processDanglingWindow`. Otherwise it goes straight
    /// onto the EventBus. Without buffering, group events dropped during
    /// the dangling window flatten grouped tabs permanently on cold start.
    private func dispatchGroupAction(_ action: TabGroupEvent.TabGroupAction,
                                      windowId: Int64) {
        let id = windowId.intValue
        let manager = BrowserWindowControllersManager.shared
        if manager.hasDanglingWindow(for: id) {
            manager.addPendingGroupActionToDanglingWindow(action, windowId: id)
            return
        }
        EventBus.shared.send(TabGroupEvent(browserId: id, action: action))
    }

    func tabGroupCreated(_ windowId: Int64,
                         tokenHex: String,
                         title: String,
                         color: String,
                         isCollapsed: Bool,
                         initialTabIds: [NSNumber]) {
        let decodedColor = decodeGroupColor(color, context: "tabGroupCreated token=\(tokenHex)")
        let tabIds = initialTabIds.map { $0.intValue }
        dispatchGroupAction(.groupCreated(token: tokenHex,
                                           title: title,
                                           color: decodedColor,
                                           isCollapsed: isCollapsed,
                                           initialTabIds: tabIds),
                            windowId: windowId)
    }

    func tabGroupVisualDataChanged(_ windowId: Int64,
                                    tokenHex: String,
                                    title: String,
                                    color: String,
                                    isCollapsed: Bool) {
        let decodedColor = decodeGroupColor(
            color,
            context: "tabGroupVisualDataChanged token=\(tokenHex)")
        dispatchGroupAction(.groupVisualDataChanged(token: tokenHex,
                                                     title: title,
                                                     color: decodedColor,
                                                     isCollapsed: isCollapsed),
                            windowId: windowId)
    }

    func tabGroupClosed(_ windowId: Int64, tokenHex: String) {
        dispatchGroupAction(.groupClosed(token: tokenHex), windowId: windowId)
    }

    func tabJoinedGroup(_ windowId: Int64, tabId: Int64, tokenHex: String) {
        dispatchGroupAction(.tabJoinedGroup(tabId: tabId.intValue, token: tokenHex),
                            windowId: windowId)
    }

    func tabLeftGroup(_ windowId: Int64, tabId: Int64, tokenHex: String) {
        dispatchGroupAction(.tabLeftGroup(tabId: tabId.intValue, token: tokenHex),
                            windowId: windowId)
    }

    @objc(showBrowserFullscreenExitHint:toastId:message:keycap:)
    func showBrowserFullscreenExitHint(_ windowId: Int64, toastId: String,
                                       message: String, keycap: String) -> Bool {
        guard Thread.isMainThread, !message.isEmpty, let id = UUID(uuidString: toastId),
              let controller = BrowserWindowControllersManager.shared.controller(for: Int(windowId))
        else { return false }
        // A background Space must not present a hint over the current one.
        guard controller.isPresentedOrLegacy else { return true }
        return OverlayToastCenter.shared.showBrowserFullscreenExitHint(
            message: message, keycap: keycap, id: id, windowId: controller.windowId)
    }

    @objc(showContentFullscreenExitHint:message:keycap:)
    func showContentFullscreenExitHint(_ windowId: Int64, message: String, keycap: String) -> (() -> Void)? {
        guard Thread.isMainThread, !message.isEmpty, !keycap.isEmpty,
              let controller = BrowserWindowControllersManager.shared.controller(for: Int(windowId)),
              let window = controller.window else { return nil }
        guard controller.isPresentedOrLegacy else { return {} }
        return ContentFullscreenHintPanel.present(over: window, message: message, keycap: keycap)
    }

    @objc(showToast:windowId:toastId:message:shareURL:duration:)
    func showToast(_ tabId: Int64, windowId: Int64, toastId: String,
                   message: String, shareURL: String, duration: TimeInterval) -> Bool {
        // The synchronous result lets Chromium fall back when no native host exists.
        guard Thread.isMainThread, !message.isEmpty,
              let controller = BrowserWindowControllersManager.shared
                .controller(for: Int(windowId)) else { return false }
        let id: UUID
        if toastId.isEmpty {
            id = UUID()
        } else if let parsedID = UUID(uuidString: toastId) {
            id = parsedID
        } else {
            return false
        }
        let shareURLs = shareURL.isEmpty ? [] : URL(string: shareURL).map { [$0] } ?? []
        if controller.browserState.peekState.peekTab(withId: Int(tabId)) != nil {
            return (controller as? SpaceSessionWindowController)?.peekPanelControllerIfLoaded?.showToast(
                id: id, message: message, shareURLs: shareURLs,
                duration: duration, tabId: Int(tabId)) ?? false
        }
        return OverlayToastCenter.shared.show(
            title: message, duration: duration, placement: .topTrailing,
            shareURLs: shareURLs, in: .windowId(Int(windowId)), id: id) != nil
    }

    @objc(dismissToast:windowId:)
    func dismissToast(_ toastId: String, windowId: Int64) {
        guard Thread.isMainThread, let id = UUID(uuidString: toastId) else { return }
        OverlayToastCenter.shared.dismiss(id: id)
        (BrowserWindowControllersManager.shared.controller(for: Int(windowId)) as? SpaceSessionWindowController)?
            .peekPanelControllerIfLoaded?.dismissToast(id: id)
    }

    @objc(linkToHighlightCopied:windowId:url:isShortLink:)
    func link(toHighlightCopied tabId: Int64, windowId: Int64, url: String, isShortLink: Bool) {
        guard !url.isEmpty, let copiedURL = URL(string: url) else { return }
        DispatchQueue.main.async {
            guard let controller = BrowserWindowControllersManager.shared
                .controller(for: Int(windowId)) else { return }
            // Chromium already wrote the clipboard, including long-link fallback.
            if controller.browserState.peekState.peekTab(withId: Int(tabId)) != nil {
                (controller as? SpaceSessionWindowController)?.peekPanelControllerIfLoaded?
                    .showHighlightLinkCopyConfirmation(url: copiedURL, tabId: Int(tabId))
            } else {
                OverlayToastCenter.shared.showHighlightLinkCopyConfirmation(url: copiedURL, in: controller.browserState)
            }
        }
        
        if PhiPreferences.GeneralSettings.shortHighlightLinksEnabled.loadValue() {
            PostHogSDK.shared.capture("highlight_link_copied", properties: [
                "is_short_link": isShortLink
            ])
        }
    }

    func targetURLChanged(_ tabId: Int64, windowId: Int64, url: String) {
        guard let windowController = BrowserWindowControllersManager.shared
            .getAllWindows()
            .first(where: { $0.windowId == Int(windowId) }) else {
            return
        }

        DispatchQueue.main.async {
            let shouldDisplay = !url.isEmpty &&
                              !url.hasPrefix("about:") &&
                              !url.hasPrefix("chrome:")
            windowController.browserState.targetURL = shouldDisplay ? url : ""
        }
    }
}

extension PhiChromiumCoordinator {
    @MainActor
    func dispatchCommand(_ commandId: Int32, window: NSWindow) -> Bool {
        return CommandDispatcher.dispatchCommand(commandId, window: window)
    }
    
    @MainActor
    func commandDispatch(_ sender: Any, window: NSWindow) -> Bool {
        return CommandDispatcher.dispatchCommand(sender, window: window)
    }
    
    @MainActor
    func handleKeyEquivalent(_ event: NSEvent, window: NSWindow) -> Bool {
        return CommandDispatcher.handleKeyEquivalent(event, window: window)
    }
}

extension PhiChromiumCoordinator {
    func extensionsLoaded(_ extensions: [[AnyHashable : Any]]) {

    }
    
    func extensionTriggered(_ extensionId: String) {

    }
    
    func extensionPinned(_ extensionId: String) {

    }
    
    func extensionUnpinned(_ extensionId: String) {

    }
    
    func extensionMoved(_ extensionId: String, to newIndex: Int32) {

    }

    func extensionInstallResult(_ extensionId: String, status: String) {
    }

}

extension PhiChromiumCoordinator {
    func omniboxResultChanged(_ matches: [[AnyHashable : Any]], originalInput: String, windowId: Int64) {
        guard let infos = matches as? [[String: Any]] else {
            return
        }
        EventBus.shared.send(OmniEvent(browserId: Int(windowId),
                                       action: .searchSuggestionResultChanged(suggestions: infos,
                                                                              originalInput: originalInput)))
    }
}

// MARK: - Split view notifications

extension PhiChromiumCoordinator {
    func splitCreated(_ splitId: String,
                      tabIds: [NSNumber],
                      layout: String,
                      fractions: [NSNumber],
                      title: String,
                      icon: String,
                      windowId: Int64) {
        let ids = tabIds.map { $0.intValue }
        let shares = fractions.map { $0.doubleValue }
        AppLogDebug("[Split] created: id=\(splitId) tabs=\(ids) layout=\(layout) fractions=\(shares) window=\(windowId)")
        EventBus.shared.send(SplitEvent(
            browserId: windowId.intValue,
            action: .created(splitId: splitId,
                             tabIds: ids,
                             layout: parseBridgeLayout(layout),
                             fractions: shares,
                             title: title,
                             icon: icon)))
    }

    func splitVisualsChanged(_ splitId: String,
                             layout: String,
                             fractions: [NSNumber],
                             title: String,
                             icon: String,
                             windowId: Int64) {
        EventBus.shared.send(SplitEvent(
            browserId: windowId.intValue,
            action: .visualsChanged(splitId: splitId,
                                    layout: parseBridgeLayout(layout),
                                    fractions: fractions.map { $0.doubleValue },
                                    title: title,
                                    icon: icon)))
    }

    private func parseBridgeLayout(_ raw: String) -> SplitLayout {
        if let layout = SplitLayout(bridgeString: raw) { return layout }
        AppLogError("[Split] unknown bridge layout string '\(raw)' — defaulting to vertical")
        return .vertical
    }

    func splitContentsChanged(_ splitId: String,
                              tabIds: [NSNumber],
                              windowId: Int64) {
        let ids = tabIds.map { $0.intValue }
        AppLogDebug("[Split] contentsChanged: id=\(splitId) tabs=\(ids) window=\(windowId)")
        EventBus.shared.send(SplitEvent(
            browserId: windowId.intValue,
            action: .contentsChanged(splitId: splitId, tabIds: ids)))
    }

    func splitRemoved(_ splitId: String, windowId: Int64) {
        AppLogDebug("[Split] removed: id=\(splitId) window=\(windowId)")
        EventBus.shared.send(SplitEvent(
            browserId: windowId.intValue,
            action: .removed(splitId: splitId)))
    }

    /// A companion app's page action chosen in the web-content right-click
    /// menu: reported to the channel that registered it.
    @objc(pageActionInvoked:channelId:info:)
    func pageActionInvoked(_ actionId: String, channelId: String, info: [String: Any]) {
        DispatchQueue.main.async {
            AppController.shared?.invokePageActionFromContextMenu(actionId: actionId, channelId: channelId,
                                                                   info: info)
        }
    }

    func openReaderView(forTabId tabId: Int64, windowId: Int64) {
        AppLogInfo("📖 [Reader] context menu asked for Reader View: " +
                   "tab=\(tabId) window=\(windowId)")
        EventBus.shared.send(TabEvent(
            browserId: windowId.intValue,
            action: .openReaderView(tabId: tabId.intValue)))
    }

    func collapseAIChat(forTabId tabId: Int64, windowId: Int64) {
        AppLogDebug("[AIChat] openPhiChat asked to collapse its source panel: " +
                    "tab=\(tabId) window=\(windowId)")
        EventBus.shared.send(TabEvent(
            browserId: windowId.intValue,
            action: .collapseAIChat(chatTabId: tabId.intValue)))
    }

    func tabSharingSnapshotDidChange(_ snapshot: [String: Any], windowId: Int64) {
        guard let state = BrowserWindowControllersManager.shared
            .getBrowserState(for: windowId.intValue) else {
            return
        }
        state.tabSharingState.apply(TabSharingSnapshot(dictionary: snapshot))
    }

    func openLinkAsSplitPartner(withPartnerTabId partnerTabId: Int64,
                                url: String,
                                windowId: Int64) {
        AppLogDebug("[Split] openLinkAsSplitPartner: partner=\(partnerTabId) url=\(url) window=\(windowId)")
        EventBus.shared.send(SplitEvent(
            browserId: windowId.intValue,
            action: .openLinkAsSplitPartner(partnerTabId: partnerTabId.intValue,
                                            url: url)))
    }

    func openLinkAsPeek(withSourceTabId sourceTabId: Int64,
                        url: String,
                        windowId: Int64) {
        AppLogDebug("👀 [Peek] openLinkAsPeek: source=\(sourceTabId) url=\(url) window=\(windowId)")
        EventBus.shared.send(TabEvent(
            browserId: windowId.intValue,
            action: .openLinkAsPeek(sourceTabId: sourceTabId.intValue, url: url)))
    }

    // Synchronous query from Chromium's context-menu build: "Open Link in
    // Peek View" is offered only while the Peek feature toggle (Settings ›
    // General) is on and a sidebar layout is active — Peek is a
    // sidebar-layout surface.
    func isPeekLinkSurfaceEnabled() -> Bool {
        PhiPreferences.GeneralSettings.peekViewEnabled.loadValue()
            && !PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional
    }

    // Synchronous query from Chromium as it creates the new foreground tab of
    // a link: whether that tab opens in the Peek panel on its own. Chromium
    // keeps the tab's first load in its window when it does.
    func opensAutoPeekForLink(fromTabId sourceTabId: Int64,
                              url: String,
                              windowId: Int64) -> Bool {
        BrowserWindowControllersManager.shared
            .getBrowserState(for: windowId.intValue)?
            .opensAutoPeek(forLinkFrom: sourceTabId.intValue, urlString: url) ?? false
    }

    // Synchronous query from Chromium as it opens an extension popup no click
    // asked for: where this window shows the extension's icon.
    func extensionPopupAnchorRect(forExtensionId extensionId: String,
                                  windowId: Int64) -> NSValue? {
        MainActor.assumeIsolated {
            BrowserWindowControllersManager.shared
                .getBrowserState(for: windowId.intValue)?
                .extensionManager.popupAnchors
                .anchorRect(forExtensionId: extensionId)
                .map(NSValue.init(rect:))
        }
    }

    // Content blocking of a profile published a new rule generation or
    // changed status; the Privacy pane's facade re-reads on this.
    func contentBlockingStatusChanged(_ profileId: String) {
        NotificationCenter.default.post(name: .contentBlockingStatusChanged, object: profileId)
    }
}

extension Int64 {
    var intValue: Int { Int(self) }
}

extension Int {
    var int64Value: Int64 { Int64(self) }
}

#if PHI_OSS_BUILD && PHI_LAYER_PROBE
/// The renderer lab starts a private, short-lived guest process. It never
/// exports the window compositor, which might include unrelated pages.
/// Chromium's CALayerHost contextId is SPI. Keep this out of shipping builds.
@MainActor
private enum RemoteLayerProbe {
    static func start() {
        guard CommandLine.arguments.contains("--athena-layer-probe"),
              let profile = FileSystemUtils.launchUserDataDirectory,
              profile.hasSuffix("/profile"),
              let address = ProcessInfo.processInfo.environment["ATHENA_CHAT_DEV_URL"],
              let page = URL(string: address), page.scheme == "http", page.host == "127.0.0.1",
              page.port != nil, page.user == nil, page.password == nil else { return }
        let base = URL(fileURLWithPath: profile).deletingLastPathComponent()
        let output = base.appendingPathComponent("surface")
        var requested = false
        var bound: Tab?
        var current = ""
        let parent = getppid()
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard getppid() == parent else { exit(0) }
                let controller = BrowserWindowControllersManager.shared.getAllWindows().first
                if !requested {
                    guard let controller, controller.windowId != 0,
                          let bridge = ChromiumLauncher.sharedInstance().bridge else { return }
                    requested = true
                    bridge.createNewTab(withUrl: address, windowId: Int64(controller.windowId),
                                        customGuid: nil, focusAfterCreate: true)
                    return
                }
                guard let controller, controller.browserState.contentSurfaceView == nil,
                      let tab = controller.browserState.focusingTab, tab.url == address,
                      bound == nil || bound === tab, let view = tab.webContentView,
                      let layer = view.layer, let id = findContext(layer) else {
                    if !current.isEmpty {
                        try? FileManager.default.removeItem(at: output)
                        current = ""
                    }
                    return
                }
                if bound == nil {
                    bound = tab
                    readInput(tab, page: page)
                    view.window?.orderOut(nil)
                }
                let description = "\(id) \(view.bounds.width) \(view.bounds.height)"
                guard current != description else { return }
                do {
                    try description.write(to: output, atomically: true, encoding: .utf8)
                    current = description
                    fputs("Phi probe published a page layer.\n", stderr)
                } catch { exit(1) }
            }
        }
    }

    private static func findContext(_ layer: CALayer) -> UInt32? {
        if NSStringFromClass(type(of: layer)) == "CALayerHost",
           layer.responds(to: NSSelectorFromString("contextId")),
           let id = layer.value(forKey: "contextId") as? NSNumber, id.uint32Value != 0 {
            return id.uint32Value
        }
        for child in layer.sublayers ?? [] {
            if let id = findContext(child) { return id }
        }
        return nil
    }

    private static func readInput(_ tab: Tab, page: URL) {
        DispatchQueue.global(qos: .userInitiated).async {
            while let line = readLine() {
                DispatchQueue.main.async {
                    guard tab.url == page.absoluteString, let view = tab.webContentView,
                          let window = view.window else { return }
                    let fields = line.split(separator: " ")
                    if fields.count == 3, fields[0] == "click",
                       let x = Double(fields[1]), let y = Double(fields[2]) {
                        let p = NSPoint(x: x, y: view.isFlipped ? y : view.bounds.height - y)
                        guard view.bounds.contains(p),
                              let hit = view.hitTest(view.convert(p, to: view.superview)) else { return }
                        let location = view.convert(p, to: nil)
                        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
                            if type == .leftMouseDown { hit.mouseDown(with: event) }
                            else { hit.mouseUp(with: event) }
                        }
                    } else if line.hasPrefix("text "), let data = Data(base64Encoded: String(line.dropFirst(5))),
                              let text = String(data: data, encoding: .utf8),
                              let responder = window.firstResponder as? NSView, responder.isDescendant(of: view),
                              let input = responder as? NSTextInputClient {
                        input.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
                    }
                }
            }
        }
    }
}
#endif

/// Production documents use the shared pool. Only the QA fixture can lend a synthetic tab.
@MainActor
private enum AthenaPageGuest {
    #if ATHENA_LIVE_QA
    private static var rendezvous: String?
    private static var restore: (() -> Bool)?
    private static var session: AnyObject?
    #endif

    // Never run exit handlers on the pipe thread. C++ process statics
    // include the widget registry still used by the main-thread compositor.
    private static func finish(_ status: Int32) -> Never {
        #if ATHENA_LIVE_QA
        if CommandLine.arguments.dropFirst().first == "--athena-live-check" {
            AgentCDPListener.shared.stopDisposableListener()
        }
        if let session { _ = PhiDetachGuest(session) }
        session = nil
        #endif
        if ApplicationState.isTemporarySpace { AgentCDPListener.shared.stopDisposableListener() }
        exit(status)
    }

    static func start() {
        guard let profile = FileSystemUtils.launchUserDataDirectory, profile.hasSuffix("/profile"),
              URL(fileURLWithPath: profile).deletingLastPathComponent().lastPathComponent.hasPrefix("AthenaPage-")
        else { exit(32) }
        let parent = getppid()
        if ApplicationState.isAthenaBackgroundFixture {
            AgentCDPListener.shared.start()
            return
        }
        if ApplicationState.isTemporarySpace {
            startTemporarySpace(parent: parent)
            return
        }
        if CommandLine.arguments.dropFirst().first == "--athena-page-guest",
           CommandLine.arguments.dropFirst(3).contains("--athena-multi-page") {
            AthenaPagePool.shared.start(parent: parent)
            return
        }
        #if ATHENA_LIVE_QA
        if CommandLine.arguments.dropFirst().first == "--athena-live-check" {
            DispatchQueue.global(qos: .userInitiated).async {
                guard let address = readLine(), let url = URL(string: address),
                      url.scheme == "http", url.host == "127.0.0.1", url.port != nil,
                      url.path == "/native-handoff", url.user == nil, url.password == nil
                else { DispatchQueue.main.async { finish(48) }; return }
                DispatchQueue.main.async { bind(address, parent: parent) }
                if let service = readLine() {
                    DispatchQueue.main.async { rendezvous = service }
                }
                while let line = readLine() {
                    DispatchQueue.main.async {
                        guard session != nil, line == "return",
                              restore?() == true else { finish(49) }
                        self.session = nil
                        restore = nil
                    }
                }
                DispatchQueue.main.async { finish(0) }
            }
            return
        }
        #endif
        finish(33)
    }

    /// This browser has its own empty data directory and one control
    /// connection to the verified parent. The initial shell stays hidden.
    /// Handing back keeps the guest alive until its last user window closes.
    private static func startTemporarySpace(parent: pid_t) {
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        var shell: Int?
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard getppid() == parent else { finish(0) }
                let windows = BrowserWindowControllersManager.shared.getAllWindows()
                if let shell {
                    if AgentDirectChannelRegistry.returnedTemporarySpace && !windows.contains(where: { $0.windowId != shell }) { finish(0) }
                    return
                }
                guard ProcessInfo.processInfo.systemUptime < deadline else { finish(60) }
                guard let first = windows.first, first.windowId != 0,
                      first.browserState.focusingTab != nil,
                      ChromiumLauncher.sharedInstance().bridge != nil,
                      SpaceManager.shared.acceptsStoreAction() else { return }
                first.window?.orderOut(nil)
                shell = first.windowId
                AgentCDPListener.shared.start()
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let command = readLine()
            DispatchQueue.main.async {
                guard AgentDirectChannelRegistry.returnedTemporarySpace else { finish(0) }
                // Athena keeps stdin open across handback while it owns the
                // driver. Losing that pipe revokes the remaining agent access.
                AgentCDPListener.shared.stop()
                #if ATHENA_LIVE_QA
                // A signed fixture can exercise closing the returned guest
                // without ever targeting an installed browser or its tabs.
                if command == "qa-close-returned-space" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        for controller in BrowserWindowControllersManager.shared.getAllWindows()
                            where controller.browserState.isIncognito && controller.window?.isVisible == true {
                            controller.window?.performClose(nil)
                        }
                    }
                }
                #endif
            }
        }
    }

    #if ATHENA_LIVE_QA
    private static func bind(_ address: String, parent: pid_t) {
        var requested = false
        var announced = false
        var stage: Int32 = 41
        var stableWindow: Int64?
        var attached: Tab?
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard getppid() == parent else { finish(0) }
                // Once the signed fixture has advertised its socket, its
                // owner may run unrelated workspace checks before attaching
                // a driver. The parent pipe and watchdog still bound its life.
                let waitingForStartup = attached == nil && !announced
                if waitingForStartup && ProcessInfo.processInfo.systemUptime > deadline { finish(stage) }
                let windows = BrowserWindowControllersManager.shared.getAllWindows()
                guard let controller = windows.first, controller.windowId != 0 else {
                    if attached != nil { finish(37) }
                    return
                }
                if !requested {
                    guard let bridge = ChromiumLauncher.sharedInstance().bridge else { return }
                    stage = 42
                    let id = Int64(controller.windowId)
                    guard controller.browserState.focusingTab != nil, stableWindow == id else {
                        stableWindow = id
                        return
                    }
                    stage = 43
                    requested = bridge.createNewTabStrictly(withUrl: address, windowId: id,
                                                            focusAfterCreate: true)
                    if requested { stage = 44 }
                    return
                }
                guard let tab = controller.browserState.focusingTab, tab.url == address else {
                    if attached != nil { finish(38) }
                    return
                }
                if let attached {
                    if attached !== tab || windows.count != 1 { finish(39) }
                    return
                }
                stage = 45
                guard let view = tab.webContentView, let window = view.window else { return }
                let shared = CommandLine.arguments.contains("--enable-features=PhiContentSurface")
                guard !tab.isLoading, tab.title == "Session handoff" else { return }
                guard (controller.browserState.contentSurfaceView != nil) == shared,
                      !shared || PhiSupportsPairedSurface() else { finish(51) }
                if !announced {
                    announced = true
                    AgentCDPListener.shared.start()
                    FileHandle.standardOutput.write(Data("ready\n".utf8))
                }
                guard let rendezvous else { return }
                guard let container = view.superview as? WebContentHostView,
                      let lease = container.beginRemotePresentation(of: view),
                      let handle = PhiAttachPairedView(view, rendezvous, 580, 520) else { finish(50) }
                restore = {
                    guard controller.browserState.focusingTab === tab, tab.webContentView === view,
                          container.window === window else { return false }
                    let success = lease.finish(restore: true) { PhiDetachGuest(handle) }
                    window.orderBack(nil)
                    return success && view.window === window
                }
                view.isHidden = true
                session = handle as AnyObject
                attached = tab
                window.orderOut(nil)
            }
        }
    }
    #endif
}

// MARK: - Athena multi-page guest

private enum AthenaPageCommand {
    static let messageLimit = 16 * 1024 * 1024
    static let resourceLimit = 32 * 1024 * 1024
    static let frameLimit = 44 * 1024 * 1024

    struct Size {
        let width: Int32
        let height: Int32
    }
    struct Document {
        let url: String
        let playerURL: String?
        let reader: Bool
        var size: Size
    }
    case open(String, Document)
    case resize(String, Size)
    case close(String)
    case reply(String, String, Data?)
    case event(String, String)

    init?(_ line: Data) {
        guard !line.contains(0), String(data: line, encoding: .utf8) != nil,
              let fields = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let id = Self.identifier(fields["id"]), let op = fields["op"] as? String else { return nil }
        if op == "reply", fields.count == 4, let requestID = Self.identifier(fields["requestID"]) {
            if fields["data"] is NSNull {
                self = .reply(id, requestID, nil)
            } else {
                guard let encoded = fields["data"] as? String, let data = Data(base64Encoded: encoded),
                      data.count <= Self.resourceLimit else { return nil }
                self = .reply(id, requestID, data)
            }
            return
        }
        if op == "event", fields.count == 3 {
            guard let encoded = fields["data"] as? String, let data = Data(base64Encoded: encoded),
                  data.count <= Self.messageLimit, let json = String(data: data, encoding: .utf8),
                  !json.isEmpty else { return nil }
            self = .event(id, json)
            return
        }
        guard line.count < 8192 else { return nil }
        if op == "close", fields.count == 2 {
            self = .close(id)
            return
        }
        guard let width = Self.dimension(fields["width"]), let height = Self.dimension(fields["height"]) else { return nil }
        let size = Size(width: width, height: height)
        if op == "resize", fields.count == 4 {
            self = .resize(id, size)
            return
        }
        let player = fields["playerURL"] as? String
        guard op == "open", fields.count == (player == nil ? 6 : 7),
              let reader = fields["reader"] as? NSNumber, CFGetTypeID(reader) == CFBooleanGetTypeID(),
              let url = fields["url"] as? String,
              Self.validDocument(url, reader: reader.boolValue, player: player) else { return nil }
        self = .open(id, Document(url: url, playerURL: player, reader: reader.boolValue, size: size))
    }

    private static func identifier(_ value: Any?) -> String? {
        guard let id = value as? String, UUID(uuidString: id)?.uuidString.lowercased() == id else { return nil }
        return id
    }

    private static func dimension(_ value: Any?) -> Int32? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let size = number as? Int32, (1...4096).contains(size) else { return nil }
        return size
    }

    private static func validDocument(_ address: String, reader: Bool, player: String?) -> Bool {
        guard address.utf8.allSatisfy({ (33...126).contains($0) && $0 != 92 && $0 != 35 }) else { return false }
        switch address.prefix(while: { $0 != "?" }) {
        case "chrome-untrusted://athena-chat/", "chrome-untrusted://athena-settings/":
            return !reader && player == nil
        case "chrome-untrusted://athena-reader/":
            return reader && player == nil
        case "chrome-untrusted://athena-player/":
            guard reader, let player else { return false }
            // Only the two canonical Reader embed formats can leave the guest.
            let youtube = #"\Ahttps://www\.youtube-nocookie\.com/embed/[A-Za-z0-9_-]{11}\?autoplay=1&playsinline=1&start=[0-9]{1,9}\z"#
            let bilibili = #"\Ahttps://player\.bilibili\.com/player\.html\?bvid=BV[a-zA-Z0-9]{10}&page=[0-9]{1,9}&autoplay=1&t=[0-9]{1,9}\z"#
            return [youtube, bilibili].contains { player.range(of: $0, options: .regularExpression) != nil }
        default:
            return false
        }
    }

    // Read in chunks. A full resource response can span thousands of reads.
    // Consume synchronously so the pipe limits queued main-thread work.
    static func readCommands(_ consume: (AthenaPageCommand) -> Void) -> Int32 {
        var buffer = [UInt8](repeating: 0, count: 65536)
        var line = Data()
        while true {
            let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
            if count == 0 { return line.isEmpty ? 0 : 54 }
            if count == -1 && errno == EINTR { continue }
            guard count > 0 else { return 54 }
            var remaining = buffer.prefix(count)
            while !remaining.isEmpty {
                let end = remaining.firstIndex(of: 10) ?? remaining.endIndex
                let chunk = remaining[..<end]
                guard line.count + chunk.count < frameLimit else { return 54 }
                line.append(contentsOf: chunk)
                if end == remaining.endIndex { break }
                guard let command = AthenaPageCommand(line) else { return 54 }
                consume(command)
                line = Data()
                remaining = remaining[(end + 1)...]
            }
        }
    }
}

@MainActor
private final class AthenaPagePool: NSObject {
    static let shared = AthenaPagePool()
    private var quitting = false

    override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(quitRequested),
                           name: .init("PhiWillTryToTerminateApplicationNotification"), object: nil)
        center.addObserver(self, selector: #selector(quitCancelled),
                           name: .init("PhiDidCancelTerminateApplicationNotification"), object: nil)
    }

    @objc private func quitRequested(_ note: Notification) { quitting = true }
    @objc private func quitCancelled(_ note: Notification) { quitting = false }


    private enum Page {
        case pending(AthenaPageCommand.Document)
        case attached(AnyObject)
    }
    private enum Reply: String {
        case attached, failed, closed
    }

    private struct Request {
        let page: String
        let resource: Bool
        let deadline: TimeInterval
        let reply: (Data?) -> Void
    }
    private let output = DispatchQueue(label: "Phi.AthenaDocumentWriter")
    private var queuedBytes = 0
    private var requests = [String: Request]()
    private var channel: AnyObject?
    private var pages = [String: Page]()
    private var stableWindow: Int64?
    private var deadline: TimeInterval = 0

    func start(parent: pid_t) {
        deadline = ProcessInfo.processInfo.systemUptime + 20
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated { self.tick(parent: parent) }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let status = AthenaPageCommand.readCommands { command in
                DispatchQueue.main.sync { self.receive(command) }
            }
            DispatchQueue.main.async { self.finish(status) }
        }
    }

    private func tick(parent: pid_t) {
        guard getppid() == parent else { finish(0) }
        // Chromium closes its windows before AppKit's termination delegate
        // runs. Let Chromium finish guest teardown without racing exit(37).
        guard !quitting else { return }
        let now = ProcessInfo.processInfo.systemUptime
        for (key, request) in requests where now >= request.deadline {
            requests.removeValue(forKey: key)?.reply(nil)
        }
        if channel == nil && now > deadline { finish(55) }
        let windows = BrowserWindowControllersManager.shared.getAllWindows()
        guard windows.count <= 1 else { finish(39) }
        guard let controller = windows.first, controller.windowId != 0 else {
            if channel != nil { finish(37) }
            stableWindow = nil
            return
        }
        if let window = controller.window, window.isVisible { window.orderOut(nil) }
        let id = Int64(controller.windowId)
        if channel == nil {
            guard ChromiumLauncher.sharedInstance().bridge != nil,
                  controller.browserState.focusingTab != nil, stableWindow == id else {
                stableWindow = id
                return
            }
            guard let pool = PhiConnectAthenaPool() else { finish(56) }
            channel = pool as AnyObject
            for (key, page) in pages {
                if case .pending(let doc) = page { attach(key, doc) }
            }
        } else {
            guard stableWindow == id else { finish(37) }
            for (key, page) in pages {
                if case .attached(let child) = page, !PhiPairedViewConnected(child) {
                    end(key, .failed)
                }
            }
        }
    }

    private func receive(_ command: AthenaPageCommand) {
        switch command {
        case let .open(id, document):
            guard pages[id] == nil, pages.count < 32 else { finish(54) }
            pages[id] = .pending(document)
            if channel != nil { attach(id, document) }
        case let .resize(id, size):
            // A resize or close can already be in flight when a child disconnects.
            switch pages[id] {
            case .pending(var document):
                document.size = size
                pages[id] = .pending(document)
            case .attached(let child):
                if !PhiResizeGuest(child, size.width, size.height) { end(id, .failed) }
            case nil: break
            }
        case .close(let id):
            end(id, .closed)
        case let .reply(id, key, data):
            guard let request = requests[key], request.page == id else { return }
            requests.removeValue(forKey: key)
            let limit = request.resource ? AthenaPageCommand.resourceLimit : AthenaPageCommand.messageLimit
            request.reply((data?.count ?? 0) <= limit ? data : nil)
        case let .event(id, json):
            guard case .attached(let child) = pages[id] else { return }
            if !PhiPushAthenaEvent(child, json) { end(id, .failed) }
        }
    }

    private func attach(_ id: String, _ doc: AthenaPageCommand.Document) {
        guard let channel, let child = PhiOpenAthenaView(channel, doc.url, doc.playerURL,
            { [weak self] method, data, reply in
                guard let self else { reply(nil); return }
                self.send(id, method: method, data: data, reply: reply)
            }, "com.phibrowser.athena.view." + id, doc.reader, doc.size.width, doc.size.height) else {
            end(id, .failed)
            return
        }
        pages[id] = .attached(child as AnyObject)
        guard PhiPairedViewConnected(child) else { end(id, .failed); return }
        reply(id, .attached)
    }

    private func send(_ id: String, method: String, data: Data, reply: @escaping (Data?) -> Void) {
        guard pages[id] != nil, ["resource", "request", "ready", "open"].contains(method),
              data.count <= AthenaPageCommand.messageLimit, requests.count < 256 else {
            reply(nil)
            return
        }
        let requestID = UUID().uuidString.lowercased()
        let fields = ["op": "send", "id": id, "requestID": requestID,
                      "method": method, "data": data.base64EncodedString()]
        guard let frame = try? JSONSerialization.data(withJSONObject: fields, options: .withoutEscapingSlashes),
              queuedBytes + frame.count < AthenaPageCommand.frameLimit else {
            reply(nil)
            return
        }
        // The host can extend a picker request for up to ten minutes.
        let timeout: TimeInterval = method == "request" ? 610 : 60
        requests[requestID] = Request(page: id, resource: method == "resource",
                                     deadline: ProcessInfo.processInfo.systemUptime + timeout, reply: reply)
        write(frame)
    }

    private func cancelRequests(_ id: String) {
        for (key, request) in requests where request.page == id {
            requests.removeValue(forKey: key)?.reply(nil)
        }
    }

    private func end(_ id: String, _ state: Reply) {
        guard let page = pages.removeValue(forKey: id) else { return }
        cancelRequests(id)
        // A terminal reply permits Athena to unmap the remote view immediately.
        if case .attached(let child) = page, !PhiDetachGuest(child) { finish(57) }
        reply(id, state)
    }

    private func reply(_ id: String, _ state: Reply) {
        write(Data("{\"id\":\"\(id)\",\"state\":\"\(state.rawValue)\"}".utf8))
    }

    // Keep the UI thread available to drain input while stdout is full.
    // A single writer preserves order across lifecycle and document frames.
    private func write(_ frame: Data) {
        let line = frame + Data([10])
        queuedBytes += line.count
        guard queuedBytes <= AthenaPageCommand.frameLimit else { finish(58) }
        output.async {
            do { try FileHandle.standardOutput.write(contentsOf: line) }
            catch { DispatchQueue.main.async { self.finish(58) }; return }
            DispatchQueue.main.async { self.queuedBytes -= line.count }
        }
    }

    private func finish(_ status: Int32) -> Never {
        while let id = pages.keys.first, let page = pages.removeValue(forKey: id) {
            cancelRequests(id)
            if case .attached(let child) = page { _ = PhiDetachGuest(child) }
        }
        channel = nil
        exit(status)
    }
}

// MARK: - End Athena multi-page guest

/// A source tab or a DevTools frontend stays in the browser process. Never
/// insert either into the page's remote host or send it across the bridge.
@MainActor
private final class SidebarInspectionPanel: NSPanel, NSWindowDelegate {
    let windowID: Int
    let tabID: Int
    private var dismiss: (() -> Void)?

    init(windowID: Int, tabID: Int, title: String, view: NSView, dismiss: @escaping () -> Void) {
        self.windowID = windowID
        self.tabID = tabID
        self.dismiss = dismiss
        super.init(contentRect: NSRect(x: 0, y: 0, width: 960, height: 680),
                   styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        self.title = title
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        delegate = self
        contentMinSize = NSSize(width: 320, height: 240)
        center()
        present(view)
    }

    override var canBecomeKey: Bool { true }

    func present(_ view: NSView) {
        guard let root = contentView else { return }
        if view.superview !== root {
            root.subviews.forEach { $0.removeFromSuperview() }
            view.wantsLayer = true
            view.translatesAutoresizingMaskIntoConstraints = true
            view.autoresizingMask = [.width, .height]
            view.frame = root.bounds
            root.addSubview(view)
        }
        view.isHidden = false
        makeKeyAndOrderFront(nil)
        makeFirstResponder(view)
    }

    func invalidate() {
        dismiss = nil
        close()
    }

    func windowWillClose(_ notification: Notification) {
        contentView?.subviews.forEach { $0.removeFromSuperview() }
        let action = dismiss
        dismiss = nil
        action?()
    }
}
