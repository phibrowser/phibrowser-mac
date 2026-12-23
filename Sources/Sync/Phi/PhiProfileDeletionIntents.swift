// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// The durable record of local Profile deletions whose tombstone has not committed yet
/// (docs/sync.md, "Profile deletion and rename"): account profile uuid -> local profile id.
///
/// Written before the Chromium deletion starts, so losing the mapping, the process or the Space
/// table cannot lose the deletion. The main actor only adds entries (and removes one again when
/// the Chromium deletion fails); the engine removes an entry, through `PhiProfileLocalAccess`,
/// once the tombstone has committed or the deletion turned out not to need one.
protocol PhiProfileDeletionIntentStore: AnyObject {
    func load() -> [String: String]
    /// False when persistence failed; the previous value is still what `load` returns.
    @discardableResult func save(_ intents: [String: String]) -> Bool
}

/// The journal in the account plist, next to `sync.phiSpaces` and `sync.profileGlobalUuids`.
final class AccountProfileDeletionIntentStore: PhiProfileDeletionIntentStore {
    static let defaultsKey = "sync.profileDeletionIntents"
    private let defaults: AccountUserDefaults

    init(defaults: AccountUserDefaults) { self.defaults = defaults }

    func load() -> [String: String] {
        defaults.codableValue(forKey: Self.defaultsKey) ?? [:]
    }

    @discardableResult
    func save(_ intents: [String: String]) -> Bool {
        defaults.set(intents, forCodableKey: Self.defaultsKey)
    }
}

/// The values of the deletion journal. A deleted Profile's entry holds its local profile id. A
/// Profile that left the account but stays on this Mac as an agent profile (PHI-2627) holds
/// `detachedValue(localProfileId:)`: its tombstone is owed like a deletion's, but the local Profile
/// still exists by design, so it must neither read as "the deletion never happened" nor have its
/// local rows removed. A build that predates the marker reads it as the id of a Profile that does
/// not exist, which publishes the same tombstone and removes nothing.
enum PhiProfileDeletionIntent {
    static let detachedPrefix = "detached:"

    static func detachedValue(localProfileId: String) -> String {
        detachedPrefix + localProfileId
    }

    static func isDetached(_ value: String) -> Bool {
        value.hasPrefix(detachedPrefix)
    }

    /// The local profile id an entry names, for either kind of entry.
    static func localProfileId(of value: String) -> String {
        isDetached(value) ? String(value.dropFirst(detachedPrefix.count)) : value
    }
}

enum PhiProfileDeletionError: Error {
    /// The deletion intent could not be persisted; nothing was deleted.
    case intentNotSaved
}
