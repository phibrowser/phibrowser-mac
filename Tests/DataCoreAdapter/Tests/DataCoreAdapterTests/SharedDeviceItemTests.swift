// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import Security
import XCTest
@testable import DataCoreAdapter

private enum KeyUnavailable: Error { case locked }

/// One generic-password table keyed by group, service and account, recording every call and
/// checking the attributes every query must carry.
final class FakeKeychain {
    var items: [String: Data] = [:]
    var calls: [String] = []
    var copyStatus: OSStatus?
    var updateStatus: OSStatus?
    var addStatus: OSStatus?
    let group: String
    init(group: String = SharedDeviceItemStore.accessGroup) { self.group = group }

    private func key(_ query: [String: Any]) -> String {
        XCTAssertEqual(query[kSecAttrAccessGroup as String] as? String, group, "every query names the sync group")
        XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, true, "data-protection Keychain")
        XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, false, "never synchronizable")
        XCTAssertEqual(query[kSecAttrService as String] as? String, "com.phibrowser.sync.shared-device", "service")
        XCTAssertEqual(query[kSecClass as String] as? String, kSecClassGenericPassword as String, "generic password")
        let account = query[kSecAttrAccount as String] as? String ?? ""
        XCTAssertTrue(account.hasPrefix("device-v1:"), "account is device-v1:<sub>")
        return "\(group)|\(account)"
    }

    private func checkAccessibility(_ attributes: [String: Any]) {
        XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String, "this-device-only class")
    }

    var keychain: SharedDeviceItemStore.Keychain {
        SharedDeviceItemStore.Keychain(
            copyMatching: { query in
                self.calls.append("copy")
                let k = self.key(query)
                if let status = self.copyStatus { return (status, nil) }
                guard let data = self.items[k] else { return (errSecItemNotFound, nil) }
                return (errSecSuccess, data)
            },
            update: { query, attributes in
                self.calls.append("update")
                let k = self.key(query)
                self.checkAccessibility(attributes)
                if let status = self.updateStatus { return status }
                guard self.items[k] != nil else { return errSecItemNotFound }
                self.items[k] = attributes[kSecValueData as String] as? Data
                return errSecSuccess
            },
            add: { attributes in
                self.calls.append("add")
                let k = self.key(attributes)
                self.checkAccessibility(attributes)
                if let status = self.addStatus { return status }
                guard self.items[k] == nil else { return errSecDuplicateItem }
                self.items[k] = attributes[kSecValueData as String] as? Data
                return errSecSuccess
            },
            delete: { query in
                self.calls.append("delete")
                return self.items.removeValue(forKey: self.key(query)) == nil ? errSecItemNotFound : errSecSuccess
            })
    }
}

/// The shared device item (docs/sync.md, "Shared device item") against a fake
/// Keychain: the stored value, the epoch rule, write-skips-when-equal,
/// update-not-delete-then-add and failure isolation. The cases are those of
/// the harness that tested the item over the legacy sync layer. Nothing here
/// touches the user's Keychain, the network or an account.
@MainActor
final class SharedDeviceItemTests: XCTestCase {
    @MainActor
    final class Harness {
        let fake = FakeKeychain()
        var posted: [String] = []
        var logs: [String] = []
        var keyId = "kid-1"
        var keyReads = 0
        var raw = Data((0..<32).map { UInt8($0) })
        var keyFails = false
        var keyMissing = false
        var setup: SharedDeviceSetup? = SharedDeviceSetup(enrolled: true, completion: .confirmed)
        var reconfig = false
        var epochData: Data?
        var epochWriteFails = false
        var current = true
        var nowMs: Int64 = 1_764_576_000_000
        let store: SharedDeviceItemStore
        private(set) var publisher: SharedDeviceItemPublisher!
        private var log: SharedDeviceFailureLog!

        init() {
            var logSink: (String) -> Void = { _ in }
            let log = SharedDeviceFailureLog(sink: { logSink($0) })
            var postSink: (String) -> Void = { _ in }
            store = SharedDeviceItemStore(accountId: "sub-1", keychain: fake.keychain,
                                          postChange: { postSink($0) }, failureLog: log)
            logSink = { [unowned self] in self.logs.append($0) }
            postSink = { [unowned self] in self.posted.append($0) }
            self.log = log
            relaunch()
        }

        /// A new publisher over the same storage: what a relaunch keeps is what is on disk.
        func relaunch() {
            publisher = SharedDeviceItemPublisher(
                store: store,
                deviceKey: { [unowned self] in
                    self.keyReads += 1
                    if self.keyFails { throw KeyUnavailable.locked }
                    return self.keyMissing ? nil : SharedDeviceKey(id: self.keyId, raw: self.raw)
                },
                setup: { [unowned self] in
                    self.reconfig ? SharedDeviceSetup(enrolled: true, completion: .incomplete) : self.setup
                },
                readEpoch: { [unowned self] in self.epochData },
                writeEpoch: { [unowned self] in
                    if self.epochWriteFails { return false }
                    self.epochData = $0
                    return true
                },
                isCurrentAccount: { [unowned self] in self.current },
                now: { [unowned self] in Date(timeIntervalSince1970: Double(self.nowMs) / 1000) },
                failureLog: log)
        }

        var item: SharedDeviceItem? { try? store.read() }
        var storedEpoch: SharedDeviceEpochRecord? {
            epochData.flatMap { try? JSONDecoder().decode(SharedDeviceEpochRecord.self, from: $0) }
        }
        func expectItem(line: UInt = #line) throws -> SharedDeviceItem { try XCTUnwrap(item, "no item", line: line) }
    }

    func testTheItemsDescriptionsNeverCarryTheKey() {
        let raw = Data(repeating: 0xAB, count: 32)
        let item = SharedDeviceItem(v: 1, account: "sub", deviceKeyId: "kid", x25519PrivateKey: raw.base64EncodedString(),
                                    enrolled: true, setupComplete: true, epoch: 42)
        XCTAssertFalse(String(describing: item).contains(item.x25519PrivateKey))
        XCTAssertFalse(String(reflecting: item).contains(item.x25519PrivateKey))
    }

    func testTheEpochRule() throws {
        XCTAssertEqual(SharedDeviceEpoch.raised(from: nil, nowMs: 100), 100, "missing starts from now")
        XCTAssertEqual(SharedDeviceEpoch.raised(from: 100, nowMs: 50), 101, "a clock set back still raises")
        XCTAssertEqual(SharedDeviceEpoch.raised(from: 100, nowMs: 100), 101, "same millisecond still raises")
        XCTAssertEqual(SharedDeviceEpoch.raised(from: 100, nowMs: 900), 900, "raises to now")
        var seen: Set<Int64> = []
        var epoch: Int64?
        for now: Int64 in [500, 400, 400, 1_000, 10, 1_000] {
            let next = SharedDeviceEpoch.raised(from: epoch, nowMs: now)
            XCTAssertTrue(epoch.map { next > $0 } ?? true && seen.insert(next).inserted, "never repeats")
            epoch = next
        }
        func current(_ stored: SharedDeviceEpochRecord?, key: String = "kid", ready: Bool = true, owed: Bool = false,
                     now: Int64 = 5) -> SharedDeviceEpochRecord {
            SharedDeviceEpoch.current(stored: stored, deviceKeyID: key, ready: ready, raiseOwed: owed, nowMs: now)
        }
        let shown = SharedDeviceEpochRecord(epoch: 700, deviceKeyID: "kid", shownReady: true)
        let unshown = SharedDeviceEpochRecord(epoch: 700, deviceKeyID: "kid", shownReady: false)
        XCTAssertEqual(current(nil), SharedDeviceEpochRecord(epoch: 5, deviceKeyID: "kid", shownReady: true),
                       "missing record starts from now")
        XCTAssertEqual(current(nil, ready: false), SharedDeviceEpochRecord(epoch: 5, deviceKeyID: "kid", shownReady: false),
                       "and is not shown ready by an item that is not")
        XCTAssertEqual(current(shown, now: 9_999), shown, "same key, still ready: the epoch stays")
        XCTAssertEqual(current(unshown, ready: false, now: 9_999), unshown, "same key, still not ready: the epoch stays")
        XCTAssertEqual(current(unshown), shown, "the first ready item marks its epoch as shown, without raising it")
        XCTAssertEqual(current(shown, ready: false),
                       SharedDeviceEpochRecord(epoch: 701, deviceKeyID: "kid", shownReady: false),
                       "setup no longer complete under an epoch that was shown ready: raised")
        XCTAssertEqual(current(shown, key: "new"), SharedDeviceEpochRecord(epoch: 701, deviceKeyID: "new", shownReady: true),
                       "another key raises")
        XCTAssertEqual(current(unshown, owed: true), SharedDeviceEpochRecord(epoch: 701, deviceKeyID: "kid", shownReady: true))
        XCTAssertEqual(current(shown, owed: true).epoch, 701, "an owed raise is made")
        let future = try JSONDecoder().decode(SharedDeviceEpochRecord.self,
                                              from: Data(#"{"v":2,"epoch":800,"deviceKeyID":"kid"}"#.utf8))
        XCTAssertEqual(current(future).epoch, 801, "an unknown version is raised from, never reused or lowered")
        let noFlag = try JSONDecoder().decode(SharedDeviceEpochRecord.self,
                                              from: Data(#"{"v":1,"epoch":800,"deviceKeyID":"kid"}"#.utf8))
        XCTAssertTrue(noFlag.shownReady, "a record without the flag counts as shown")
        XCTAssertEqual(current(noFlag, ready: false).epoch, 801)
        XCTAssertEqual(SharedDeviceEpoch.defaultsKey, "sync.sharedDeviceEpoch", "the key of the earlier versions")
    }

    func testPublishing() throws {
        let h = Harness()
        h.publisher.publish()
        XCTAssertEqual(h.fake.calls, ["copy", "update", "add"], "first write: update, then add on not-found")
        XCTAssertEqual(h.posted, [SharedDeviceItemStore.changeNotification], "one change signal")
        XCTAssertEqual(h.storedEpoch, SharedDeviceEpochRecord(epoch: h.nowMs, deviceKeyID: "kid-1", shownReady: true),
                       "first run starts from now")
        let first = try h.expectItem()
        XCTAssertEqual(first, SharedDeviceItem(v: 1, account: "sub-1", deviceKeyId: "kid-1",
                                               x25519PrivateKey: h.raw.base64EncodedString(),
                                               enrolled: true, setupComplete: true, epoch: h.nowMs))

        // The stored JSON is exactly the contract's object.
        let stored = try XCTUnwrap(h.fake.items.values.first)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: stored) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["v", "account", "device_key_id", "x25519_private_key", "enrolled",
                                        "setup_complete", "epoch"])
        XCTAssertEqual(json["v"] as? Int, 1)
        XCTAssertEqual(json["account"] as? String, "sub-1")
        XCTAssertEqual(json["epoch"] as? Int64, h.nowMs)
        XCTAssertEqual(Data(base64Encoded: try XCTUnwrap(json["x25519_private_key"] as? String)), h.raw,
                       "standard base64 of the 32 raw bytes")

        // Equal value: no write, no signal, and a later clock does not move the epoch.
        h.fake.calls = []
        h.nowMs += 60_000
        h.publisher.publish()
        XCTAssertEqual(h.fake.calls, ["copy"], "an equal value is skipped")
        XCTAssertEqual(h.posted.count, 1)
        XCTAssertEqual(try h.expectItem().epoch, first.epoch, "epoch stable without a raise")

        // A change replaces the value in place: one update, never delete-then-add. Setup that is
        // no longer complete spends the epoch that was shown ready, even with the clock behind it.
        h.fake.calls = []
        h.reconfig = true
        h.nowMs = first.epoch - 5_000
        h.publisher.publish()
        XCTAssertEqual(h.fake.calls, ["copy", "update"], "update in place")
        XCTAssertEqual(h.posted.count, 2)
        let withdrawn = try h.expectItem()
        XCTAssertFalse(withdrawn.setupComplete, "set up again withdraws setup_complete")
        XCTAssertEqual(withdrawn.epoch, first.epoch + 1, "and raises")
        XCTAssertEqual(h.storedEpoch, SharedDeviceEpochRecord(epoch: first.epoch + 1, deviceKeyID: "kid-1", shownReady: false),
                       "the raised epoch is on disk, not yet shown ready")

        // Raise: above the old value even with the clock behind it, then mirrored.
        h.publisher.raiseEpoch()
        XCTAssertEqual(h.storedEpoch?.epoch, first.epoch + 2, "raise with the clock behind")
        h.publisher.publish()
        XCTAssertEqual(try h.expectItem().epoch, first.epoch + 2, "raised epoch mirrored")
        h.nowMs = first.epoch + 3_600_000
        h.publisher.raiseEpoch()
        XCTAssertEqual(h.storedEpoch?.epoch, h.nowMs, "raise to now")

        // A deleted item is written again with the same epoch.
        let beforeDelete = try XCTUnwrap(h.storedEpoch).epoch
        h.fake.items.removeAll()
        h.fake.calls = []
        h.nowMs += 1
        h.publisher.publish()
        XCTAssertEqual(h.fake.calls, ["copy", "update", "add"])
        XCTAssertEqual(try h.expectItem().epoch, beforeDelete, "a deleted item comes back with the same epoch")

        // A key that changed without a raise raises the epoch.
        h.keyId = "kid-2"
        h.reconfig = false
        h.publisher.publish()
        let rotated = try h.expectItem()
        XCTAssertTrue(rotated.deviceKeyId == "kid-2" && rotated.epoch > beforeDelete && rotated.setupComplete,
                      "key change raises")

        // The stored epoch went missing: start from now.
        h.epochData = nil
        h.nowMs += 10_000
        h.publisher.publish()
        XCTAssertEqual(try h.expectItem().epoch, h.nowMs, "missing epoch starts from now")
        XCTAssertGreaterThan(h.nowMs, rotated.epoch)

        // An unreadable item is replaced, not kept.
        for k in h.fake.items.keys { h.fake.items[k] = Data("not json".utf8) }
        h.fake.calls = []
        h.publisher.publish()
        XCTAssertEqual(h.fake.calls, ["copy", "update"], "unreadable value replaced in place")
        XCTAssertNotNil(h.item)
        XCTAssertEqual(h.logs, [], "nothing failed")
    }

    /// The epoch never comes back with `setup_complete` true after sync was set up again, whatever
    /// happens to the write that raises it.
    func testTheEpochAfterAFailedRaise() throws {
        // Set up again with the key kept, and the account defaults refusing every write meanwhile.
        let h = Harness()
        h.publisher.publish()
        let before = try h.expectItem()
        XCTAssertTrue(before.setupComplete, "ready before")
        h.epochWriteFails = true
        h.reconfig = true
        h.publisher.publish()
        let paused = try h.expectItem()
        XCTAssertFalse(paused.setupComplete, "not set up is written at once")
        XCTAssertEqual(paused.epoch, before.epoch, "under the saved epoch")
        h.publisher.raiseEpoch()
        // Setup completes while the raise is still not on disk: the ready state is held back.
        h.reconfig = false
        h.nowMs += 5_000
        h.publisher.publish()
        XCTAssertFalse(try h.expectItem().setupComplete, "no ready item before the raise is saved")
        // The defaults take writes again: the raise is made, and only then the ready state goes out.
        h.epochWriteFails = false
        h.publisher.publish()
        let after = try h.expectItem()
        XCTAssertTrue(after.setupComplete && after.epoch > before.epoch, "ready again under a new epoch")
        XCTAssertEqual(h.storedEpoch, SharedDeviceEpochRecord(epoch: after.epoch, deviceKeyID: "kid-1", shownReady: true))

        // No publish saw setup incomplete: the failed raise alone is remembered.
        let missed = Harness()
        missed.publisher.publish()
        let shown = try missed.expectItem().epoch
        missed.epochWriteFails = true
        missed.publisher.raiseEpoch()
        missed.epochWriteFails = false
        missed.publisher.publish()
        XCTAssertGreaterThan(try missed.expectItem().epoch, shown, "an owed raise is made before the next ready item")

        // A relaunch forgets what was owed in memory; the record says the epoch was shown ready, so
        // the first publish that finds setup incomplete raises it.
        let relaunched = Harness()
        relaunched.publisher.publish()
        let old = try relaunched.expectItem().epoch
        relaunched.epochWriteFails = true
        relaunched.reconfig = true
        relaunched.publisher.publish()
        relaunched.publisher.raiseEpoch()
        relaunched.epochWriteFails = false
        relaunched.relaunch()
        relaunched.publisher.publish()
        XCTAssertGreaterThan(try relaunched.expectItem().epoch, old, "raised after the relaunch")
        XCTAssertEqual(relaunched.storedEpoch?.shownReady, false)
        relaunched.reconfig = false
        relaunched.publisher.publish()
        let again = try relaunched.expectItem()
        XCTAssertTrue(again.setupComplete && again.epoch > old, "ready under the new epoch")
        for harness in [h, missed, relaunched] {
            XCTAssertFalse(harness.logs.contains { $0.contains(harness.raw.base64EncodedString()) }, "no key in logs")
        }
    }

    /// What nothing confirms yet keeps what this key's epoch was shown as, and
    /// never turns an item ready.
    func testAnUnconfirmedSetupKeepsWhatWasShownAndNeverMakesItReady() throws {
        let unconfirmed = SharedDeviceSetup(enrolled: true, completion: .unconfirmed)
        let h = Harness()
        h.publisher.publish()
        let ready = try h.expectItem()
        h.setup = unconfirmed
        h.relaunch()
        h.fake.calls = []
        h.publisher.publish()
        XCTAssertEqual(h.fake.calls, ["copy"], "a launch writes nothing")
        XCTAssertEqual(try h.expectItem(), ready)
        // An owed raise, another key and an epoch that was not shown ready: not ready.
        h.epochWriteFails = true
        h.publisher.raiseEpoch()
        h.epochWriteFails = false
        h.publisher.publish()
        XCTAssertFalse(try h.expectItem().setupComplete, "a raise is owed")
        h.publisher.publish()
        XCTAssertFalse(try h.expectItem().setupComplete, "the epoch was not shown ready")
        let moved = Harness()
        moved.publisher.publish()
        moved.setup = unconfirmed
        moved.keyId = "kid-2"
        moved.publisher.publish()
        XCTAssertFalse(try moved.expectItem().setupComplete, "another key")
        let first = Harness()
        first.setup = unconfirmed
        first.publisher.publish()
        XCTAssertFalse(try first.expectItem().setupComplete, "a first run")
        let silent = Harness()
        silent.setup = nil
        silent.publisher.publish()
        XCTAssertTrue(silent.fake.calls.isEmpty && silent.keyReads == 0 && silent.epochData == nil, "nothing to say")
    }

    /// The key is gone, or cannot be read while sync is not set up: an item
    /// that says "set up" is taken back in place, and none is made.
    func testAnItemWhoseKeyIsGoneIsWithdrawn() throws {
        for fails in [false, true] {
            let h = Harness()
            h.publisher.publish()
            let ready = try h.expectItem()
            h.keyFails = fails
            h.keyMissing = !fails
            h.setup = SharedDeviceSetup(enrolled: false, completion: .incomplete)
            h.fake.calls = []
            h.publisher.publish()
            let withdrawn = try h.expectItem()
            XCTAssertFalse(withdrawn.enrolled || withdrawn.setupComplete)
            XCTAssertEqual(withdrawn.epoch, h.storedEpoch?.epoch)
            XCTAssertGreaterThan(withdrawn.epoch, ready.epoch)
            XCTAssertEqual(withdrawn.deviceKeyId, ready.deviceKeyId)
            XCTAssertEqual(withdrawn.x25519PrivateKey, ready.x25519PrivateKey, "id and key still belong together")
            XCTAssertFalse(h.fake.calls.contains("delete"))
            h.fake.calls = []
            h.publisher.publish()
            XCTAssertEqual(h.fake.calls, ["copy"], "withdrawn once")
            let none = Harness()
            none.keyMissing = true
            none.publisher.publish()
            XCTAssertNil(none.item, "without a key no item is made")
            XCTAssertTrue(none.logs.isEmpty)
        }
    }

    func testFailuresStayInside() {
        // Not signed into the group (ad-hoc, open-source, unsigned Debug): -34018 on every call.
        let unsigned = Harness()
        unsigned.fake.copyStatus = errSecMissingEntitlement
        for _ in 0..<3 { unsigned.publisher.publish() }
        XCTAssertEqual(unsigned.fake.calls, ["copy", "copy", "copy"], "no write attempted after a failed read")
        XCTAssertTrue(unsigned.posted.isEmpty, "no signal")
        XCTAssertEqual(unsigned.logs.count, 1, "logged once")
        XCTAssertTrue(unsigned.logs.first?.contains("\(errSecMissingEntitlement)") ?? false)
        XCTAssertEqual(unsigned.store.write(SharedDeviceItem(v: 1, account: "sub-1", deviceKeyId: "kid-1",
                                                             x25519PrivateKey: unsigned.raw.base64EncodedString(),
                                                             enrolled: false, setupComplete: false, epoch: 1)),
                       .failed(errSecMissingEntitlement), "the store reports, never throws")

        // A locked Keychain refuses the write.
        let locked = Harness()
        locked.fake.updateStatus = errSecInteractionNotAllowed
        for _ in 0..<2 { locked.publisher.publish() }
        XCTAssertTrue(locked.posted.isEmpty)
        XCTAssertEqual(locked.logs.count, 1, "write failure logged once")
        XCTAssertFalse(locked.fake.calls.contains("delete"), "never deletes")

        // The device key cannot be read: nothing reaches the shared group.
        let noKey = Harness()
        noKey.keyFails = true
        noKey.publisher.publish()
        noKey.publisher.publish()
        noKey.publisher.raiseEpoch()
        XCTAssertTrue(noKey.fake.calls.isEmpty)
        XCTAssertEqual(noKey.logs.count, 1, "key failure logged once")
        XCTAssertNotNil(noKey.storedEpoch, "a raise still lands in Phi Browser's own storage")

        // The epoch cannot be saved: the item is not written under an epoch that is not on disk.
        let noEpoch = Harness()
        noEpoch.epochWriteFails = true
        noEpoch.publisher.publish()
        noEpoch.publisher.raiseEpoch()
        XCTAssertTrue(noEpoch.fake.calls.isEmpty)
        XCTAssertEqual(noEpoch.logs.count, 2, "epoch failures")

        // Signed out or another account: nothing is read or written.
        let other = Harness()
        other.current = false
        other.publisher.publish()
        XCTAssertTrue(other.fake.calls.isEmpty && other.epochData == nil && other.keyReads == 0, "not the current account")

        for h in [unsigned, locked, noKey, noEpoch] {
            XCTAssertFalse(h.logs.contains { $0.contains(h.raw.base64EncodedString()) }, "no key material in logs")
        }
    }

    func testDeletionAndTheContractsNames() {
        let h = Harness()
        h.publisher.publish()
        XCTAssertTrue(h.store.delete())
        XCTAssertNil(h.item)
        XCTAssertEqual(h.posted.count, 2, "delete removes and signals")
        XCTAssertTrue(h.store.delete())
        XCTAssertEqual(h.posted.count, 2, "deleting nothing succeeds silently")
        XCTAssertEqual(SharedDeviceItemStore.itemAccount(forAccountId: "abc"), "device-v1:abc")
        XCTAssertEqual(SharedDeviceItemStore.releaseAccessGroup, "87DQ3HMK5G.com.phibrowser.sync")
        XCTAssertEqual(SharedDeviceItemStore.canaryAccessGroup, "87DQ3HMK5G.com.phibrowser.canary.sync")
        XCTAssertEqual(SharedDeviceItemStore.releaseChangeNotification, "com.phibrowser.sync.shared-device.changed")
        XCTAssertEqual(SharedDeviceItemStore.canaryChangeNotification, "com.phibrowser.canary.sync.shared-device.changed")
        #if NIGHTLY_BUILD
        XCTAssertEqual(SharedDeviceItemStore.accessGroup, SharedDeviceItemStore.canaryAccessGroup)
        XCTAssertEqual(SharedDeviceItemStore.changeNotification, SharedDeviceItemStore.canaryChangeNotification)
        #else
        XCTAssertEqual(SharedDeviceItemStore.accessGroup, SharedDeviceItemStore.releaseAccessGroup)
        XCTAssertEqual(SharedDeviceItemStore.changeNotification, SharedDeviceItemStore.releaseChangeNotification)
        #endif
    }

    /// A signal without a write: the item is untouched, the Keychain not even read, and only the
    /// signed-in account signals.
    func testASignalWithoutAWrite() throws {
        let h = Harness()
        h.publisher.publish()
        let before = try h.expectItem()
        let calls = h.fake.calls
        h.publisher.signalChange()
        XCTAssertEqual(h.posted, [SharedDeviceItemStore.changeNotification, SharedDeviceItemStore.changeNotification])
        XCTAssertEqual(h.fake.calls, calls, "nothing read or written for the signal")
        XCTAssertEqual(h.item, before)
        h.current = false
        h.publisher.signalChange()
        XCTAssertEqual(h.posted.count, 2, "no signal for an account that is not the signed-in one")
    }
}
