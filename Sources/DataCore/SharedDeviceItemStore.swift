// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import Security

/// The value of the shared device item (docs/sync.md, "Shared device item"): this Mac's sync device
/// identity and state, mirrored for Athena. A stored format another app reads, so the field names
/// and their meanings are fixed; a change is a new `v`.
struct SharedDeviceItem: Codable, Equatable {
    static let currentVersion = 1

    let v: Int
    /// The account (`sub`) this item is for.
    let account: String
    /// Exactly `DeviceKeyStore.deviceKeyId()` for the key below.
    let deviceKeyId: String
    /// Standard base64 of the 32 raw bytes of the device's X25519 private key, a copy of
    /// Phi Browser's own device key item.
    let x25519PrivateKey: String
    let enrolled: Bool
    let setupComplete: Bool
    let epoch: Int64

    enum CodingKeys: String, CodingKey {
        case v, account, enrolled, epoch
        case deviceKeyId = "device_key_id"
        case x25519PrivateKey = "x25519_private_key"
        case setupComplete = "setup_complete"
    }
}

/// The synthesized descriptions would print the private key into any log line that interpolates
/// the value.
extension SharedDeviceItem: CustomStringConvertible, CustomDebugStringConvertible {
    var description: String {
        "SharedDeviceItem(v: \(v), device_key_id: \(deviceKeyId), enrolled: \(enrolled), "
            + "setup_complete: \(setupComplete), epoch: \(epoch))"
    }
    var debugDescription: String { description }
}

/// Logs each kind of shared-item failure once per process. A build that is not signed into the
/// sync group fails every write the same way, and repeating that on every trigger would only
/// bury the first occurrence. Messages carry operation names and `OSStatus` codes, never values.
final class SharedDeviceFailureLog {
    private let sink: (String) -> Void
    private let lock = NSLock()
    private var seen: Set<String> = []

    init(sink: @escaping (String) -> Void) { self.sink = sink }

    func note(_ kind: String, _ message: String) {
        lock.lock()
        let first = seen.insert(kind).inserted
        lock.unlock()
        if first { sink("[phi-sync] shared device item: \(message)") }
    }
}

/// Reads and writes the shared device item in the sync Keychain group. Phi Browser is its only
/// writer; Athena only reads it, a rule its code keeps because the Keychain has no read-only
/// member. Depends on Foundation and Security alone so it compiles by itself in a hostless test
/// or a small signed tool. Nothing it does throws: callers are existing sync paths that must
/// behave exactly as before when this item cannot be used (an unsigned or open-source build gets
/// `errSecMissingEntitlement`, a locked Keychain `errSecInteractionNotAllowed`).
final class SharedDeviceItemStore {
    /// Not `com.phibrowser.sync.device-key`: `DeviceKeyStore`'s queries name no access group and
    /// so search every group this app claims, and they must never match the mirror.
    static let service = "com.phibrowser.sync.shared-device"
    /// Per channel, because a Canary build talks to the staging service and a release build to
    /// production: neither may read the other's key. The Darwin notification name carries the
    /// channel too, since every process hears it.
    static let releaseAccessGroup = "87DQ3HMK5G.com.phibrowser.sync"
    static let canaryAccessGroup = "87DQ3HMK5G.com.phibrowser.canary.sync"
    static let releaseChangeNotification = "com.phibrowser.sync.shared-device.changed"
    static let canaryChangeNotification = "com.phibrowser.canary.sync.shared-device.changed"
    #if NIGHTLY_BUILD
    static let accessGroup = canaryAccessGroup
    static let changeNotification = canaryChangeNotification
    #else
    static let accessGroup = releaseAccessGroup
    static let changeNotification = releaseChangeNotification
    #endif
    /// The class `DeviceKeyStore.accessibility` gives Phi Browser's own key item (that type is not
    /// referenced, so this file compiles alone): the copy must not outlive the original's
    /// protection by reaching a backup or another Mac.
    static let accessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

    static func itemAccount(forAccountId accountId: String) -> String { "device-v1:\(accountId)" }

    /// The four Keychain calls, so tests run against a fake instead of the user's Keychain.
    struct Keychain {
        var copyMatching: (_ query: [String: Any]) -> (status: OSStatus, data: Data?)
        var update: (_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus
        var add: (_ attributes: [String: Any]) -> OSStatus
        var delete: (_ query: [String: Any]) -> OSStatus

        static let system = Keychain(
            copyMatching: { query in
                var out: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &out)
                return (status, out as? Data)
            },
            update: { SecItemUpdate($0 as CFDictionary, $1 as CFDictionary) },
            add: { SecItemAdd($0 as CFDictionary, nil) },
            delete: { SecItemDelete($0 as CFDictionary) })
    }

    enum ReadError: Error, Equatable {
        case keychain(OSStatus)
        case undecodable
    }

    enum WriteResult: Equatable {
        case unchanged
        case written
        case failed(OSStatus)
    }

    let accountId: String
    private let accessGroup: String
    private let changeNotification: String
    private let keychain: Keychain
    private let postChange: (String) -> Void
    private let failureLog: SharedDeviceFailureLog

    init(accountId: String,
         accessGroup: String = SharedDeviceItemStore.accessGroup,
         changeNotification: String = SharedDeviceItemStore.changeNotification,
         keychain: Keychain = .system,
         postChange: @escaping (String) -> Void = SharedDeviceItemStore.postDarwinNotification,
         failureLog: SharedDeviceFailureLog) {
        self.accountId = accountId
        self.accessGroup = accessGroup
        self.changeNotification = changeNotification
        self.keychain = keychain
        self.postChange = postChange
        self.failureLog = failureLog
    }

    /// Always names the group: an add without one lands in the app's default group, which is a
    /// different one and which Athena does not claim.
    private var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Self.service,
         kSecAttrAccount as String: Self.itemAccount(forAccountId: accountId),
         kSecAttrAccessGroup as String: accessGroup,
         kSecUseDataProtectionKeychain as String: true,
         kSecAttrSynchronizable as String: false]
    }

    /// Nil when there is no item.
    func read() throws -> SharedDeviceItem? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, data) = keychain.copyMatching(query)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data else { throw ReadError.keychain(status) }
        guard let item = try? JSONDecoder().decode(SharedDeviceItem.self, from: data) else {
            throw ReadError.undecodable
        }
        return item
    }

    /// Replaces the item with `item` and posts the change signal, unless it already holds that
    /// value. One `SecItemUpdate`, falling back to `SecItemAdd` only when there is no item: never
    /// delete-then-add, which would let a reader find no item, or the old key beside no state,
    /// in between.
    @discardableResult
    func write(_ item: SharedDeviceItem) -> WriteResult {
        do {
            if try read() == item { return .unchanged }
        } catch ReadError.undecodable {
            // Replaced, not kept: the item is a mirror of Phi Browser's state, never a source.
        } catch ReadError.keychain(let status) {
            failureLog.note("read:\(status)", "read failed (OSStatus \(status)); not written")
            return .failed(status)
        } catch {
            return .failed(errSecInternalError)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(item) else {
            failureLog.note("encode", "could not encode the value; not written")
            return .failed(errSecParam)
        }
        var status = keychain.update(baseQuery, [kSecValueData as String: data,
                                                 kSecAttrAccessible as String: Self.accessibility])
        if status == errSecItemNotFound {
            var attributes = baseQuery
            attributes[kSecValueData as String] = data
            attributes[kSecAttrAccessible as String] = Self.accessibility
            status = keychain.add(attributes)
        }
        guard status == errSecSuccess else {
            failureLog.note("write:\(status)", "write failed (OSStatus \(status))")
            return .failed(status)
        }
        postChange(changeNotification)
        return .written
    }

    /// Posts the change signal without writing: something a reader derives from this device's
    /// state changed although the item did not (this device's envelope was named on the key
    /// service), so a reader that waits for the signal looks again.
    func signalChange() { postChange(changeNotification) }

    /// Only where Phi Browser deletes its own device key item for the account (account deletion).
    @discardableResult
    func delete() -> Bool {
        let status = keychain.delete(baseQuery)
        switch status {
        case errSecSuccess:
            postChange(changeNotification)
            return true
        case errSecItemNotFound:
            return true
        default:
            failureLog.note("delete:\(status)", "delete failed (OSStatus \(status))")
            return false
        }
    }

    static func postDarwinNotification(_ name: String) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName(name as CFString), nil, nil, true)
    }
}
