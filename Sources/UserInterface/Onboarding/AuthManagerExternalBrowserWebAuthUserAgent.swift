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

/// Brings Phi to the front after a sign-in callback. Safari's "allow this website to open
/// Phi?" sheet takes the foreground back after it hands the URL over, and Phi may count as
/// active for a moment while the URL is delivered, so one activation guarded by
/// `NSApp.isActive` was lost (staging, package 1101). The first attempt activates
/// unconditionally; later ones, at fixed delays all within `deadline`, run only while Phi is
/// not the frontmost application, and stop once it is. Each attempt raises the window the
/// sign-in started from and logs one metadata-only line.
@MainActor
struct CallbackForegroundReturn {
    /// Seconds after the callback at which an attempt runs; the first is immediate.
    static let attemptDelays: [TimeInterval] = [0, 0.3, 1.0]
    /// No attempt steals the foreground later than this after the callback.
    static let deadline: TimeInterval = 2

    var isActive: () -> Bool
    var isFrontmost: () -> Bool
    var activate: () -> Void
    var raiseWindow: () -> Void
    var schedule: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    var log: (String) -> Void

    func run() { attempt(0) }

    private func attempt(_ index: Int) {
        let active = isActive()
        let frontmost = isFrontmost()
        if index > 0, frontmost { return }
        log("[auth] callback foreground attempt \(index + 1)/\(Self.attemptDelays.count) active=\(active) frontmost=\(frontmost)")
        activate()
        raiseWindow()
        let next = index + 1
        guard next < Self.attemptDelays.count, Self.attemptDelays[next] <= Self.deadline else { return }
        schedule(Self.attemptDelays[next] - Self.attemptDelays[index]) { attempt(next) }
    }

    static func live(window: NSWindow?) -> CallbackForegroundReturn {
        CallbackForegroundReturn(
            isActive: { NSApp.isActive },
            isFrontmost: {
                NSWorkspace.shared.frontmostApplication?.processIdentifier
                    == ProcessInfo.processInfo.processIdentifier
            },
            activate: { NSApp.activate(ignoringOtherApps: true) },
            raiseWindow: { [weak window] in
                if let window, window.isVisible { window.makeKeyAndOrderFront(nil) }
            },
            schedule: { delay, block in
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    MainActor.assumeIsolated { block() }
                }
            },
            log: { AppLogInfo($0) }
        )
    }
}
