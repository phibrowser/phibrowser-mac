// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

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

    var requiresParentOrDriver: Bool { self == .temporarySpace || self == .backgroundFixture }
}
