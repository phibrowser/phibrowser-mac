// The shared device item (docs/sync.md, "Shared device item") against a fake Keychain: the
// pure mapping, the epoch rule, write-skips-when-equal, update-not-delete-then-add and failure
// isolation. Nothing here touches the user's Keychain, the network or an account.
import Foundation
import Security

func AppLogWarn(_ message: String) { fatalError("tests pass their own failure log") }

private func expect(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition { fatalError("line \(line): \(message)") }
}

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
    init(group: String) { self.group = group }

    private func key(_ query: [String: Any]) -> String {
        expect(query[kSecAttrAccessGroup as String] as? String == group, "every query names the sync group")
        expect(query[kSecUseDataProtectionKeychain as String] as? Bool == true, "data-protection Keychain")
        expect(query[kSecAttrSynchronizable as String] as? Bool == false, "never synchronizable")
        expect(query[kSecAttrService as String] as? String == "com.phibrowser.sync.shared-device", "service")
        expect(query[kSecClass as String] as? String == kSecClassGenericPassword as String, "generic password")
        let account = query[kSecAttrAccount as String] as? String ?? ""
        expect(account.hasPrefix("device-v1:"), "account is device-v1:<sub>")
        return "\(group)|\(account)"
    }

    private func expectAccessibility(_ attributes: [String: Any]) {
        expect(attributes[kSecAttrAccessible as String] as? String
               == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String, "this-device-only class")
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
                self.expectAccessibility(attributes)
                if let status = self.updateStatus { return status }
                guard self.items[k] != nil else { return errSecItemNotFound }
                self.items[k] = attributes[kSecValueData as String] as? Data
                return errSecSuccess
            },
            add: { attributes in
                self.calls.append("add")
                let k = self.key(attributes)
                self.expectAccessibility(attributes)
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

@MainActor
final class Harness {
    let fake = FakeKeychain(group: SharedDeviceItemStore.accessGroup)
    var posted: [String] = []
    var logs: [String] = []
    var keyIds = ["kid-1"]
    var keyIdReads = 0
    var raw = Data((0..<32).map { UInt8($0) })
    var keyFails = false
    var record: SyncPairingRecord? = SyncPairingRecord(version: 1, deviceKeyID: "kid-1", paired: true)
    var parked: Set<String> = []
    var reconfig = false
    var epochData: Data?
    var epochWriteFails = false
    var current = true
    var nowMs: Int64 = 1_764_576_000_000
    let store: SharedDeviceItemStore
    private(set) var publisher: SharedDeviceItemPublisher!

    init() {
        var logSink: (String) -> Void = { _ in }
        let log = SharedDeviceFailureLog(sink: { logSink($0) })
        var postSink: (String) -> Void = { _ in }
        store = SharedDeviceItemStore(accountId: "sub-1", keychain: fake.keychain,
                                      postChange: { postSink($0) }, failureLog: log)
        logSink = { [unowned self] in self.logs.append($0) }
        postSink = { [unowned self] in self.posted.append($0) }
        publisher = SharedDeviceItemPublisher(
            store: store,
            deviceKeyId: { [unowned self] in
                if self.keyFails { throw KeyUnavailable.locked }
                defer { self.keyIdReads += 1 }
                return self.keyIds[min(self.keyIdReads, self.keyIds.count - 1)]
            },
            privateKey: { [unowned self] in
                if self.keyFails { throw KeyUnavailable.locked }
                return self.raw
            },
            enrollmentRecord: { [unowned self] in self.record.flatMap { try? JSONEncoder().encode($0) } },
            isRegistrationParked: { [unowned self] in self.parked.contains($0) },
            requiresReconfiguration: { [unowned self] in self.reconfig },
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

    /// Keeps the key id stable across the publisher's two reads.
    func setKey(_ id: String) { keyIds = [id]; keyIdReads = 0 }
    var item: SharedDeviceItem? { try? store.read() }
    var storedEpoch: SharedDeviceEpochRecord? {
        epochData.flatMap { try? JSONDecoder().decode(SharedDeviceEpochRecord.self, from: $0) }
    }
}

@MainActor
func mappingTests() {
    let raw = Data(repeating: 0xAB, count: 32)
    func map(_ record: SyncPairingRecord?, parked: Bool = false, reconfig: Bool = false) -> SharedDeviceItem {
        .mirroring(accountId: "sub", deviceKeyId: "kid", rawPrivateKey: raw, enrollment: record,
                   registrationParked: parked, requiresReconfiguration: reconfig, epoch: 42)
    }
    let paired = SyncPairingRecord(version: 1, deviceKeyID: "kid", paired: true)
    let full = map(paired)
    expect(full == SharedDeviceItem(v: 1, account: "sub", deviceKeyId: "kid",
                                    x25519PrivateKey: raw.base64EncodedString(),
                                    enrolled: true, setupComplete: true, epoch: 42), "paired device")
    expect(!map(paired, parked: true).enrolled && map(paired, parked: true).setupComplete,
           "a parked registration is not enrolled")
    expect(map(paired, reconfig: true).enrolled && !map(paired, reconfig: true).setupComplete,
           "set up again withdraws setup_complete")
    for unpaired in [nil, SyncPairingRecord(version: 1, deviceKeyID: "kid", paired: false),
                     SyncPairingRecord(version: 1, deviceKeyID: "other", paired: true),
                     SyncPairingRecord(version: 2, deviceKeyID: "kid", paired: true),
                     SyncPairingRecord(version: 1, deviceKeyID: "kid", paired: true,
                                       recoveryConfirmationRequired: true)] {
        let item = map(unpaired)
        expect(!item.enrolled && !item.setupComplete, "not paired under this key: \(String(describing: unpaired))")
    }
    expect(!String(describing: full).contains(full.x25519PrivateKey)
           && !String(reflecting: full).contains(full.x25519PrivateKey), "descriptions never carry the key")
    print("PASS mapping: enrolled and setup_complete from the persisted enrollment, parked registration, reconfiguration")
}

func epochRuleTests() {
    expect(SharedDeviceEpoch.raised(from: nil, nowMs: 100) == 100, "missing starts from now")
    expect(SharedDeviceEpoch.raised(from: 100, nowMs: 50) == 101, "a clock set back still raises")
    expect(SharedDeviceEpoch.raised(from: 100, nowMs: 100) == 101, "same millisecond still raises")
    expect(SharedDeviceEpoch.raised(from: 100, nowMs: 900) == 900, "raises to now")
    var seen: Set<Int64> = []
    var epoch: Int64?
    for now: Int64 in [500, 400, 400, 1_000, 10, 1_000] {
        let next = SharedDeviceEpoch.raised(from: epoch, nowMs: now)
        expect(epoch.map { next > $0 } ?? true && seen.insert(next).inserted, "never repeats")
        epoch = next
    }
    let stored = SharedDeviceEpochRecord(epoch: 700, deviceKeyID: "kid")
    expect(SharedDeviceEpoch.current(stored: nil, deviceKeyID: "kid", nowMs: 5) == SharedDeviceEpochRecord(epoch: 5, deviceKeyID: "kid"),
           "missing record starts from now")
    expect(SharedDeviceEpoch.current(stored: stored, deviceKeyID: "kid", nowMs: 9_999) == stored, "same key keeps the epoch")
    expect(SharedDeviceEpoch.current(stored: stored, deviceKeyID: "new", nowMs: 5) == SharedDeviceEpochRecord(epoch: 701, deviceKeyID: "new"),
           "another key raises")
    let future = try! JSONDecoder().decode(SharedDeviceEpochRecord.self,
                                           from: Data(#"{"v":2,"epoch":800,"deviceKeyID":"kid"}"#.utf8))
    expect(SharedDeviceEpoch.current(stored: future, deviceKeyID: "kid", nowMs: 5).epoch == 801,
           "an unknown version is raised from, never reused or lowered")
    print("PASS epoch rule: max(old + 1, now), missing means now, never repeating, key change raises")
}

@MainActor
func publishTests() throws {
    let h = Harness()
    h.publisher.publish()
    expect(h.fake.calls == ["copy", "update", "add"], "first write: update, then add on not-found: \(h.fake.calls)")
    expect(h.posted == [SharedDeviceItemStore.changeNotification], "one change signal")
    expect(h.storedEpoch == SharedDeviceEpochRecord(epoch: h.nowMs, deviceKeyID: "kid-1"), "first run starts from now")
    let first = try expectItem(h)
    expect(first.epoch == h.nowMs && first.enrolled && first.setupComplete && first.deviceKeyId == "kid-1", "first item")

    // The stored JSON is exactly the contract's object.
    let json = try JSONSerialization.jsonObject(with: h.fake.items.values.first!) as! [String: Any]
    expect(Set(json.keys) == ["v", "account", "device_key_id", "x25519_private_key", "enrolled", "setup_complete", "epoch"],
           "field names: \(json.keys.sorted())")
    expect(json["v"] as? Int == 1 && json["account"] as? String == "sub-1" && json["epoch"] as? Int64 == h.nowMs,
           "field values")
    expect(Data(base64Encoded: json["x25519_private_key"] as! String) == h.raw, "standard base64 of the 32 raw bytes")

    // Equal value: no write, no signal, and a later clock does not move the epoch.
    h.fake.calls = []
    h.nowMs += 60_000
    h.setKey("kid-1")
    h.publisher.publish()
    expect(h.fake.calls == ["copy"] && h.posted.count == 1, "an equal value is skipped: \(h.fake.calls)")
    expect(try expectItem(h).epoch == first.epoch, "epoch stable without a raise")

    // A change replaces the value in place: one update, never delete-then-add.
    h.fake.calls = []
    h.reconfig = true
    h.setKey("kid-1")
    h.publisher.publish()
    expect(h.fake.calls == ["copy", "update"] && h.posted.count == 2, "update in place: \(h.fake.calls)")
    expect(try !expectItem(h).setupComplete, "set up again withdraws setup_complete")

    // Raise: above the old value even with the clock behind it, then mirrored.
    h.nowMs = first.epoch - 5_000
    h.setKey("kid-1")
    h.publisher.raiseEpoch()
    expect(h.storedEpoch?.epoch == first.epoch + 1, "raise with the clock behind")
    h.setKey("kid-1")
    h.publisher.publish()
    expect(try expectItem(h).epoch == first.epoch + 1, "raised epoch mirrored")
    h.nowMs = first.epoch + 3_600_000
    h.setKey("kid-1")
    h.publisher.raiseEpoch()
    expect(h.storedEpoch?.epoch == h.nowMs, "raise to now")

    // A deleted item is written again with the same epoch.
    let beforeDelete = h.storedEpoch!.epoch
    h.fake.items.removeAll()
    h.fake.calls = []
    h.nowMs += 1
    h.setKey("kid-1")
    h.publisher.publish()
    let rewriteCalls = h.fake.calls
    expect(try rewriteCalls == ["copy", "update", "add"] && expectItem(h).epoch == beforeDelete,
           "a deleted item comes back with the same epoch")

    // A key that changed without a raise (an older build removed this Mac) raises the epoch.
    h.setKey("kid-2")
    h.record = SyncPairingRecord(version: 1, deviceKeyID: "kid-2", paired: true)
    h.reconfig = false
    h.publisher.publish()
    let rotated = try expectItem(h)
    expect(rotated.deviceKeyId == "kid-2" && rotated.epoch > beforeDelete && rotated.setupComplete, "key change raises")

    // An older build rewrote nothing it knows, but the stored epoch went missing: start from now.
    h.epochData = nil
    h.nowMs += 10_000
    h.setKey("kid-2")
    h.publisher.publish()
    expect(try expectItem(h).epoch == h.nowMs && h.nowMs > rotated.epoch, "missing epoch starts from now")

    // An unreadable item is replaced, not kept.
    for k in h.fake.items.keys { h.fake.items[k] = Data("not json".utf8) }
    h.fake.calls = []
    h.setKey("kid-2")
    h.publisher.publish()
    expect(h.fake.calls == ["copy", "update"] && h.item != nil, "unreadable value replaced in place")
    expect(h.logs.isEmpty, "nothing failed: \(h.logs)")
    print("PASS publish: first add, equal skip, update in place, raise, rewrite after delete, key change, missing epoch")
}

@MainActor
func expectItem(_ h: Harness) throws -> SharedDeviceItem {
    guard let item = try h.store.read() else { fatalError("no item") }
    return item
}

@MainActor
func failureIsolationTests() throws {
    // Not signed into the group (ad-hoc, open-source, unsigned Debug): -34018 on every call.
    let unsigned = Harness()
    unsigned.fake.copyStatus = errSecMissingEntitlement
    for _ in 0..<3 { unsigned.setKey("kid-1"); unsigned.publisher.publish() }
    expect(unsigned.fake.calls == ["copy", "copy", "copy"], "no write attempted after a failed read")
    expect(unsigned.posted.isEmpty, "no signal")
    expect(unsigned.logs.count == 1 && unsigned.logs[0].contains("\(errSecMissingEntitlement)"), "logged once: \(unsigned.logs)")
    expect(unsigned.store.write(SharedDeviceItem.mirroring(accountId: "sub-1", deviceKeyId: "kid-1", rawPrivateKey: unsigned.raw,
                                                           enrollment: nil, registrationParked: false,
                                                           requiresReconfiguration: false, epoch: 1))
           == .failed(errSecMissingEntitlement), "the store reports, never throws")

    // A locked Keychain refuses the write.
    let locked = Harness()
    locked.fake.updateStatus = errSecInteractionNotAllowed
    for _ in 0..<2 { locked.setKey("kid-1"); locked.publisher.publish() }
    expect(locked.posted.isEmpty && locked.logs.count == 1, "write failure logged once: \(locked.logs)")
    expect(!locked.fake.calls.contains("delete"), "never deletes")

    // The device key cannot be read: nothing reaches the shared group.
    let noKey = Harness()
    noKey.keyFails = true
    noKey.publisher.publish()
    noKey.publisher.publish()
    noKey.publisher.raiseEpoch()
    expect(noKey.fake.calls.isEmpty && noKey.logs.count == 1, "key failure: \(noKey.fake.calls) \(noKey.logs)")
    expect(noKey.storedEpoch != nil, "a raise still lands in Phi Browser's own storage")

    // The epoch cannot be saved: the item is not written under an epoch that is not on disk.
    let noEpoch = Harness()
    noEpoch.epochWriteFails = true
    noEpoch.publisher.publish()
    noEpoch.publisher.raiseEpoch()
    expect(noEpoch.fake.calls.isEmpty && noEpoch.logs.count == 2, "epoch failures: \(noEpoch.logs)")

    // A rotation between the two id reads: skipped, the next trigger publishes.
    let moved = Harness()
    moved.keyIds = ["kid-1", "kid-2"]
    moved.publisher.publish()
    expect(moved.fake.calls.isEmpty && moved.logs.count == 1, "moved key skipped")

    // Signed out or another account: nothing is read or written.
    let other = Harness()
    other.current = false
    other.publisher.publish()
    expect(other.fake.calls.isEmpty && other.epochData == nil && other.keyIdReads == 0, "not the current account")

    for h in [unsigned, locked, noKey, noEpoch, moved] {
        for line in h.logs { expect(!line.contains(h.raw.base64EncodedString()), "no key material in logs") }
    }
    print("PASS failure isolation: -34018, locked Keychain, unreadable key, unsaved epoch, moved key, other account")
}

@MainActor
func deleteAndNamesTests() throws {
    let h = Harness()
    h.publisher.publish()
    expect(h.store.delete() && h.item == nil && h.posted.count == 2, "delete removes and signals")
    expect(h.store.delete() && h.posted.count == 2, "deleting nothing succeeds silently")
    expect(SharedDeviceItemStore.itemAccount(forAccountId: "abc") == "device-v1:abc", "item account")
    expect(SharedDeviceItemStore.releaseAccessGroup == "87DQ3HMK5G.com.phibrowser.sync"
           && SharedDeviceItemStore.canaryAccessGroup == "87DQ3HMK5G.com.phibrowser.canary.sync"
           && SharedDeviceItemStore.releaseChangeNotification == "com.phibrowser.sync.shared-device.changed"
           && SharedDeviceItemStore.canaryChangeNotification == "com.phibrowser.canary.sync.shared-device.changed",
           "contract names")
    #if NIGHTLY_BUILD
    let channel = "canary"
    expect(SharedDeviceItemStore.accessGroup == SharedDeviceItemStore.canaryAccessGroup
           && SharedDeviceItemStore.changeNotification == SharedDeviceItemStore.canaryChangeNotification, "canary names")
    #else
    let channel = "release"
    expect(SharedDeviceItemStore.accessGroup == SharedDeviceItemStore.releaseAccessGroup
           && SharedDeviceItemStore.changeNotification == SharedDeviceItemStore.releaseChangeNotification, "release names")
    #endif
    print("PASS delete and names (\(channel) build)")
}

@main
struct SharedDeviceTests {
    @MainActor static func main() throws {
        mappingTests()
        epochRuleTests()
        try publishTests()
        try failureIsolationTests()
        try deleteAndNamesTests()
    }
}
