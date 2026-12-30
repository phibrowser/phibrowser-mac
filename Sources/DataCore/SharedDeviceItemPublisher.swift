// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// Phi Browser's own truth for the item's epoch, in the account defaults under
/// `SharedDeviceEpoch.defaultsKey`: the key and the form that the versions before the data core
/// wrote, so the epoch goes on across the import of their data and never returns to an earlier
/// value. It is missing only on a first run.
struct SharedDeviceEpochRecord: Codable, Equatable {
    static let currentVersion = 1
    let v: Int
    let epoch: Int64
    /// The device key the epoch was last confirmed under. Finding another key means it changed
    /// without this build raising the epoch (an older build removed or reset this Mac, or the
    /// item was restored from elsewhere), so the next publish raises it.
    let deviceKeyID: String
    /// True once this epoch went out in an item with `setup_complete` true: an app may hold sync
    /// state under it. Such an epoch is spent the moment setup stops being complete, so the next
    /// publish that finds setup incomplete raises it. A raise that comes this way does not depend
    /// on one write at the moment of the reset: it is made again at every publish until it is on
    /// disk. A record without the field counts as shown.
    let shownReady: Bool

    init(epoch: Int64, deviceKeyID: String, shownReady: Bool) {
        self.v = Self.currentVersion
        self.epoch = epoch
        self.deviceKeyID = deviceKeyID
        self.shownReady = shownReady
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        v = try container.decode(Int.self, forKey: .v)
        epoch = try container.decode(Int64.self, forKey: .epoch)
        deviceKeyID = try container.decode(String.self, forKey: .deviceKeyID)
        shownReady = try container.decodeIfPresent(Bool.self, forKey: .shownReady) ?? true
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

    /// The record a publish mirrors, for an item whose `setup_complete` is `ready`. The epoch is
    /// raised when the key is not the one it was confirmed under, when a raise is owed
    /// (`raiseOwed`: one that could not be saved earlier), and when setup is not complete under an
    /// epoch that was shown ready. A ready item marks its epoch as shown.
    static func current(stored: SharedDeviceEpochRecord?, deviceKeyID: String, ready: Bool, raiseOwed: Bool,
                        nowMs: Int64) -> SharedDeviceEpochRecord {
        guard let stored else { return SharedDeviceEpochRecord(epoch: nowMs, deviceKeyID: deviceKeyID, shownReady: ready) }
        let sameKey = stored.v == SharedDeviceEpochRecord.currentVersion && stored.deviceKeyID == deviceKeyID
        if !sameKey || raiseOwed || (stored.shownReady && !ready) {
            return SharedDeviceEpochRecord(epoch: raised(from: stored.epoch, nowMs: nowMs), deviceKeyID: deviceKeyID,
                                           shownReady: ready)
        }
        if ready && !stored.shownReady {
            return SharedDeviceEpochRecord(epoch: stored.epoch, deviceKeyID: deviceKeyID, shownReady: true)
        }
        return stored
    }
}

/// What Phi Browser can say about its sync setup for the shared device item
/// (`DataCoreSharedDeviceState`).
struct SharedDeviceSetup: Equatable {
    enum Completion: Equatable {
        /// Sync is set up and valid for this device's key now.
        case confirmed
        /// Nothing says that sync has to be set up again, and nothing confirms the key yet (a
        /// launch before the unlock ended, no connection). An epoch that was shown ready under
        /// this key stays ready; any other is not shown ready.
        case unconfirmed
        /// Sync is not set up, has to be set up again, or cannot be told to be set up.
        case incomplete
    }

    var enrolled: Bool
    var completion: Completion
}

/// The device key as the item names it: its id and the 32 raw bytes, from one read of the key
/// storage, so that they belong together.
struct SharedDeviceKey {
    let id: String
    let raw: Data
}

/// Writes the shared device item for one account from that account's own state, and keeps the
/// epoch. `DataCoreSharedDevice` owns it and decides when. Nothing it does throws or reports back:
/// sync never waits on, branches on or fails because of the shared item, and every failure ends in
/// `SharedDeviceFailureLog`.
@MainActor
final class SharedDeviceItemPublisher {
    private let store: SharedDeviceItemStore
    /// The active device key; nil when the storage was read and holds none. It creates none.
    private let deviceKey: () throws -> SharedDeviceKey?
    /// Nil while nothing can be said yet: then nothing is written.
    private let setup: () -> SharedDeviceSetup?
    private let readEpoch: () -> Data?
    private let writeEpoch: (Data) -> Bool
    private let isCurrentAccount: () -> Bool
    private let now: () -> Date
    private let failureLog: SharedDeviceFailureLog
    /// A raise that could not be saved. Until one is, no item goes out with `setup_complete` true:
    /// the epoch on disk may be one that an app still holds sync state under.
    private var raiseOwed = false

    init(store: SharedDeviceItemStore,
         deviceKey: @escaping () throws -> SharedDeviceKey?,
         setup: @escaping () -> SharedDeviceSetup?,
         readEpoch: @escaping () -> Data?,
         writeEpoch: @escaping (Data) -> Bool,
         isCurrentAccount: @escaping () -> Bool,
         now: @escaping () -> Date = Date.init,
         failureLog: SharedDeviceFailureLog) {
        self.store = store
        self.deviceKey = deviceKey
        self.setup = setup
        self.readEpoch = readEpoch
        self.writeEpoch = writeEpoch
        self.isCurrentAccount = isCurrentAccount
        self.now = now
        self.failureLog = failureLog
    }

    /// Writes the item from the current state. Cheap when nothing changed: the store skips an
    /// equal value, so callers publish after every change without tracking what changed. Only for
    /// the signed-in account, so a late trigger for a signed-out or deleted account cannot bring
    /// an item back.
    func publish() {
        guard isCurrentAccount(), let setup = setup() else { return }
        let key: SharedDeviceKey
        do {
            guard let read = try deviceKey() else {
                withdraw()
                return
            }
            key = read
        } catch {
            failureLog.note("device-key", "this device's key could not be read; not written")
            if setup.completion == .incomplete { withdraw() }
            return
        }
        let ready = switch setup.completion {
        case .confirmed: true
        case .unconfirmed: shownReady(under: key.id)
        case .incomplete: false
        }
        guard let epoch = confirmedEpoch(deviceKeyID: key.id, ready: ready) else { return }
        store.write(SharedDeviceItem(v: SharedDeviceItem.currentVersion, account: store.accountId,
                                     deviceKeyId: key.id, x25519PrivateKey: key.raw.base64EncodedString(),
                                     enrolled: setup.enrolled, setupComplete: ready, epoch: epoch))
    }

    /// The key that the item holds is gone, or cannot be read while sync is not set up: an item
    /// that still says otherwise is withdrawn in place, with the key it already holds and a raised
    /// epoch, because no other item can be written. The one use of the item's own value, and only
    /// to take something back; without an item nothing is written.
    private func withdraw() {
        let item: SharedDeviceItem
        do {
            guard let held = try store.read(), held.enrolled || held.setupComplete else { return }
            item = held
        } catch {
            failureLog.note("withdraw", "the item could not be read; not withdrawn")
            return
        }
        let keyID = storedEpoch()?.deviceKeyID ?? item.deviceKeyId
        guard let epoch = confirmedEpoch(deviceKeyID: keyID, ready: false) else { return }
        store.write(SharedDeviceItem(v: SharedDeviceItem.currentVersion, account: store.accountId,
                                     deviceKeyId: item.deviceKeyId, x25519PrivateKey: item.x25519PrivateKey,
                                     enrolled: false, setupComplete: false, epoch: epoch))
    }

    /// Whether the epoch on disk went out ready under this key and no raise is owed.
    private func shownReady(under deviceKeyID: String) -> Bool {
        guard !raiseOwed, let stored = storedEpoch() else { return false }
        return stored.shownReady && stored.deviceKeyID == deviceKeyID
            && stored.v == SharedDeviceEpochRecord.currentVersion
    }

    /// Tells the item's readers to look again although the item is unchanged: this device's
    /// envelope was named on the key service (docs/sync.md, "Account key state"), and Athena
    /// fetches its key at the signal instead of at its next periodic retry. Only for the
    /// signed-in account; nothing is written and nothing is reported back. No caller yet: the
    /// data core names the envelope by itself and has no event that tells the app
    /// (docs/sync.md, "Shared device item").
    func signalChange() {
        guard isCurrentAccount() else { return }
        store.signalChange()
    }

    /// Raises the epoch in Phi Browser's own storage, for the operations after which local sync
    /// state is no longer valid (remove this Mac, reset sync, set up sync again). Synchronous, so
    /// the raise is on disk before the operation goes on; the item follows at the next publish.
    /// A raise that cannot be saved is owed: `publish()` makes it again, and writes no item with
    /// `setup_complete` true before it is on disk.
    func raiseEpoch() {
        let stored = storedEpoch()
        let keyID = (try? deviceKey())?.id ?? stored?.deviceKeyID ?? ""
        let raised = SharedDeviceEpochRecord(
            epoch: SharedDeviceEpoch.raised(from: stored?.epoch, nowMs: SharedDeviceEpoch.milliseconds(now())),
            deviceKeyID: keyID, shownReady: false)
        raiseOwed = !persist(raised)
        if raiseOwed {
            failureLog.note("epoch-raise", "the raised epoch could not be saved; it is raised again before sync counts as set up")
        }
    }

    /// The epoch to publish under `deviceKeyID`, saved first when the record changes. A ready
    /// item (`setup_complete` true) gets an epoch only when its record is on disk: nil otherwise,
    /// and nothing is written. An item that is not ready is written all the same, under the epoch
    /// on disk, because another app has to see that setup is no longer complete; the raise it
    /// could not save stays owed.
    private func confirmedEpoch(deviceKeyID: String, ready: Bool) -> Int64? {
        let stored = storedEpoch()
        let current = SharedDeviceEpoch.current(stored: stored, deviceKeyID: deviceKeyID, ready: ready,
                                                raiseOwed: raiseOwed, nowMs: SharedDeviceEpoch.milliseconds(now()))
        if current == stored { return current.epoch }
        if persist(current) {
            if current.epoch != stored?.epoch { raiseOwed = false }
            return current.epoch
        }
        if current.epoch != stored?.epoch, stored != nil { raiseOwed = true }
        guard !ready else {
            failureLog.note("epoch-save", "the epoch could not be saved; not written")
            return nil
        }
        failureLog.note("epoch-save", "the epoch could not be saved; written as not set up under the saved one")
        return stored?.epoch ?? current.epoch
    }

    private func storedEpoch() -> SharedDeviceEpochRecord? {
        readEpoch().flatMap { try? JSONDecoder().decode(SharedDeviceEpochRecord.self, from: $0) }
    }

    private func persist(_ record: SharedDeviceEpochRecord) -> Bool {
        guard let data = try? JSONEncoder().encode(record) else { return false }
        return writeEpoch(data)
    }
}
