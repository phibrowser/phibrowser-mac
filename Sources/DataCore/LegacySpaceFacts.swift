// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

// INTERIM (docs/phi-data-core.md, "The interim Space lookup"; open point 49 of
// the core's M5 plan). On the data core's integration branch the Spaces are the
// core's, while Bookmarks and Pins are still the legacy store's. The legacy
// bookmark and Pin code reads a few facts about Spaces; it gets them through
// this lookup instead of the legacy Space rows, and no legacy Space row is
// written. Everything here goes when Bookmarks and Pins move to the core. It
// is compiled in every build: the legacy store uses it when it has a source,
// and the open-source build gives it none, so it reads its Space rows as
// before.

/// One Space and the Profile that owns it.
struct LegacySpaceFact: Equatable, Hashable, Sendable {
    let spaceId: String
    let profileId: String
}

/// The Space facts of one account for the legacy bookmark and Pin code.
/// Read-only; any thread.
protocol LegacySpaceFacts: AnyObject, Sendable {
    /// Every Space of the account with its Profile, or nil while the Spaces
    /// are not loaded (before the core's first snapshot, after the mount
    /// closed). Each caller fails closed on nil (`LegacySpaceDecisions`).
    func spaceFacts() -> [LegacySpaceFact]?
}

/// What the legacy readers decide from the facts. Nil facts (not loaded)
/// always decide the closed way: no write into a Space that is not known, a
/// root kept protected, no Pin scope change.
enum LegacySpaceDecisions {
    /// `importTargetSpaceIsWritable`: the default Space always takes writes
    /// (its root is the Profile's); another Space only while it is known with
    /// that Profile. Not loaded: refused, as a deleted Space is today.
    static func importTargetIsWritable(_ facts: [LegacySpaceFact]?, profileId: String, spaceId: String,
                                       defaultSpaceId: String) -> Bool {
        if spaceId == defaultSpaceId { return true }
        return facts?.contains(LegacySpaceFact(spaceId: spaceId, profileId: profileId)) == true
    }

    /// `profileId(ofSpaceId:)`: the Profile of a known Space; nil for an
    /// unknown one and while not loaded, as for a Space without a row today.
    static func profileId(_ facts: [LegacySpaceFact]?, spaceId: String) -> String? {
        facts?.first { $0.spaceId == spaceId }?.profileId
    }

    /// Whether a top-level, non-Chromium folder tagged with a Space is that
    /// Space's bookmark root (`isBookmarkRoot`). A Space that only the core
    /// holds has no row to link its root, so its root is the folder that the
    /// legacy store makes for it: top-level, tagged with the Space and its
    /// Profile. Not loaded: every such folder counts as a root, so none can be
    /// moved or deleted until the Spaces are known.
    static func isSpaceRoot(_ facts: [LegacySpaceFact]?, spaceId: String?, profileId: String?,
                            isTopLevel: Bool, isFolder: Bool, isCreatedByChromium: Bool) -> Bool {
        guard isTopLevel, isFolder, !isCreatedByChromium,
              let spaceId, let profileId else { return false }
        guard let facts else { return true }
        return facts.contains(LegacySpaceFact(spaceId: spaceId, profileId: profileId))
    }

    /// The Space owners of Pins when the scope changes to the Space scope.
    /// Nil while not loaded: the change is refused and nothing is written.
    static func spaceScopeOwners(_ facts: [LegacySpaceFact]?) -> [LegacySpaceFact]? {
        facts
    }
}

/// The lookup's production source: a thread-safe copy of the read model's
/// Spaces. The main actor replaces it on every delivery of the strip; the
/// legacy store's executor reads it on its own thread without waiting for the
/// main actor, so nothing on the bounded wait's path gains a hop.
final class LegacySpaceFactsSnapshot: LegacySpaceFacts, @unchecked Sendable {
    private let lock = NSLock()
    private var facts: [LegacySpaceFact]?

    init(_ facts: [LegacySpaceFact]? = nil) {
        self.facts = facts
    }

    func spaceFacts() -> [LegacySpaceFact]? {
        lock.withLock { facts }
    }

    /// Replaces the facts; nil when the Spaces are not loaded.
    func replace(_ facts: [LegacySpaceFact]?) {
        lock.withLock { self.facts = facts }
    }

    /// Waits until the facts name `spaceId`, at most `timeout`: a caller that
    /// writes bookmarks or Pins into a Space that it just created waits for
    /// the core's Space to reach the facts, as the legacy creation's row was
    /// written before the caller's writes. Whether it came in time.
    func waitUntilKnown(_ spaceId: String, timeout: Duration = .seconds(5)) async -> Bool {
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: timeout)
        while true {
            if spaceFacts()?.contains(where: { $0.spaceId == spaceId }) == true { return true }
            guard clock.now < end else { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}
