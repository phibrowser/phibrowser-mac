import CryptoKit
import Foundation
import Security

enum DeviceKeyStoreError: Error { case keychainFailure(OSStatus) }

/// Keychain-backed storage for the device private key. Follows SharedAuthTokenStore's
/// data-protection pattern, but uses its own service/account and stays out of the
/// app group — the device private key is not shared with Sentinel. The plaintext key
/// only ever lives in the Keychain (system-encrypted) and in memory; it is never uploaded.
///
/// As of M3-2 the item is ACCOUNT-SCOPED. Before that there was one fixed item per Mac,
/// shared by every account that ever signed in; self-revoke has to be able to retire this
/// device's key for ONE account without stranding another account whose `account_devices`
/// row is still `active` and whose `ark_envelope` only that private key can open.
final class DeviceKeyStore {
    private let service: String
    private let account: String
    /// The pre-M3-2 fixed item. Read-only from here on: a MIGRATION SOURCE only,
    /// never written and never deleted.
    private static let legacyAccount = "device-x25519-v1"

    init(service: String = "com.phibrowser.sync.device-key", accountId: String?) {
        self.service = service
        self.account = accountId.map { "\(Self.legacyAccount):\($0)" } ?? Self.legacyAccount
    }

    private var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account,
         kSecUseDataProtectionKeychain as String: true,
         kSecAttrSynchronizable as String: false]
    }

    private var legacyQuery: [String: Any] {
        var query = baseQuery
        query[kSecAttrAccount as String] = Self.legacyAccount
        return query
    }

    /// The key that `loadOrCreatePrivateKey` would return, without writing
    /// anything: nil when neither this account's item nor the pre-M3-2 item
    /// holds a key. The pre-M3-2 item is answered as it is and not copied.
    /// The data core's `readDeviceKey` reads with it (docs/phi-data-core.md).
    func loadPrivateKey() throws -> Curve25519.KeyAgreement.PrivateKey? {
        if let existing = try load(baseQuery) { return existing }
        if account != Self.legacyAccount { return try load(legacyQuery) }
        return nil
    }

    func loadOrCreatePrivateKey() throws -> Curve25519.KeyAgreement.PrivateKey {
        if let existing = try load(baseQuery) { return existing }
        // COPY the legacy key rather than minting a new one: device_key_id is the
        // public key's fingerprint, so regenerating turns a device that is already
        // registered into a stranger -- `getDeviceEnvelope` 404 -> `.needsJoin`.
        if account != Self.legacyAccount, let legacy = try load(legacyQuery) {
            try store(legacy.rawRepresentation)
            return legacy
        }
        let key = PhiKeyCrypto.generateDeviceKeyPair()
        do {
            try store(key.rawRepresentation)
            return key
        } catch DeviceKeyStoreError.keychainFailure(errSecDuplicateItem) {
            // Lost a first-registration race: another thread/process already wrote a
            // device key between our load() miss and this store() attempt. Return the
            // winner's key instead of failing, matching loadOrCreatePrivateKey's contract.
            guard let winner = try load(baseQuery) else {
                throw DeviceKeyStoreError.keychainFailure(errSecDuplicateItem)
            }
            return winner
        }
    }

    /// Self-revoke: ROTATE the current account's key in place. Never "delete and
    /// leave empty" -- the next read would copy the legacy key back, and the
    /// server never un-revokes an id (`internal/data/keys_devices.go:93-94`), so
    /// rejoining would fail forever. The new fingerprint is exactly what lets
    /// this Mac rejoin. The legacy item and every other account's item are
    /// untouched.
    ///
    /// The write is ONE `SecItemUpdate`, never delete-then-add. Delete-then-add
    /// opens a window in which the item is absent, and both ways out of that
    /// window are unrecoverable: a delete that succeeds followed by an add that
    /// fails (locked or denied Keychain) leaves nothing, and a concurrent
    /// `loadOrCreatePrivateKey()` that lands in the gap takes the legacy-copy
    /// branch above and writes the just-revoked key straight back (the add then
    /// fails `errSecDuplicateItem`). Either way the account item ends up holding a
    /// fingerprint the server has revoked, `getDeviceEnvelope` 404s into
    /// `.needsJoin`, and the rejoin is refused forever with 409 `device_revoked`
    /// (`internal/data/keys_devices.go:91-95`). `SecItemUpdate` has no such window:
    /// it either replaces the value or leaves the old one in place.
    func rotateForCurrentAccount() throws {
        let raw = PhiKeyCrypto.generateDeviceKeyPair().rawRepresentation
        // The update also (re)stamps the this-device-only class (review A10), migrating an
        // item written before it was required.
        let status = SecItemUpdate(baseQuery as CFDictionary,
                                   [kSecValueData as String: raw,
                                    kSecAttrAccessible as String: Self.accessibility] as CFDictionary)
        switch status {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            // Nothing was ever written for this account (a device that never
            // finished a join, or a store built before the first read). Adding
            // reaches the same end state: an item that is present and fresh.
            try store(raw)
        default:
            throw DeviceKeyStoreError.keychainFailure(status)
        }
    }

    func deviceKeyId() throws -> String {
        let key = try loadOrCreatePrivateKey()
        let digest = SHA256.hash(data: key.publicKey.rawRepresentation)
        let prefix = Data(digest.prefix(16))
        return prefix.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Deletes this store's item -- the account-scoped item, or the legacy item
    /// only for a store built with `accountId: nil` (tests). Never deletes the
    /// legacy item from an account-scoped store. Two legitimate callers:
    /// - Tests, to reset the Keychain between cases.
    /// - Account deletion (`AccountDeletionLocalDataRemoval`): the account
    ///   identity itself is destroyed and sync-service's account purge removes
    ///   the device row, so an absent item is correct. The next sign-in of that
    ///   `sub` is a fresh first-device enrollment that mints a key, or copies the
    ///   legacy key when one is present.
    ///
    /// Self-revoke must NOT call this: deleting leaves the item empty, the next
    /// read copies the legacy key back, and the server never un-revokes an id.
    /// Self-revoke rotates instead (`rotateForCurrentAccount`).
    func deleteItem() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw DeviceKeyStoreError.keychainFailure(status)
        }
    }

    private func load(_ query: [String: Any]) throws -> Curve25519.KeyAgreement.PrivateKey? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = out as? Data else {
            throw DeviceKeyStoreError.keychainFailure(status)
        }
        return try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: data)
    }

    /// This-device-only (review A10): the private key IS the device's identity, and a
    /// migrated or restored Mac carrying it would share that identity — "Remove this device"
    /// on one then revokes the other, which drops to `.needsJoin` and is refused with 409
    /// `device_revoked`. `kSecAttrSynchronizable: false` only keeps it out of iCloud Keychain;
    /// this is the class that keeps it out of backups, as the other identity-bearing items
    /// in this app already use.
    static let accessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

    /// Writes only ever land on `baseQuery` -- the legacy item is a read-only
    /// migration source.
    private func store(_ raw: Data) throws {
        var attrs = baseQuery
        attrs[kSecValueData as String] = raw
        attrs[kSecAttrAccessible as String] = Self.accessibility
        let status = SecItemAdd(attrs as CFDictionary, nil)
        guard status == errSecSuccess else { throw DeviceKeyStoreError.keychainFailure(status) }
    }
}

/// Injection seam so the self-revoke test does not touch the real Keychain.
protocol DeviceKeyRotating: AnyObject {
    func rotateForCurrentAccount() throws
}
extension DeviceKeyStore: DeviceKeyRotating {}
