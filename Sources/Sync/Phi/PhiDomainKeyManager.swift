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
/// - Create: the ARK and its key state are read together before the first request and again
///   immediately before the write; if the manager no longer holds that ARK nothing is written
///   (`ProfileKeyManagerError.notUnlocked`). With a known key state the key is created only on
///   the conditional route bound to it, so a stale ARK cannot write it
///   (`KeyAPIError.keyStateChanged`); an instance without that route (404) gets no write at
///   all (`KeyAPIError.http(404)`, retried on a later round). Only an ARK with no known key
///   state uses the unconditional route, as released builds do.
/// - Evidence, for an existing key (the first read, or the winner re-read after a lost race;
///   never a key this call just created) that opened with the current ARK:
///   - bound to K (the key's own binding, the key state a named writer created it under or
///     vouched for): this ARK is K's. An unnamed `AccountKeyManager` holding it is named K.
///   - unbound, and the manager holds this ARK with key state K: vouching, the same envelope
///     bytes are submitted under K, which binds the key so the account's unnamed devices can
///     name themselves.
///   - unbound, the manager holds this ARK with no key state, and the read reported the
///     account's current key state K (`account_key_state_id`): the device is named K (the
///     service checks K is current in that write) and, once that succeeded, vouches for the
///     key under K. This is how the devices of an account set up before key states name
///     themselves. The service sends the field only for an account with no recorded reset;
///     see docs/sync.md, "Account key state".
/// Naming and vouching run off this call's path and never delay or fail loading this key. Work
/// that failed for a reason that may pass is owed and tried again on later (cached) loads, one
/// attempt at a time, with a 30 s backoff doubling to 15 minutes (`OwedKeyStateWork`).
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
/// lock-protected and may be read from any executor, so the `currentARKAndKeyState` reads below are safe on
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

    /// Naming and/or vouching an evidence step still owes, with the evidence it rests on: the
    /// ARK that opened the key, the key's envelope bytes, and the key state to name with (the
    /// key's binding or the account field). Kept only after a failure that may pass (a network
    /// or 5xx failure, a 404 from an older instance, a naming already in flight); dropped when
    /// the work succeeds, when the answer is final for this evidence (`key_state_changed`, or
    /// a conflict for the vouch), when the manager no longer holds that ARK, and by `clear()`
    /// or a newer server read. Reusing old evidence is safe: the service checks a naming
    /// against the account's current key state and refuses one from before a reset.
    private struct OwedKeyStateWork {
        let generation: Int
        let ark: SymmetricKey
        let envelope: Data
        var naming: String?
        var vouch: Bool
        var isEmpty: Bool { naming == nil && !vouch }
    }
    private enum OwedOutcome { case done, drop, retry(OwedKeyStateWork) }
    private var owedWork: OwedKeyStateWork?
    private var owedGeneration = 0
    private var owedFailures = 0
    private var owedNextAttempt = Date.distantPast
    private var owedAttemptInFlight = false
    /// Retry spacing for owed work, after the n-th failure in a row: 30 s doubling, capped at
    /// 15 minutes, like the other sync retries. Reset when the owed work changes.
    static let owedRetryInitial: TimeInterval = 30
    static let owedRetryMax: TimeInterval = 15 * 60
    private let now: () -> Date

    init(api: KeyEnvelopeAPI, keyManager: AccountKeyManager, now: @escaping () -> Date = Date.init) {
        self.api = api
        self.keyManager = keyManager
        self.now = now
    }

    /// The account's PhiBrowser domain key, minting and escrowing it on first use.
    /// Throws `ProfileKeyManagerError.notUnlocked` when the ARK is not available —
    /// a locked key layer must fail loudly rather than mint a key it cannot escrow.
    func domainKey() async throws -> SymmetricKey {
        guard let held = keyManager.currentARKAndKeyState else { throw ProfileKeyManagerError.notUnlocked }
        let ark = held.ark
        let fingerprint = Self.fingerprint(of: ark)
        if let cached, cached.arkFingerprint == fingerprint {
            // Owed naming/vouching gets another try here, off this call's path; this is a
            // synchronous check that never fails or waits.
            attemptOwedWork()
            return cached.key
        }
        self.cached = nil
        // Owed work rests on the ARK that opened the key; another ARK voids it.
        if let owed = owedWork, owed.ark != ark { owedWork = nil }

        if let existing = try await api.getDomainKey(domain: Self.domain) {
            let key = try Self.unseal(existing.domainKeyEnvelope, ark: ark)
            useKeyStateEvidence(of: existing, openedWith: ark)
            return cache(key, fingerprint: fingerprint)
        }

        var key = Data(count: 32)
        let status = key.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard status == errSecSuccess else { throw AccountKeyError.randomGenerationFailed(status) }
        let envelope = try ProfileKeyManager.sealProfilePayload(key: key, name: Self.domain, ark: ark)
        // Re-read right before writing: the manager may have dropped or replaced the ARK during
        // the read, or learned its key state. A key state known at the start is kept for this ARK.
        guard let now = keyManager.currentARKAndKeyState, now.ark == ark else {
            throw ProfileKeyManagerError.notUnlocked
        }
        if try await create(envelope, keyStateId: now.keyStateId ?? held.keyStateId) {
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

    /// Writes a new key; returns false when another key already exists. A known key state uses
    /// the conditional route only: an instance without it (404) gets no write, and the 404 is
    /// thrown so the round fails and a later one retries. No outcome falls back to the
    /// unconditional route, which only an ARK with no known key state uses.
    private func create(_ envelope: Data, keyStateId: String?) async throws -> Bool {
        guard let keyStateId else { return try await api.putDomainKey(domain: Self.domain, envelope: envelope) }
        switch try await api.putBoundDomainKey(keyStateId: keyStateId, domain: Self.domain, envelope: envelope) {
        case .written: return true
        case .conflict: return false
        case .routeMissing:
            AppLogWarn("[phi-sync] key service has no conditional domain key route; phi key not created")
            throw KeyAPIError.http(404, "")
        }
    }

    /// Called only after `ark` opened `existing`, from a server read. A bound key names an
    /// unnamed manager; an unbound key is vouched for by a named one, or, read with the
    /// account's key state, names an unnamed one which then vouches. An absent or empty account
    /// field (an older instance, or an account with a recorded reset) is one case: nothing is
    /// named from an unbound key. The work replaces any owed from an earlier read and gets its
    /// first try at once; nothing is awaited.
    private func useKeyStateEvidence(of existing: DomainKeyDTO, openedWith ark: SymmetricKey) {
        var naming: String?
        var vouch = false
        if let held = keyManager.currentARKAndKeyState, held.ark == ark {
            if let binding = existing.keyStateId {
                if held.keyStateId == nil { naming = binding }
            } else if held.keyStateId != nil {
                vouch = true
            } else if let accountKeyStateId = existing.accountKeyStateId {
                naming = accountKeyStateId
                vouch = true
            }
        }
        owedGeneration += 1
        owedFailures = 0
        owedNextAttempt = .distantPast
        let work = OwedKeyStateWork(generation: owedGeneration, ark: ark, envelope: existing.domainKeyEnvelope,
                                    naming: naming, vouch: vouch)
        owedWork = work.isEmpty ? nil : work
        attemptOwedWork()
    }

    /// Starts one attempt at the owed work when it is due, the manager still holds its ARK and
    /// no attempt is in flight. Synchronous; the attempt runs on its own.
    private func attemptOwedWork() {
        guard let work = owedWork, !owedAttemptInFlight, now() >= owedNextAttempt else { return }
        guard keyManager.currentARKAndKeyState?.ark == work.ark else { owedWork = nil; return }
        owedAttemptInFlight = true
        Task {
            let outcome = await perform(work)
            finishOwedAttempt(work, outcome)
        }
    }

    private func perform(_ owed: OwedKeyStateWork) async -> OwedOutcome {
        var work = owed
        if let keyStateId = work.naming {
            switch await keyManager.nameKeyState(keyStateId, provenFor: work.ark) {
            case .named, .alreadyNamed: work.naming = nil
            case .refused, .notHeld: return .drop
            case .busy, .failed: return .retry(work)
            }
        }
        guard work.vouch else { return .done }
        // Re-checked right before sending: the manager must still hold the ARK that opened the
        // key, and its key state is read with it.
        guard let keyStateId = keyStateId(of: work.ark) else { return .drop }
        do {
            switch try await api.putBoundDomainKey(keyStateId: keyStateId, domain: Self.domain, envelope: work.envelope) {
            case .written:
                AppLogInfo("[phi-sync] vouched for the account's phi key")
                return .done
            case .conflict:
                AppLogWarn("[phi-sync] could not vouch for the account's phi key: another key is there")
                return .drop
            case .routeMissing:
                AppLogWarn("[phi-sync] could not vouch for the account's phi key: no conditional route")
                return .retry(work)
            }
        } catch KeyAPIError.keyStateChanged {
            AppLogWarn("[phi-sync] could not vouch for the account's phi key: key state changed")
            return .drop
        } catch {
            AppLogWarn("[phi-sync] could not vouch for the account's phi key (\(PhiSyncLog.describe(error)))")
            return .retry(work)
        }
    }

    private func finishOwedAttempt(_ started: OwedKeyStateWork, _ outcome: OwedOutcome) {
        owedAttemptInFlight = false
        // Newer evidence (or `clear()`) replaced the work meanwhile: this result is not about it.
        guard let current = owedWork, current.generation == started.generation else {
            attemptOwedWork()
            return
        }
        switch outcome {
        case .done, .drop:
            owedWork = nil
        case .retry(let remaining):
            if remaining.naming != current.naming || remaining.vouch != current.vouch { owedFailures = 0 }
            owedWork = remaining
            owedFailures += 1
            owedNextAttempt = now().addingTimeInterval(Self.owedRetryDelay(afterFailures: owedFailures))
        }
    }

    /// 30, 60, 120, … seconds, capped at 15 minutes.
    static func owedRetryDelay(afterFailures failures: Int) -> TimeInterval {
        let exponent = Double(min(max(failures - 1, 0), 16))
        return min(owedRetryInitial * pow(2, exponent), owedRetryMax)
    }

    /// Drops the cached key (sign-out, or an ARK change that invalidates it), and any owed
    /// key-state work: the next server read derives it again.
    func clear() {
        cached = nil
        owedWork = nil
        owedGeneration += 1
    }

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
