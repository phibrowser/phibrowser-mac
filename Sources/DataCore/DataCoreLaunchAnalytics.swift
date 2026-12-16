// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore

/// The sync field of the launch-time `user_defaults_snapshot` on the data
/// core's branch (docs/phi-data-core.md, "The launch snapshot"). The snapshot
/// is taken before any account is mounted, so the app mirrors what the core
/// said about the last mount into the defaults and the snapshot reads that
/// mirror, as the legacy key layer's mirror did (`SyncLaunchAnalytics`).
/// Telemetry only: nothing else reads the key.
///
/// The core's status gives whether this Mac's store is paired with the
/// account (its unlock starts, or it reports that this Mac is not or no longer
/// part of the account's sync); it gives no device or Profile counts, so the
/// snapshot no longer sends them. The legacy key layer's cached values are
/// removed at the first mirror and never read.
enum DataCoreLaunchAnalytics {
    static let pairedDefaultsKey = "metrics.sync.core.paired"
    /// The legacy key layer's launch caches (`SyncLaunchAnalytics`), which no
    /// code of this branch writes any more.
    static let legacyDefaultsKeys = ["metrics.sync.enabled", "metrics.sync.activeDeviceCount",
                                     "metrics.sync.accountProfileUuids", "metrics.sync.profileDefaultFlags"]

    /// What a sync state says about the store being paired: the unlock runs
    /// only for a paired store; `needsJoin` and `stopped` say that this Mac is
    /// not or no longer part of the account's sync; `notStarted` says nothing.
    static func paired(_ state: DataCoreSyncState) -> Bool? {
        switch state {
        case .unlocking, .resolving, .ready, .waiting, .notSignedIn, .deviceKeyMissing, .deviceKeyUnavailable: true
        case .needsJoin, .stopped: false
        case .notStarted: nil
        }
    }

    /// What the answer to an unlock says about the store being paired.
    static func paired(_ start: Phi_Host_V1_SyncUnlockStart) -> Bool? {
        switch start {
        case .started: true
        case .notEnrolled: false
        case .unspecified, .UNRECOGNIZED(_): nil
        }
    }

    /// The mirror of the current mount, and the legacy caches gone.
    static func record(paired: Bool, defaults: UserDefaults = .standard) {
        for key in legacyDefaultsKeys where defaults.object(forKey: key) != nil {
            defaults.removeObject(forKey: key)
        }
        guard defaults.object(forKey: pairedDefaultsKey) as? Bool != paired else { return }
        defaults.set(paired, forKey: pairedDefaultsKey)
    }

    /// Sign-out or an account switch: nothing mirrored describes the next
    /// account until its mount says so.
    static func reset(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: pairedDefaultsKey)
        for key in legacyDefaultsKeys { defaults.removeObject(forKey: key) }
    }

    /// `sync_enabled`, always: whether the last mount's store was paired; false
    /// when no mount said so.
    static func snapshotProperties(defaults: UserDefaults = .standard) -> [String: Any] {
        ["sync_enabled": defaults.object(forKey: pairedDefaultsKey) as? Bool ?? false]
    }
}
