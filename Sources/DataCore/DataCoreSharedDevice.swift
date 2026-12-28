// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import CryptoKit
import Foundation
import PhiDataCore

/// What the data core said about the sync setup of one account's current
/// mount, and what the shared device item says for it (docs/sync.md, "Shared
/// device item"). Pure.
struct DataCoreSharedDeviceState: Equatable {
    /// Whether the store holds an enrollment that the core unlocks: the answer
    /// to `UnlockSync`, and every status of an unlock that runs. Nil until the
    /// core said so in this mount.
    private var enrolled: Bool?
    private var status: DataCoreSyncState = .notStarted
    /// The core's report asks for a new setup: the account was reset, the
    /// device was removed, or a cleanup waits or ended without a new setup.
    private var setupRequired = false
    /// The core handed the app a step of a journaled removal, reset or
    /// reconfiguration, and no unlock ran since.
    private var cleanupRuns = false
    /// The account's store cannot be used, so nothing can be told.
    private var storeUnavailable = false

    init() {}

    /// Nil while nothing can be said yet: before the core's first word in a
    /// mount, and after the mount closed. The item then keeps what it says;
    /// "not set up" at every launch would spend an epoch each time, and a
    /// reader drops its sync state on a new epoch.
    var setup: SharedDeviceSetup? {
        if storeUnavailable { return SharedDeviceSetup(enrolled: false, completion: .incomplete) }
        guard enrolled != nil || setupRequired || cleanupRuns else { return nil }
        let holds = switch status {
        // The enrollment ended or the key is gone.
        case .needsJoin, .stopped, .deviceKeyMissing: false
        case .notStarted, .unlocking, .resolving, .ready, .waiting, .notSignedIn, .deviceKeyUnavailable:
            enrolled ?? false
        }
        let completion: SharedDeviceSetup.Completion = if !holds || setupRequired || cleanupRuns {
            .incomplete
        } else if status == .ready {
            .confirmed
        } else {
            .unconfirmed
        }
        return SharedDeviceSetup(enrolled: holds, completion: completion)
    }

    mutating func take(_ start: Phi_Host_V1_SyncUnlockStart) {
        switch start {
        case .started: enrolled = true
        case .notEnrolled: enrolled = false
        case .unspecified, .UNRECOGNIZED(_): return
        }
        storeUnavailable = false
    }

    mutating func take(_ next: DataCoreSyncState) {
        switch next {
        case .notStarted:
            return
        case .unlocking, .resolving, .ready, .waiting, .notSignedIn, .deviceKeyUnavailable:
            // The core unlocks only an enrollment that stands: a cleanup that
            // began before was refused, or ended and a new setup followed.
            enrolled = true
            cleanupRuns = false
        case .needsJoin, .stopped, .deviceKeyMissing:
            break
        }
        status = next
        storeUnavailable = false
    }

    mutating func take(_ report: Phi_Host_V1_SyncReport) { setupRequired = report.setupRequired }

    mutating func cleanupBegan() { cleanupRuns = true }

    /// A cleanup that ended took the enrollment with it. A refused one is
    /// followed by a status of the unlock that goes on; one that waits stays.
    mutating func take(_ cleanup: Phi_Host_V1_SyncCleanupOutcome) {
        switch cleanup {
        case .deviceRemoved, .accountSyncDataDeleted, .reconfigured:
            enrolled = false
            cleanupRuns = false
        case .lastActiveDevice, .notLastDevice, .deviceNotFound, .operationConflict, .notRegistered, .notSignedIn,
             .pending, .otherPending, .busy, .unspecified, .UNRECOGNIZED(_):
            break
        }
    }

    mutating func storeCannotBeUsed() { storeUnavailable = true }
}

/// Keeps the shared device item of one account's store in step with the data
/// core: it turns the core's answers, statuses and reports and the cleanup
/// steps into `DataCoreSharedDeviceState` and publishes after each. The
/// account's core owns one (`AccountDataCore.sharedDevice`); a store that
/// never syncs (the guest's, the open-source build's) has none.
@MainActor
final class DataCoreSharedDevice {
    private let store: SharedDeviceItemStore
    private var publisher: SharedDeviceItemPublisher!
    private(set) var state = DataCoreSharedDeviceState()
    private var retired = false

    /// `keys` is read without creating a key; `epoch` is the account defaults
    /// under `SharedDeviceEpoch.defaultsKey`.
    init(store: SharedDeviceItemStore, keys: DataCoreDeviceKeySource,
         readEpoch: @escaping () -> Data?, writeEpoch: @escaping (Data) -> Bool,
         isCurrentAccount: @escaping () -> Bool, now: @escaping () -> Date = Date.init,
         failureLog: SharedDeviceFailureLog) {
        self.store = store
        publisher = SharedDeviceItemPublisher(
            store: store,
            deviceKey: {
                try keys.deviceKey(create: false).map {
                    SharedDeviceKey(id: DataCoreDeviceKey.id(of: $0.publicKey), raw: $0.rawRepresentation)
                }
            },
            setup: { [weak self] in
                guard let self, !self.retired else { return nil }
                return self.state.setup
            },
            readEpoch: readEpoch, writeEpoch: writeEpoch, isCurrentAccount: isCurrentAccount, now: now,
            failureLog: failureLog)
    }

    /// The core's answer to `UnlockSync`: at each mount and after a setup.
    func take(_ start: Phi_Host_V1_SyncUnlockStart) {
        state.take(start)
        publisher.publish()
    }

    /// A status of the unlock.
    func take(_ status: DataCoreSyncState) {
        state.take(status)
        publisher.publish()
    }

    /// A report comes with every round; only a change of what the item says
    /// is worth a look at the Keychain.
    func take(_ report: Phi_Host_V1_SyncReport) {
        let before = state.setup
        state.take(report)
        if state.setup != before { publisher.publish() }
    }

    /// A step of a cleanup, before the app does it or before the core hears
    /// of it (`DataCoreCleanupStep`): the item stops saying "set up" before a
    /// request goes out, and the raised epoch is on disk before the cleanup
    /// goes on.
    func take(_ step: DataCoreCleanupStep) {
        state.cleanupBegan()
        switch step {
        case .begins: break
        case .retiresEnrollment, .keyReplaced: publisher.raiseEpoch()
        }
        publisher.publish()
    }

    /// The removal, reset or reconfiguration that the user confirmed answered.
    func take(_ cleanup: Phi_Host_V1_SyncCleanupOutcome) {
        state.take(cleanup)
        publisher.publish()
    }

    /// The account's store was refused, did not mount or was not imported.
    func storeCannotBeUsed() {
        state.storeCannotBeUsed()
        publisher.publish()
    }

    /// The mount closed: nothing is said until the next one speaks. The item
    /// stays, as at a sign-out.
    func mountEnded() { state = DataCoreSharedDeviceState() }

    /// The account deletion: the item goes, and nothing writes it again.
    func retire() {
        retired = true
        store.delete()
    }
}
