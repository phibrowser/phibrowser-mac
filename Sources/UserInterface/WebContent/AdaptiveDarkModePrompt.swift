// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import PostHog

/// The one-time offer of Adaptive Dark Mode. The first light-only page the
/// focused tab loads while Phi is dark asks whether to turn the feature on.
/// Turning it on darkens the page at once, then asks whether to keep it.
/// Once the user answers it, or sets Adaptive Tint themselves, the
/// offer never shows again.
@MainActor
enum AdaptiveDarkModePrompt {
    private static let handledKey = "adaptiveDarkModePromptHandled"
    private static var isChecking = false
    private static var offer: (id: UUID, windowId: Int)?

    private static var isHandled: Bool {
        get { UserDefaults.standard.bool(forKey: handledKey) }
        set { UserDefaults.standard.set(newValue, forKey: handledKey) }
    }

    static func markHandled() {
        isHandled = true
    }

    static func tabDidFinishLoading(_ tab: Tab) {
        guard !isHandled, !isChecking, !isOfferVisible,
              let browserState = eligibleState(), browserState.focusingTab === tab,
              let url = tab.url,
              let site = AdaptiveDarkModePreference.site(forURL: url),
              AdaptiveDarkModePreference.siteChoices[site] == nil,
              let wrapper = tab.webContentWrapper else { return }

        let tabId = ObjectIdentifier(tab)
        let windowId = browserState.windowId
        isChecking = true
        wrapper.checkPageLacksDarkAppearance { lacksDarkAppearance in
            MainActor.assumeIsolated {
                isChecking = false
                guard lacksDarkAppearance, !isHandled, !isOfferVisible,
                      let browserState = eligibleState(), browserState.windowId == windowId,
                      browserState.focusingTab.map(ObjectIdentifier.init) == tabId else { return }
                showOffer(in: browserState)
            }
        }
    }

    /// The window the offer would show in: the active, non-private window,
    /// while Phi is dark and the feature is off.
    private static func eligibleState() -> BrowserState? {
        guard let browserState = BrowserWindowControllersManager.shared.getActiveWindowState(),
              !browserState.isIncognito,
              NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua,
              !AdaptiveDarkModePreference.isEnabled else { return nil }
        return browserState
    }

    private static var isOfferVisible: Bool {
        guard let offer else { return false }
        return OverlayToastCenter.shared.visibleToasts(for: offer.windowId).contains { $0.id == offer.id }
    }

    private static func showOffer(in browserState: BrowserState) {
        let windowId = browserState.windowId
        let id = OverlayToastCenter.shared.show(
            title: NSLocalizedString("browser.adaptiveDarkMode.offer.title", value: "Turn on Adaptive Tint?", comment: "Adaptive Tint first-visit toast - Title shown the first time a website without a dark appearance loads while Phi is dark"),
            message: NSLocalizedString("browser.adaptiveDarkMode.offer.message", value: "Phi can tint websites that have no dark appearance of their own to match.", comment: "Adaptive Tint first-visit toast - Message below the title"),
            duration: .infinity,
            in: .windowId(windowId),
            action: OverlayToastAction(
                title: NSLocalizedString("browser.adaptiveDarkMode.offer.turnOn", value: "Turn On", comment: "Adaptive Tint first-visit toast - Button that turns on Adaptive Tint and darkens the current page"),
                isBordered: true
            ) {
                isHandled = true
                AdaptiveDarkModePreference.isEnabled = true
                PostHogSDK.shared.capture("adaptive_tint_offer_accepted")
                AppLogInfo("[AdaptiveDarkMode] First-visit offer accepted")
                showKeepQuestion(windowId: windowId)
            },
            secondaryAction: OverlayToastAction(
                title: NSLocalizedString("browser.adaptiveDarkMode.offer.cancel", value: "Cancel", comment: "Adaptive Tint first-visit toast - Button that declines Adaptive Tint; the toast does not show again"),
                isBordered: true
            ) {
                isHandled = true
                PostHogSDK.shared.capture("adaptive_tint_offer_declined")
                AppLogInfo("[AdaptiveDarkMode] First-visit offer declined")
            },
            colorScheme: .light
        )
        offer = id.map { ($0, windowId) }
        AppLogInfo("[AdaptiveDarkMode] First-visit offer shown")
    }

    private static func showKeepQuestion(windowId: Int) {
        OverlayToastCenter.shared.show(
            title: NSLocalizedString("browser.adaptiveDarkMode.keep.title", value: "Keep Adaptive Tint on?", comment: "Adaptive Tint toast - Title shown after the user turns the feature on from the first-visit toast and the page turns dark"),
            message: NSLocalizedString("browser.adaptiveDarkMode.keep.message", value: "You can change this later in Settings > General.", comment: "Adaptive Tint toast - Message below the keep question"),
            duration: .infinity,
            in: .windowId(windowId),
            action: OverlayToastAction(
                title: NSLocalizedString("browser.adaptiveDarkMode.keep.keep", value: "Keep", comment: "Adaptive Tint toast - Button that keeps Adaptive Tint on"),
                isBordered: true
            ) {
                AppLogInfo("[AdaptiveDarkMode] Kept after first-visit offer")
            },
            secondaryAction: OverlayToastAction(
                title: NSLocalizedString("browser.adaptiveDarkMode.keep.turnOff", value: "Turn Off", comment: "Adaptive Tint toast - Button that turns Adaptive Tint off again"),
                isBordered: true
            ) {
                AdaptiveDarkModePreference.isEnabled = false
                AppLogInfo("[AdaptiveDarkMode] Turned off after first-visit offer")
            },
            colorScheme: .dark
        )
    }
}
