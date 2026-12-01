// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

extension SharedDeviceItem {
    /// The pure mapping from Phi Browser's own persisted state to the item (docs/sync.md, "Shared
    /// device item"). There is no persisted "registered" flag, so `enrolled` is the closest one:
    /// the completed enrollment record names this key (completion persists the identity verified
    /// after registration) and no registration for it is parked locally waiting to be sent.
    /// `setup_complete` is the same completed record, withdrawn while `marker.json` says sync has
    /// to be set up again (a `not_my_birthday`, a journaled reset, an unfinished cleanup).
    static func mirroring(accountId: String, deviceKeyId: String, rawPrivateKey: Data,
                          enrollment: SyncPairingRecord?, registrationParked: Bool,
                          requiresReconfiguration: Bool, epoch: Int64) -> SharedDeviceItem {
        let paired = SyncPairingEligibility.isPaired(record: enrollment, deviceKeyID: deviceKeyId)
        return SharedDeviceItem(v: currentVersion, account: accountId, deviceKeyId: deviceKeyId,
                                x25519PrivateKey: rawPrivateKey.base64EncodedString(),
                                enrolled: paired && !registrationParked,
                                setupComplete: paired && !requiresReconfiguration,
                                epoch: epoch)
    }
}

/// Phi Browser's own truth for the item's epoch, in the account defaults under
/// `SharedDeviceEpoch.defaultsKey`. A key of its own: `sync.pairingEnrollment` is rebuilt on
/// every write and would drop a field, and `marker.json` is deleted by the confirmed cleanup and
/// by an account switch. Builds that predate it never write the key, so it is missing only on a
/// first run.
struct SharedDeviceEpochRecord: Codable, Equatable {
    static let currentVersion = 1
    let v: Int
    let epoch: Int64
    /// The device key the epoch was last confirmed under. Finding another key means it changed
    /// without this build raising the epoch (an older build removed or reset this Mac, or the
    /// item was restored from elsewhere), so the next publish raises it.
    let deviceKeyID: String

    init(epoch: Int64, deviceKeyID: String) {
        self.v = Self.currentVersion
        self.epoch = epoch
        self.deviceKeyID = deviceKeyID
    }
}

/// The epoch rule. It must never return to a value it had for this account on this Mac, because
/// an app that stopped at that value would then miss every removal or reset in between.
enum SharedDeviceEpoch {
    static let defaultsKey = "sync.sharedDeviceEpoch"

    static func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded(.down)) }

    /// `max(old + 1, now)`: strictly above the old value even with a clock set back, and close to
    /// now so that losing the stored value (missing means "start from now") still lands above it.
    static func raised(from old: Int64?, nowMs: Int64) -> Int64 {
        guard let old else { return nowMs }
        return old == .max ? old : max(old + 1, nowMs)
    }

    /// The record a publish mirrors.
    static func current(stored: SharedDeviceEpochRecord?, deviceKeyID: String, nowMs: Int64) -> SharedDeviceEpochRecord {
        guard let stored else { return SharedDeviceEpochRecord(epoch: nowMs, deviceKeyID: deviceKeyID) }
        if stored.v == SharedDeviceEpochRecord.currentVersion, stored.deviceKeyID == deviceKeyID { return stored }
        return SharedDeviceEpochRecord(epoch: raised(from: stored.epoch, nowMs: nowMs), deviceKeyID: deviceKeyID)
    }
}

extension SharedDeviceFailureLog {
    /// One per process, so each kind of failure is logged once per launch.
    static let app = SharedDeviceFailureLog(sink: { AppLogWarn($0) })
}

/// Writes the shared device item for one account from that account's own state, and keeps the
/// epoch. Built by `PhiChromiumCoordinator` with the account's sync state. Nothing it does throws
/// or reports back: sync never waits on, branches on or fails because of the shared item, and
/// every failure ends in `SharedDeviceFailureLog`.
@MainActor
final class SharedDeviceItemPublisher {
    private let store: SharedDeviceItemStore
    private let deviceKeyId: () throws -> String
    private let privateKey: () throws -> Data
    private let enrollmentRecord: () -> Data?
    private let isRegistrationParked: (String) -> Bool
    private let requiresReconfiguration: () -> Bool
    private let readEpoch: () -> Data?
    private let writeEpoch: (Data) -> Bool
    private let isCurrentAccount: () -> Bool
    private let now: () -> Date
    private let failureLog: SharedDeviceFailureLog

    init(store: SharedDeviceItemStore,
         deviceKeyId: @escaping () throws -> String,
         privateKey: @escaping () throws -> Data,
         enrollmentRecord: @escaping () -> Data?,
         isRegistrationParked: @escaping (String) -> Bool,
         requiresReconfiguration: @escaping () -> Bool,
         readEpoch: @escaping () -> Data?,
         writeEpoch: @escaping (Data) -> Bool,
         isCurrentAccount: @escaping () -> Bool,
         now: @escaping () -> Date = Date.init,
         failureLog: SharedDeviceFailureLog = .app) {
        self.store = store
        self.deviceKeyId = deviceKeyId
        self.privateKey = privateKey
        self.enrollmentRecord = enrollmentRecord
        self.isRegistrationParked = isRegistrationParked
        self.requiresReconfiguration = requiresReconfiguration
        self.readEpoch = readEpoch
        self.writeEpoch = writeEpoch
        self.isCurrentAccount = isCurrentAccount
        self.now = now
        self.failureLog = failureLog
    }

    /// Writes the item from the current state. Cheap when nothing changed: the store skips an
    /// equal value, so callers publish after every change without tracking what changed. Only for
    /// the signed-in account, so a late trigger for a signed-out or deleted account cannot create
    /// a device key or bring an item back.
    func publish() {
        guard isCurrentAccount() else { return }
        let keyId: String
        let item: SharedDeviceItem
        do {
            // Read twice around the key: equal ids mean no rotation landed in between, so the
            // key belongs to that id (a rotated-away key never comes back).
            keyId = try deviceKeyId()
            let raw = try privateKey()
            guard try deviceKeyId() == keyId else {
                failureLog.note("key-moved", "device key changed while publishing; not written")
                return
            }
            guard let epoch = confirmedEpoch(deviceKeyID: keyId) else { return }
            let enrollment = enrollmentRecord().flatMap { try? JSONDecoder().decode(SyncPairingRecord.self, from: $0) }
            item = .mirroring(accountId: store.accountId, deviceKeyId: keyId, rawPrivateKey: raw,
                              enrollment: enrollment, registrationParked: isRegistrationParked(keyId),
                              requiresReconfiguration: requiresReconfiguration(), epoch: epoch)
        } catch {
            failureLog.note("device-key", "this device's key could not be read; not written")
            return
        }
        store.write(item)
    }

    /// Raises the epoch in Phi Browser's own storage, for the operations after which local sync
    /// state is no longer valid (remove this Mac, reset sync, set up sync again). Synchronous, so
    /// the raise is on disk before the operation goes on; the item follows at the next publish.
    func raiseEpoch() {
        let stored = storedEpoch()
        let keyID = (try? deviceKeyId()) ?? stored?.deviceKeyID ?? ""
        let raised = SharedDeviceEpochRecord(
            epoch: SharedDeviceEpoch.raised(from: stored?.epoch, nowMs: SharedDeviceEpoch.milliseconds(now())),
            deviceKeyID: keyID)
        if !persist(raised) {
            failureLog.note("epoch-raise", "the raised epoch could not be saved")
        }
    }

    /// The epoch to publish under `deviceKeyID`, saved first when it is new. Nil when it could
    /// not be saved: an epoch that is not on disk would be a different "now" at every publish.
    private func confirmedEpoch(deviceKeyID: String) -> Int64? {
        let stored = storedEpoch()
        let current = SharedDeviceEpoch.current(stored: stored, deviceKeyID: deviceKeyID,
                                                nowMs: SharedDeviceEpoch.milliseconds(now()))
        guard current == stored || persist(current) else {
            failureLog.note("epoch-save", "the epoch could not be saved; not written")
            return nil
        }
        return current.epoch
    }

    private func storedEpoch() -> SharedDeviceEpochRecord? {
        readEpoch().flatMap { try? JSONDecoder().decode(SharedDeviceEpochRecord.self, from: $0) }
    }

    private func persist(_ record: SharedDeviceEpochRecord) -> Bool {
        guard let data = try? JSONEncoder().encode(record) else { return false }
        return writeEpoch(data)
    }
}
