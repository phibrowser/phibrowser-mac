import CryptoKit
import Foundation
import Security

/// Owns the account-wide PhiBrowser domain key: a single 32-byte AES-GCM key,
/// sibling of the per-profile keys, escrowed on the server sealed under the ARK
/// and never uploaded in the clear (zero-knowledge invariant).
///
/// Unlike `ProfileKeyManager` there is no local-id mapping — one key per account,
/// under the fixed domain `"phi"` — so the whole lifecycle is: GET; if absent
/// mint + seal + PUT; if the PUT loses the first-use race (409) re-GET and adopt
/// the winner, discarding the key generated here.
///
/// Key states (`/keys/v1` `key_state_id`, see docs/sync.md "Account key state"):
/// - Create: when `AccountKeyManager` knows the key state of the ARK, the key is created on the
///   conditional route bound to it, so a stale ARK cannot write it (`KeyAPIError.keyStateChanged`
///   is thrown). Without a known key state, and only on an instance that lacks that route
///   (404), it is created on the unconditional route.
/// - Evidence: a read reports the key's OWN binding, the key state a named writer created it
///   under or vouched for. When an existing key (the first read, or the winner re-read after
///   a lost race; never a key this call just created) is bound to K and opens with the
///   current ARK, a named device wrote it under K with this ARK, so this ARK is K's. If
///   `AccountKeyManager` holds this ARK with no key state, it is asked to name it. An unbound
///   key is no evidence.
/// - Vouching: when an existing key is unbound, opens with the current ARK, and the manager
///   holds that ARK with key state K, the same envelope bytes are submitted under K, which
///   binds the key so the account's unnamed devices can name themselves.
/// Naming and vouching run off this call's path: best effort, one attempt per key load, any
/// failure logged and ignored; they never delay or fail loading this key.
///
/// Isolation: `@MainActor`, like every other owner of the M2 key layer
/// (`SyncKeyController`, `KeyLayerViewModel`, `DevicesSettingViewModel`). That is what
/// serialises this type's own mutable state: `PhiSyncEngine` is an `actor`, so without the
/// annotation `domainKey()` would run on the cooperative pool (SE-0338: a `nonisolated` async
/// function does not inherit its caller's executor) and read-modify-write `cached` — a
/// refcounted value, so a race there is a torn read or an over-release, not merely a stale key
/// — concurrently with `PhiChromiumCoordinator.stopPhiSync()`'s `clear()` on the main actor.
/// The engine already reaches this type through `await domainKeys.domainKey()`, so the
/// annotation costs one hop per round and nothing else; the network call inside suspends, so
/// the main actor is not held across it.
///
/// `AccountKeyManager` is a separate matter and is *not* main-actor-confined: its ARK store is
/// lock-protected and may be read from any executor, so the `currentARK` read below is safe on
/// its own terms rather than because of this annotation.
@MainActor
final class PhiDomainKeyManager {
    /// The one domain M3-1 uses. Matches the `{domain}` path segment of
    /// `/keys/v1/domains/{domain}` and the `phi` sync data type.
    static let domain = "phi"

    private let api: KeyEnvelopeAPI
    private let keyManager: AccountKeyManager
    /// The cached key together with a fingerprint of the ARK it was derived under. Tying the
    /// two means an account switch inside one process cannot keep serving the previous
    /// account's key: the fingerprint stops matching and the key is refetched.
    private var cached: (arkFingerprint: Data, key: SymmetricKey)?

    init(api: KeyEnvelopeAPI, keyManager: AccountKeyManager) {
        self.api = api
        self.keyManager = keyManager
    }

    /// The account's PhiBrowser domain key, minting and escrowing it on first use.
    /// Throws `ProfileKeyManagerError.notUnlocked` when the ARK is not available —
    /// a locked key layer must fail loudly rather than mint a key it cannot escrow.
    func domainKey() async throws -> SymmetricKey {
        guard let ark = keyManager.currentARK else { throw ProfileKeyManagerError.notUnlocked }
        let fingerprint = Self.fingerprint(of: ark)
        if let cached, cached.arkFingerprint == fingerprint { return cached.key }
        self.cached = nil

        if let existing = try await api.getDomainKey(domain: Self.domain) {
            let key = try Self.unseal(existing.domainKeyEnvelope, ark: ark)
            useKeyStateEvidence(of: existing, openedWith: ark)
            return cache(key, fingerprint: fingerprint)
        }

        var key = Data(count: 32)
        let status = key.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard status == errSecSuccess else { throw AccountKeyError.randomGenerationFailed(status) }
        let envelope = try ProfileKeyManager.sealProfilePayload(key: key, name: Self.domain, ark: ark)
        if try await create(envelope, keyStateId: keyStateId(of: ark)) {
            return cache(key, fingerprint: fingerprint)
        }
        // Lost the race: another device escrowed first. Adopt its key and drop ours —
        // keeping the local one would encrypt data no other device could read.
        guard let winner = try await api.getDomainKey(domain: Self.domain) else {
            throw ProfileKeyManagerError.badEnvelope
        }
        let adopted = try Self.unseal(winner.domainKeyEnvelope, ark: ark)
        useKeyStateEvidence(of: winner, openedWith: ark)
        return cache(adopted, fingerprint: fingerprint)
    }

    /// The key state of `ark` as `AccountKeyManager` knows it, read together with the ARK;
    /// nil when it is not known or the manager no longer holds `ark`.
    private func keyStateId(of ark: SymmetricKey) -> String? {
        guard let held = keyManager.currentARKAndKeyState, held.ark == ark else { return nil }
        return held.keyStateId
    }

    /// Writes a new key. Named on the conditional route when the key state is known; on the
    /// unconditional route when it is not, and when the instance lacks the conditional route
    /// (404, nothing written). No other outcome falls back. Returns false when another key
    /// already exists.
    private func create(_ envelope: Data, keyStateId: String?) async throws -> Bool {
        if let keyStateId {
            switch try await api.putBoundDomainKey(keyStateId: keyStateId, domain: Self.domain, envelope: envelope) {
            case .written: return true
            case .conflict: return false
            case .routeMissing: break
            }
        }
        return try await api.putDomainKey(domain: Self.domain, envelope: envelope)
    }

    /// Called only after `ark` opened `existing`. A bound key names an unnamed manager; an
    /// unbound key is vouched for by a named one. Neither is awaited.
    private func useKeyStateEvidence(of existing: DomainKeyDTO, openedWith ark: SymmetricKey) {
        if let binding = existing.keyStateId {
            // `AccountKeyManager` re-checks that it still holds `ark` unnamed.
            guard keyManager.currentKeyStateId == nil else { return }
            Task { [keyManager] in await keyManager.nameKeyState(binding, provenFor: ark) }
            return
        }
        guard let keyStateId = keyStateId(of: ark) else { return }
        let envelope = existing.domainKeyEnvelope
        Task { [api] in
            do {
                switch try await api.putBoundDomainKey(keyStateId: keyStateId, domain: Self.domain, envelope: envelope) {
                case .written: AppLogInfo("[phi-sync] vouched for the account's phi key")
                case .conflict, .routeMissing: AppLogWarn("[phi-sync] could not vouch for the account's phi key")
                }
            } catch {
                AppLogWarn("[phi-sync] could not vouch for the account's phi key (\(PhiSyncLog.describe(error)))")
            }
        }
    }

    /// Drops the cached key (sign-out, or an ARK change that invalidates it).
    func clear() { cached = nil }

    private func cache(_ raw: Data, fingerprint: Data) -> SymmetricKey {
        let key = SymmetricKey(data: raw)
        cached = (fingerprint, key)
        return key
    }

    /// Identifies the ARK without keeping a copy of it: SHA-256 over the raw key bytes.
    private static func fingerprint(of ark: SymmetricKey) -> Data {
        Data(SHA256.hash(data: ark.withUnsafeBytes { Data($0) }))
    }

    /// Reuses the per-profile envelope codec ({"v":1,"key":base64,"name":string}
    /// sealed with the ARK); `name` carries the domain and is not read back.
    private static func unseal(_ envelope: Data, ark: SymmetricKey) throws -> Data {
        try ProfileKeyManager.openProfilePayload(envelope, ark: ark).key
    }
}
