// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import Cocoa

extension BrowserState {
    func onAIEnabledChanged(_ enabled: Bool, sentinelOnLogin: Bool) {
        // AppController owns the trial's extension and Athena lifecycle. AI
        // turns off on sign-out or with the Off mode; each window dismisses
        // its own AI panels.
        if PhiBuildCapabilities.usesAthenaCanary {
            if !enabled { closeAllAIContent() }
            return
        }
        let effectiveEnabled = enabled && PhiBuildCapabilities.supportsAI
        if effectiveEnabled {
            ChromiumLauncher.sharedInstance().bridge?.enablePhiExtensions()
        } else {
            ChromiumLauncher.sharedInstance().bridge?.disablePhiExtensions(false)
        }
        if effectiveEnabled {
            updateSentinelRegistration(sentinelOnLogin)
        } else {
            Task {
                await SentinelHelper.unregister()
            }

            // Stop the watchdog BEFORE requesting termination so it does not
            // resurrect the Sentinel we are intentionally shutting down.
            MainActor.assumeIsolated { SentinelWatchdog.shared.stop() }
            SentinelHelper.requestTerminationForBrowserUpdate()
            closeAllAIContent()
        }
    }

    /// Re-asserts the disabled half of the AI toggle as a window comes up.
    ///
    /// `updateAISettings` only reacts to an edge, and `lastPhiAIEnabled` is
    /// seeded from the preference the window is born with. Guest entry turns
    /// AI off before the first window materializes, so that edge lands with no
    /// BrowserState listening and the one created afterwards sees no change —
    /// leaving the Phi extensions loaded for the whole session.
    ///
    /// Only the disabled half needs re-asserting: `ExtensionsProxy::Init`
    /// already re-enables the Phi extensions when the Mac-side toggle is on.
    /// The side effects of `onAIEnabledChanged` (Sentinel teardown and AI
    /// content teardown) belong to the toggle's edge and are deliberately not
    /// repeated per window.
    ///
    /// Deferred one runloop turn: on the ordinary window path this runs inside
    /// `Browser::Create`, before the owning window controller finished
    /// construction and registered itself. Disabling extensions there would
    /// re-enter the Mac side with registry change events for a window that is
    /// not yet addressable.
    func syncPhiExtensionsIfAIDisabled() {
        guard !PhiChromiumCoordinator.shared.shouldEnablePhiExtensions() else { return }
        DispatchQueue.main.async {
            guard !PhiChromiumCoordinator.shared.shouldEnablePhiExtensions() else { return }
            ChromiumLauncher.sharedInstance().bridge?.disablePhiExtensions(false)
        }
    }

    /// Only called when AI is enabled.
    func updateSentinelRegistration(_ launchOnLogin: Bool) {
        MainActor.assumeIsolated {
            AuthenticatedSentinelSessionLifecycle.reconcile(
                aiEnabled:
                    PhiPreferences.AISettings.phiAIEnabled.loadValue(),
                launchOnLogin: launchOnLogin
            )
        }
    }

    #if ATHENA_CANARY_TRIAL
    @MainActor
    func applyTrialSidebarPolicy(enabled: Bool, identity: ApplicationState.TrialIdentityChange) {
        let wasEnabled = lastPhiAIEnabled
        if wasEnabled != enabled { lastPhiAIEnabled = enabled }
        guard identity == .switched || identity == .signedOut || (wasEnabled && !enabled) else { return }

        // Keep expansion only. Closing removes panel pages, pending conversations,
        // output indicators and undo records before any new page can be created.
        aiChatTabsBeingCreated.removeAll()
        let expanded = enabled && identity == .switched ? tabs.filter { !$0.aiChatCollapsed } : []
        let wasCollapsed = aiChatCollapsed
        closeAllAIContent()
        guard !expanded.isEmpty else { return }
        aiChatCollapsed = wasCollapsed
        for tab in expanded where tabs.contains(where: { $0 === tab }) {
            tab.toggleAIChat(false)
            createAIChatTab(for: chatIdentifier(for: tab), chromeTabId: tab.guid)
        }
    }
    #endif

    func closeAllAIContent() {
        MainActor.assumeIsolated {
            SidecarAIOutputStateStore.shared.removeAll()
        }
        for tab in tabs {
            tab.toggleAIChat(true)
        }
        aiChatCollapsed = true

        let aiTabsSnapshot = aiChatTabs
        aiChatTabs.removeAll()
        for (_, aiTab) in aiTabsSnapshot {
            aiTab.webContentWrapper?.close()
        }
        clearAIChatPanelRecords()

        let conversationTabs = tabs.filter { tab in
            guard let url = tab.url else { return false }
            return url.hasPrefix("chrome://conversation") || url.hasPrefix("phi://conversation")
        }

        guard !conversationTabs.isEmpty else { return }

        let nonConversationCount = tabs.count - conversationTabs.count
        if nonConversationCount == 0 {
            createTab("chrome://newtab", focusAfterCreate: true)
        }

        for tab in conversationTabs {
            tab.webContentWrapper?.close()
        }
    }
}
