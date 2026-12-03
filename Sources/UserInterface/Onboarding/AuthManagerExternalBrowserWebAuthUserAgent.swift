// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import AppKit
import Auth0

private enum AuthManagerBrowserTarget {
    case defaultBrowser
    case safari
}

final class AuthManagerExternalBrowserWebAuthUserAgent: WebAuthUserAgent {

    private let authorizeURL: URL
    private let callback: WebAuthProviderCallback
    private let registerCallbackURLListener: (@escaping (URL) -> Void) -> (() -> Void)
    private let queue = DispatchQueue(label: "com.phi.auth.external-browser-provider")

    private var isFinished = false
    private var unregisterCallbackURLListener: (() -> Void)?

    init(
        authorizeURL: URL,
        callback: @escaping WebAuthProviderCallback,
        registerCallbackURLListener: @escaping (@escaping (URL) -> Void) -> (() -> Void)
    ) {
        self.authorizeURL = authorizeURL
        self.callback = callback
        self.registerCallbackURLListener = registerCallbackURLListener
    }

    func start() {
        // The window the user started the sign-in from, recorded before the browser takes the
        // foreground (Phi is still active, so it is the key window).
        let startingWindow = Thread.isMainThread
            ? MainActor.assumeIsolated { NSApp.keyWindow ?? NSApp.mainWindow }
            : nil
        unregisterCallbackURLListener = registerCallbackURLListener(Self.callbackListener(
            authorizeURL: authorizeURL,
            resume: { _ = WebAuthentication.resume(with: $0) },
            returnToPhi: { [weak startingWindow] in Self.bringPhiForward(startingWindow) }
        ))

        let target = Self.resolveTarget()
        guard Self.open(authorizeURL, target: target) else {
            WebAuthentication.cancel()
            return
        }
    }

    func finish(with result: WebAuthResult<Void>) {
        let unregister = queue.sync { () -> (() -> Void)? in
            guard !isFinished else { return nil }
            isFinished = true
            let callback = unregisterCallbackURLListener
            unregisterCallbackURLListener = nil
            return callback
        }

        unregister?()
        callback(result)
    }

    private static func resolveTarget() -> AuthManagerBrowserTarget {
        guard let defaultBrowserBundleID = defaultBrowserBundleIdentifier(),
              let appBundleID = Bundle.main.bundleIdentifier else {
            return .defaultBrowser
        }
        return defaultBrowserBundleID == appBundleID ? .safari : .defaultBrowser
    }

    private static func open(_ url: URL, target: AuthManagerBrowserTarget) -> Bool {
        switch target {
        case .defaultBrowser:
            return NSWorkspace.shared.open(url)
        case .safari:
            guard let safariURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") else {
                return NSWorkspace.shared.open(url)
            }
            let configuration = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([url], withApplicationAt: safariURL, configuration: configuration)
            return true
        }
    }

    /// Handles a callback URL delivered to Phi: one that answers this request brings Phi
    /// back to the front and resumes the sign-in; any other is ignored.
    static func callbackListener(
        authorizeURL: URL,
        resume: @escaping (URL) -> Void,
        returnToPhi: @escaping () -> Void
    ) -> (URL) -> Void {
        { callbackURL in
            guard callbackMatchesAuthorizeRequest(
                authorizeURL: authorizeURL,
                callbackURL: callbackURL
            ) else {
                return
            }
            returnToPhi()
            resume(callbackURL)
        }
    }

    /// The browser that handed the callback over stays frontmost (Safari after "Open in Phi"
    /// on macOS 26), so Phi activates itself and raises the window the sign-in started from.
    /// From an inactive app only the legacy `activate(ignoringOtherApps:)` is honoured; the
    /// cooperative `NSApp.activate()` is declined while another app is active.
    private static func bringPhiForward(_ window: NSWindow?) {
        let run = {
            MainActor.assumeIsolated {
                CallbackForegroundReturn.live(window: window).run()
            }
        }
        if Thread.isMainThread {
            run()
        } else {
            DispatchQueue.main.async(execute: run)
        }
    }

    static func callbackMatchesAuthorizeRequest(
        authorizeURL: URL,
        callbackURL: URL
    ) -> Bool {
        guard let expectedState = stateQueryValue(in: authorizeURL) else {
            return true
        }
        return stateQueryValue(in: callbackURL) == expectedState
    }

    private static func stateQueryValue(in url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first { $0.name == "state" }?
            .value
    }

    private static func defaultBrowserBundleIdentifier() -> String? {
        guard let probeURL = URL(string: "http://example.com"),
              let appURL = LSCopyDefaultApplicationURLForURL(probeURL as CFURL, .all, nil)?.takeRetainedValue() as URL?,
              let bundle = Bundle(url: appURL) else {
            return nil
        }
        return bundle.bundleIdentifier
    }

}

/// Brings Phi to the front after a sign-in callback, in up to three steps, each only while Phi
/// is not the frontmost application:
///
/// 1. at once: the legacy `activate(ignoringOtherApps:)` (unconditionally) and the window the
///    sign-in started from raised. This is honoured when the browser handed the URL over
///    directly;
/// 2. at 0.3 s: Launch Services activates the running app (`NSWorkspace.openApplication` on
///    this bundle, no new instance), then the window is raised. After the user answered
///    Safari's "allow this website to open Phi?" sheet, macOS 26.6.2 declined step 1 three
///    times (staging, package 1102), while a Launch Services open of the same running app was
///    honoured. That open also sends the app a reopen event, which is ignored once
///    (`consumeReopenSuppression()`): it must not show the login window or open a browser
///    window. No URL is opened, so the callback is not delivered again;
/// 3. at 1 s: the Dock icon asks for attention (`requestUserAttention`).
///
/// Nothing runs after `deadline`. Each step logs its route and whether Phi was active and
/// frontmost before it; a last line logs the outcome. Metadata only.
@MainActor
struct CallbackForegroundReturn {
    enum Route: String {
        case legacyActivate = "legacy_activate"
        case launchServices = "launch_services"
        case dockAttention = "dock_attention"
    }

    static let steps: [(delay: TimeInterval, route: Route)] = [
        (0, .legacyActivate), (0.3, .launchServices), (1.0, .dockAttention),
    ]
    /// No step runs, and the outcome is logged, this long after the callback.
    static let deadline: TimeInterval = 2

    var isActive: () -> Bool
    var isFrontmost: () -> Bool
    var activate: () -> Void
    /// Asks Launch Services to activate the running app; calls back on the main actor.
    var activateThroughLaunchServices: (@escaping @MainActor () -> Void) -> Void
    var requestAttention: () -> Void
    var raiseWindow: () -> Void
    var schedule: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    var log: (String) -> Void

    func run() { step(0) }

    private func step(_ index: Int) {
        let active = isActive()
        let frontmost = isFrontmost()
        if index > 0, frontmost {
            logOutcome()
            return
        }
        let route = Self.steps[index].route
        log("[auth] callback foreground step \(index + 1)/\(Self.steps.count) route=\(route.rawValue) active=\(active) frontmost=\(frontmost)")
        switch route {
        case .legacyActivate:
            activate()
            raiseWindow()
        case .launchServices:
            let raise = raiseWindow
            activateThroughLaunchServices { raise() }
        case .dockAttention:
            requestAttention()
        }
        let next = index + 1
        if next < Self.steps.count {
            schedule(Self.steps[next].delay - Self.steps[index].delay) { step(next) }
        } else {
            schedule(Self.deadline - Self.steps[index].delay) { logOutcome() }
        }
    }

    private func logOutcome() {
        log("[auth] callback foreground outcome active=\(isActive()) frontmost=\(isFrontmost())")
    }

    // MARK: The reopen event of the Launch Services step

    private static var reopenSuppressedUntil: Date?

    /// True once for a reopen event that arrives within `deadline` of the Launch Services step;
    /// `applicationShouldHandleReopen` then does nothing.
    static func consumeReopenSuppression(now: Date = Date()) -> Bool {
        guard let until = reopenSuppressedUntil else { return false }
        reopenSuppressedUntil = nil
        return now <= until
    }

    static func suppressNextReopen(now: Date = Date()) {
        reopenSuppressedUntil = now.addingTimeInterval(deadline)
    }

    static func live(window: NSWindow?) -> CallbackForegroundReturn {
        let log: (String) -> Void = { AppLogInfo($0) }
        return CallbackForegroundReturn(
            isActive: { NSApp.isActive },
            isFrontmost: {
                NSWorkspace.shared.frontmostApplication?.processIdentifier
                    == ProcessInfo.processInfo.processIdentifier
            },
            activate: { NSApp.activate(ignoringOtherApps: true) },
            activateThroughLaunchServices: { completion in
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                configuration.createsNewApplicationInstance = false
                configuration.addsToRecentItems = false
                configuration.promptsUserIfNeeded = false
                suppressNextReopen()
                NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL,
                                                   configuration: configuration) { _, error in
                    let code = (error as NSError?).map { "\($0.domain):\($0.code)" } ?? "none"
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            log("[auth] callback foreground launch_services done error=\(code) frontmost=\(NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier)")
                            completion()
                        }
                    }
                }
            },
            requestAttention: { _ = NSApp.requestUserAttention(.informationalRequest) },
            raiseWindow: { [weak window] in
                if let window, window.isVisible { window.makeKeyAndOrderFront(nil) }
            },
            schedule: { delay, block in
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    MainActor.assumeIsolated { block() }
                }
            },
            log: log
        )
    }
}
