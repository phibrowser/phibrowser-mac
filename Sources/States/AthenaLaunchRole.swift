// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// Native startup verifies the signed parent, profile and inherited port
/// before entering a guest. This role determines the admitted process's
/// runtime behavior. Only the first switch can select a different role.
enum AthenaLaunchRole: Equatable {
    case browser
    case backgroundBrowser
    case document(multiPage: Bool)
    case temporarySpace
    case backgroundFixture
    case liveCheck

    init(arguments: [String]) {
        switch arguments.dropFirst().first {
        case "--athena-page-guest":
            self = .document(multiPage: arguments.dropFirst(3).contains("--athena-multi-page"))
        case "--athena-temporary-space":
            self = .temporarySpace
        case "--athena-background":
            #if ATHENA_LIVE_QA
            if arguments.count == 3, arguments[2].hasPrefix("--user-data-dir=/") {
                self = .backgroundFixture
                return
            }
            #endif
            self = .backgroundBrowser
        #if ATHENA_LIVE_QA
        case "--athena-live-check":
            self = .liveCheck
        #endif
        default:
            self = .browser
        }
    }

    var isDocument: Bool {
        if case .document = self { return true }
        return false
    }

    // A background daily browser still owns its account and normal profile.
    var isDisposable: Bool { self != .browser && self != .backgroundBrowser }

    // The live fixture starts with a visible tab for the handoff exercise.
    var startsHidden: Bool { self != .browser && self != .liveCheck }

    // A temporary Space requires explicit handback. Documents stay hidden.
    var promotesOnReopen: Bool { self == .backgroundBrowser || self == .backgroundFixture }

    // An external open can arrive without a Dock reopen. The disposable
    // browser never takes over the daily browser's URL or file association.
    func promotesForExternalOpen(_ urls: [URL]) -> Bool {
        self == .backgroundBrowser && urls.contains { url in
            url.isFileURL || ["http", "https"].contains(url.scheme?.lowercased() ?? "")
        }
    }

    // --user-data-dir redirects account files, but not the app preferences
    // domain shared by every launch of the same signed bundle.
    func dailyBrowserDefaults(_ defaults: UserDefaults = .standard) -> UserDefaults? {
        isDisposable ? nil : defaults
    }

    func disableWindowRestoration(in defaults: UserDefaults = .standard) {
        let key = "NSQuitAlwaysKeepsWindows"
        if isDisposable {
            var domain = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
            domain[key] = false
            defaults.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
        } else {
            defaults.set(false, forKey: key)
        }
    }

    var requiresParentOrDriver: Bool { self == .temporarySpace || self == .backgroundFixture }
}
