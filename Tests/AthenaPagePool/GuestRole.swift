// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license.

import Foundation

@main
enum GuestRole {
    static func main() {
        let profile = "--user-data-dir=/unused"
        let page = "--athena-page-guest"
        let background = "--athena-background"
        let multi = "--athena-multi-page"
        let live = "--athena-live-check"
        func check(_ switches: [String], _ expected: AthenaLaunchRole, hidden: Bool = false,
                   disposable: Bool = false, reopen: Bool = false, parentOrDriver: Bool = false) {
            let role = AthenaLaunchRole(arguments: ["Phi"] + switches)
            precondition(role == expected, "Unexpected launch role for \(switches)")
            precondition(role.startsHidden == hidden)
            precondition(role.isDisposable == disposable)
            precondition(role.promotesOnReopen == reopen)
            precondition(role.requiresParentOrDriver == parentOrDriver)
            precondition(role.isDocument == (switches.first == page))
        }
        check([], .browser)
        check(["--no-first-run", page, profile, multi], .browser)
        check([page, profile], .document(multiPage: false), hidden: true, disposable: true)
        check([page, profile, multi], .document(multiPage: true), hidden: true, disposable: true)
        check(["--athena-temporary-space", profile, multi], .temporarySpace, hidden: true,
              disposable: true, parentOrDriver: true)
        check([background], .backgroundBrowser, hidden: true, reopen: true)
        #if ATHENA_LIVE_QA
        check([background, profile], .backgroundFixture, hidden: true, disposable: true,
              reopen: true, parentOrDriver: true)
        check([live, profile], .liveCheck, disposable: true)
        #else
        check([background, profile], .backgroundBrowser, hidden: true, reopen: true)
        check([live, profile], .browser)
        #endif

        // Disposable sessions must not write the daily browser's guest choice.
        let suite = "PhiGuestRoleTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = ApplicationState(defaults: defaults, supportsAuthentication: false)
        state.resolveInitialAccess(isAuthenticationBlocked: false, hasRecoverableLoginSession: true,
                                   isAuthenticated: true)
        precondition(state.isGuest)
        let expectedChoice: Bool? = ApplicationState.launchRole.isDisposable ? nil : true
        precondition(defaults.object(forKey: "guestModeEnabled") as? Bool == expectedChoice)
    }
}
