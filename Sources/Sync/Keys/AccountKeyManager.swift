import CryptoKit
import Foundation
import Security

protocol KeyEnvelopeAPI {
    func listDevices() async throws -> [AccountDeviceDTO]
    func putAccount(salt: Data, kdfVersion: String, kdfParams: Data, recoveryEnvelope: Data) async throws -> AccountCreation
    func getAccount() async throws -> AccountKeyStateDTO?
    func postDevice(deviceKeyId: String, publicKey: Data, name: String, platform: String, arkEnvelope: Data?,
                    keyStateId: String?) async throws
    func getDeviceEnvelope(deviceKeyId: String) async throws -> DeviceEnvelopeDTO?
    func putDeviceEnvelope(deviceKeyId: String, arkEnvelope: Data, keyStateId: String?) async throws
    func revokeDevice(deviceKeyId: String) async throws
    func resetAccount(operationId: UUID, deviceKeyId: String) async throws
    func postJoinRequest(publicKey: Data, name: String, platform: String) async throws -> String
    func listPendingJoinRequests() async throws -> [JoinRequestSummaryDTO]
    func getJoinRequest(id: String) async throws -> JoinRequestDTO
    func approveJoinRequest(id: String, grantedArkEnvelope: Data, resolvedByDeviceKeyId: String,
                            keyStateId: String?) async throws
    func denyJoinRequest(id: String) async throws
    func listProfiles() async throws -> [ProfileSummaryDTO]
    func getProfileKey(uuid: String) async throws -> ProfileKeyDTO?
    func putProfileKey(uuid: String, envelope: Data) async throws -> Bool
    func replaceProfileKeyEnvelope(uuid: String, expected: Data, envelope: Data) async throws -> Bool
    func getDomainKey(domain: String) async throws -> DomainKeyDTO?
    func putDomainKey(domain: String, envelope: Data) async throws -> Bool
    func putBoundDomainKey(keyStateId: String, domain: String, envelope: Data) async throws -> BoundDomainKeyWrite
    func putResetRequest(operationId: UUID, deviceKeyId: String, publicKey: Data,
                         name: String, platform: String) async throws -> ResetRequestDTO
    func getResetRequest(operationId: UUID) async throws -> ResetRequestDTO
    func cancelResetRequest(operationId: UUID, deviceKeyId: String) async throws
    func executeResetRequest(operationId: UUID, deviceKeyId: String) async throws
    func getPendingResetRequest() async throws -> PendingResetRequestDTO?
    func denyResetRequest(operationId: UUID, deviceKeyId: String) async throws
}
extension KeyEnvelopeAPIClient: KeyEnvelopeAPI {}

/// Narrow view of `DeviceKeyStore` (just the two operations `AccountKeyManager` needs),
/// injected so tests can supply an in-memory device key without touching the Keychain.
protocol DeviceKeyProviding {
    func loadOrCreatePrivateKey() throws -> Curve25519.KeyAgreement.PrivateKey
    func deviceKeyId() throws -> String
    /// Mint a fresh device identity in place (review A10): the server never un-revokes a
    /// fingerprint, so a revoked one must be replaced before this device can register again.
    func rotate() throws
}
extension DeviceKeyStore: DeviceKeyProviding {
    func rotate() throws { try rotateForCurrentAccount() }
}

/// `keyStateChanged`: the ARK this flow obtained belongs to a key state the account no longer
/// has (it was reset since), so the service refused to register this device under it. The ARK
/// is dropped; setup has to start again from the account as it is now.
enum AccountKeyError: Error {
    case alreadyInitialized, badRecoveryCode, notInitialized, randomGenerationFailed(OSStatus), keyStateChanged
}
enum UnlockResult { case unlocked, needsJoin, notSignedIn }

/// Review A8. Where `bootstrap()` parks the ARK when the account was created on the server but
/// this device's registration did not go through: the ARK sealed to THIS device's public key —
/// exactly the bytes the server would hold as the device envelope, so nothing leaves the
/// zero-knowledge posture — keyed by the device key id. `unlockAtStartup()` finishes the
/// registration from it. Without this, a failed `POST /keys/v1/devices` after a successful
/// `PUT /keys/v1/account` left an account nobody could open: the ARK and the recovery code
/// only ever lived in `bootstrap()`'s locals, every retry answered 409 `already_initialized`,
/// and the API has no reset.
///
/// The entry keeps the key state the parked ARK belongs to, when bootstrap knew it, so the
/// retry names it as the first attempt would have. An entry without one (written by an older
/// build, by a bootstrap that could not learn it, or whose stored id belongs to another
/// envelope) registers unnamed, as before.
struct PendingDeviceRegistration: Equatable {
    let envelope: Data
    let keyStateId: String?
}

protocol PendingDeviceRegistrationStoring: AnyObject {
    func load(deviceKeyId: String) -> PendingDeviceRegistration?
    func save(_ registration: PendingDeviceRegistration, deviceKeyId: String)
    func clear(deviceKeyId: String)
}

/// Default store: `UserDefaults.standard`, one key per device id. The envelope value is
/// ciphertext, under the same key older builds read, so an older build still finds (and
/// finishes) it after a downgrade. The key state id sits under a sibling key together with
/// the SHA-256 of the envelope it belongs to: an older build can replace or remove the envelope
/// but not the sibling, and a leftover id paired with another envelope would get that envelope
/// refused as stale and its ARK (possibly the only copy) dropped. The id is therefore used only
/// while the digest matches the envelope found; otherwise the entry is unnamed and the leftover
/// is removed.
final class DefaultsPendingDeviceRegistrationStore: PendingDeviceRegistrationStoring {
    static let keyPrefix = "phi.sync.pendingDeviceRegistration."
    static let keyStateKeyPrefix = "phi.sync.pendingDeviceRegistrationKeyState."
    private static let digestField = "envelopeSHA256", keyStateField = "keyStateId"
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    private func key(_ deviceKeyId: String) -> String { Self.keyPrefix + deviceKeyId }
    private func keyStateKey(_ deviceKeyId: String) -> String { Self.keyStateKeyPrefix + deviceKeyId }
    private static func digest(_ envelope: Data) -> Data { Data(SHA256.hash(data: envelope)) }
    func load(deviceKeyId: String) -> PendingDeviceRegistration? {
        let binding = defaults.dictionary(forKey: keyStateKey(deviceKeyId))
        guard let envelope = defaults.data(forKey: key(deviceKeyId)) else {
            if binding != nil { defaults.removeObject(forKey: keyStateKey(deviceKeyId)) }
            return nil
        }
        var keyStateId: String?
        if let binding {
            if binding[Self.digestField] as? Data == Self.digest(envelope) {
                keyStateId = KeyEnvelopeAPIClient.keyStateId(binding[Self.keyStateField] as? String)
            } else {
                defaults.removeObject(forKey: keyStateKey(deviceKeyId))
            }
        }
        return PendingDeviceRegistration(envelope: envelope, keyStateId: keyStateId)
    }
    func save(_ registration: PendingDeviceRegistration, deviceKeyId: String) {
        if let keyStateId = registration.keyStateId {
            defaults.set([Self.digestField: Self.digest(registration.envelope), Self.keyStateField: keyStateId],
                         forKey: keyStateKey(deviceKeyId))
        } else {
            defaults.removeObject(forKey: keyStateKey(deviceKeyId))
        }
        defaults.set(registration.envelope, forKey: key(deviceKeyId))
    }
    func clear(deviceKeyId: String) {
        defaults.removeObject(forKey: key(deviceKeyId))
        defaults.removeObject(forKey: keyStateKey(deviceKeyId))
    }
}

/// Outcome of `AccountKeyManager.nameKeyState(_:provenFor:)`. `named`: the envelope was named
/// now. `alreadyNamed`: the manager holds the ARK with a key state, nothing sent. `notHeld`: it
/// no longer holds the ARK, nothing sent. `busy`: another naming is in flight. `refused`: the
/// service answered `key_state_changed`, final for that evidence. `failed`: any other failure,
/// which may pass.
enum KeyStateNamingResult: Equatable { case named, alreadyNamed, notHeld, busy, refused, failed }

struct JoinTicket: Equatable { let requestId: String; let verificationCode: String }
/// What **Cancel request** found (`AccountKeyManager.cancelSyncReset`).
enum SyncResetCancelOutcome: Equatable {
    /// Nothing of this request is left to finish: the journal goes.
    case withdrawn
    /// The request had already reached this terminal status (`approved`, `denied`, `blocked`,
    /// `expired`) before the cancel: show that answer; the journal is not dropped for it.
    case ended(status: String)
}
enum JoinPollResult: Equatable { case pending(deadline: Date); case approved; case denied; case expired }

extension Notification.Name {
    /// Posted by an `AccountKeyManager` the moment it caches an ARK it did not have before —
    /// i.e. on every path that unlocks this device: silent startup unlock, first-device
    /// bootstrap, join-by-approval and join-by-recovery-code.
    ///
    /// `object` is the posting `AccountKeyManager`. Observers must re-check the manager they
    /// actually care about rather than trusting the notification alone, and must hop to the
    /// main actor themselves if they need to (the post happens on whichever thread completed
    /// the unlock).
    ///
    /// It exists because the ARK arrives asynchronously and from four different UI flows,
    /// while the things that depend on it (M3-1's settings sync scheduling) are built earlier
    /// and elsewhere. Before this, only the two login-time paths could start the settings
    /// engine, so a device that joined through the Devices pane synced nothing until the next
    /// app launch.
    static let phiAccountKeyDidUnlock = Notification.Name("PhiAccountKeyDidUnlock")
}

/// Orchestrates the three key-layer flows and caches the decrypted ARK in memory
/// (process lifetime only — it is never persisted to disk).
///
/// Isolation: this type is **not** actor-isolated, and it is not main-actor-confined. Its own
/// unlock/registration methods are `nonisolated`, so under SE-0338 they resume on the cooperative pool and
/// assign `currentARK` from there, while `PhiDomainKeyManager`, `SyncKeyController`,
/// `KeyLayerViewModel` and `DevicesSettingViewModel` read it on the main actor. The contract is
/// therefore in the storage, not in the callers: the ARK lives behind `arkLock` and every read
/// and write goes through it, so `currentARK` may be touched from any executor. Nothing else
/// here needs locking: dependencies are immutable after `init`. Join-request creation is
/// serialized on the main actor so a cancelled flow's late POST completes before a new
/// flow removes stale requests and creates its replacement.
///
/// What the lock does *not* give callers is atomicity across statements: a
/// "read, then act on it" sequence still has to tolerate the ARK arriving in between.
///
/// Key state: next to the ARK the manager keeps the id of the account key state that ARK
/// belongs to (`/keys/v1` `key_state_id`; a reset ends a key state and the next setup starts a
/// new one), or nil when it is not known. Both live under `arkLock` and are set and cleared
/// together. Every write that hands the ARK to the service names that id when it is known, so
/// the service can refuse an ARK from before a reset (409 `key_state_changed`).
final class AccountKeyManager {
    private let api: KeyEnvelopeAPI
    private let deviceKeyProvider: DeviceKeyProviding
    private let kdfVersion = "hkdf-sha256-v1"
    private let platform = "macos"
    @MainActor private var joinRequestTail: Task<JoinTicket, Error>?
    @MainActor private var joinRequestGeneration = UUID()

    /// Guards `arkStorage`. An `NSLock` rather than an actor or `@MainActor`: the four unlock
    /// flows and their callers span the main actor, the cooperative pool and `PhiSyncEngine`'s
    /// own actor, and making the whole type isolated would ripple through every one of them
    /// for a single stored property. `SymmetricKey?` is refcounted, so an unsynchronised
    /// read/write pair is a torn read or an over-release, not merely a stale key.
    private let arkLock = NSLock()
    private var arkStorage: SymmetricKey?
    private var keyStateIdStorage: String?
    /// True while `nameKeyState` has a write in flight, so concurrent callers do not repeat it.
    private var keyStateNamingInFlight = false
    private var keyStateNamedHandler: (() -> Void)?

    /// Called, on whichever thread finished the write, after `nameKeyState` named this device's
    /// envelope on the server. The coordinator uses it to tell other readers of this device's
    /// state to look again; this type knows nothing about them.
    var onKeyStateNamed: (() -> Void)? {
        get { arkLock.lock(); defer { arkLock.unlock() }; return keyStateNamedHandler }
        set { arkLock.lock(); keyStateNamedHandler = newValue; arkLock.unlock() }
    }

    /// The unlocked ARK.
    var currentARK: SymmetricKey? {
        arkLock.lock()
        defer { arkLock.unlock() }
        return arkStorage
    }

    /// The key state the unlocked ARK belongs to, nil when the ARK is locked or its key state
    /// is not known (a service that predates key states, or an envelope written unnamed).
    var currentKeyStateId: String? {
        arkLock.lock()
        defer { arkLock.unlock() }
        return keyStateIdStorage
    }

    /// The ARK and its key state, read in one lock acquisition so the pair is consistent.
    var currentARKAndKeyState: (ark: SymmetricKey, keyStateId: String?)? {
        arkLock.lock()
        defer { arkLock.unlock() }
        return arkStorage.map { ($0, keyStateIdStorage) }
    }

    /// The single write point for the ARK and its key state, and the single announcement
    /// point for "this device is now unlocked" — cheaper and harder to forget than a call at
    /// each of the four flows that assign it.
    private func storeARK(_ ark: SymmetricKey?, keyStateId: String?) {
        arkLock.lock()
        // Only the nil -> unlocked transition is announced. The unlocked ->
        // nil direction has ONE producer, `discardARK()` (self-revoke), and
        // it deliberately announces nothing: every consumer of this manager
        // is dropped in the same teardown, so there is nobody left to notify,
        // and posting an "unlocked" notification here would be a lie.
        // An account switch drops the whole controller (and this manager with
        // it), so no other transition can occur on a live instance.
        let wasLocked = arkStorage == nil
        arkStorage = ark
        keyStateIdStorage = ark == nil ? nil : keyStateId
        arkLock.unlock()

        guard wasLocked, ark != nil else { return }
        // Posted outside the lock, deliberately. `NotificationCenter` delivers
        // synchronously on this thread, and an observer's first move is normally to read
        // `currentARK` back — which would deadlock on the non-recursive lock.
        NotificationCenter.default.post(name: .phiAccountKeyDidUnlock, object: self)
    }

    /// Drops the cached ARK for good (self-revoke, §3.3). Not a lock: this device
    /// is leaving the account, and the whole key layer is dropped with it.
    func discardARK() { storeARK(nil, keyStateId: nil) }

    /// Explicit local reconfiguration must not retry a parked envelope from the old setup.
    /// Ordinary unlock failures and sign-out keep that recovery state intact.
    func discardLocalRegistration() throws {
        discardARK()
        pendingRegistrations.clear(deviceKeyId: try deviceKeyProvider.deviceKeyId())
    }

    var deviceKeyProviderForTesting: DeviceKeyProviding { deviceKeyProvider }

    private let pendingRegistrations: PendingDeviceRegistrationStoring

    init(api: KeyEnvelopeAPI, deviceKeyProvider: DeviceKeyProviding,
         pendingRegistrations: PendingDeviceRegistrationStoring = DefaultsPendingDeviceRegistrationStore()) {
        self.api = api
        self.deviceKeyProvider = deviceKeyProvider
        self.pendingRegistrations = pendingRegistrations
    }

    func bootstrap() async throws -> String {
        let ark = PhiKeyCrypto.generateARK()
        let (display, entropy) = try RecoveryCode.generate()
        var salt = Data(count: 16)
        let saltStatus = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        guard saltStatus == errSecSuccess else { throw AccountKeyError.randomGenerationFailed(saltStatus) }
        let recoveryKey = PhiKeyCrypto.deriveRecoveryKey(entropy: entropy, salt: salt)
        let arkBytes = ark.withUnsafeBytes { Data($0) }
        let recoveryEnvelope = try PhiKeyCrypto.sealWithSymmetric(arkBytes, key: recoveryKey)

        let creation = try await api.putAccount(salt: salt, kdfVersion: kdfVersion,
            kdfParams: Data("{}".utf8), recoveryEnvelope: recoveryEnvelope)
        guard case .created(let createdKeyStateId) = creation else { throw AccountKeyError.alreadyInitialized }

        // From here the account exists on the server and this process holds the only copy of
        // the ARK outside the recovery envelope (review A8). Nothing below may lose it: the
        // recovery code reaches the caller no matter what, the ARK is cached either way, and a
        // registration that fails is parked locally and finished by `unlockAtStartup()` —
        // never thrown, which would drop both and leave an account that answers 409 to every
        // retry and has no reset. The exceptions are evidence that the account was reset after
        // this setup created it (a read showing another setup's account, or a named
        // registration refused with `key_state_changed`): this ARK and its recovery code then
        // open nothing any more, so nothing is registered, parked, cached or shown.
        let keyStateId: String?
        if let createdKeyStateId {
            keyStateId = createdKeyStateId
        } else {
            keyStateId = try await keyStateIdOfAccount(createdWith: recoveryEnvelope)
        }
        do {
            try await registerThisDevice(ark: ark, keyStateId: keyStateId)
        } catch AccountKeyError.keyStateChanged {
            AppLogError("[phi-sync] account was reset while this device set it up; discarding the new account key")
            throw AccountKeyError.keyStateChanged
        } catch {
            AppLogError("[phi-sync] account bootstrapped but device registration failed (\(PhiSyncLog.describe(error))); parking it for the next unlock")
            parkRegistration(ark: ark, keyStateId: keyStateId)
        }
        storeARK(ark, keyStateId: keyStateId)
        return display
    }

    /// Used only when `PUT /keys/v1/account` reported no key state (an instance that answers
    /// 204). The account row is this setup's only if it still holds the recovery envelope
    /// sealed here (its nonce is random, so no other setup wrote the same bytes); its
    /// `key_state_id` (nil on such an instance) is then this ARK's. Another envelope, or no
    /// account at all, means the account was reset after this setup created it: this setup is
    /// void (`AccountKeyError.keyStateChanged`). A read that fails proves nothing either way:
    /// the ARK stays unnamed, as every ARK was before key states, and setup continues.
    private func keyStateIdOfAccount(createdWith recoveryEnvelope: Data) async throws -> String? {
        let account: AccountKeyStateDTO?
        do {
            account = try await api.getAccount()
        } catch {
            AppLogWarn("[phi-sync] could not read the new account's key state (\(PhiSyncLog.describe(error))); registering unnamed")
            return nil
        }
        guard let account, account.recoveryArkEnvelope == recoveryEnvelope else {
            AppLogError("[phi-sync] account was reset while this device set it up; discarding the new account key")
            throw AccountKeyError.keyStateChanged
        }
        return account.keyStateId
    }

    /// Seal the ARK to this device's own public key and keep it, with its key state, until
    /// registration succeeds. A Keychain failure here is logged and swallowed: the recovery
    /// code is still returned, which is the one thing that must never fail.
    private func parkRegistration(ark: SymmetricKey, keyStateId: String?) {
        do {
            let priv = try deviceKeyProvider.loadOrCreatePrivateKey()
            let deviceKeyId = try deviceKeyProvider.deviceKeyId()
            let envelope = try PhiKeyCrypto.sealToPublicKey(ark.withUnsafeBytes { Data($0) },
                                                            recipient: priv.publicKey)
            pendingRegistrations.save(PendingDeviceRegistration(envelope: envelope, keyStateId: keyStateId),
                                      deviceKeyId: deviceKeyId)
        } catch {
            AppLogError("[phi-sync] could not park the device registration (\(PhiSyncLog.describe(error))); the recovery code is the only way back in")
        }
    }

    func joinWithRecoveryCode(_ code: String) async throws {
        guard let entropy = RecoveryCode.decode(code) else { throw AccountKeyError.badRecoveryCode }
        guard let account = try await api.getAccount() else { throw AccountKeyError.notInitialized }
        let recoveryKey = PhiKeyCrypto.deriveRecoveryKey(entropy: entropy, salt: account.recoverySalt)
        let arkBytes: Data
        do { arkBytes = try PhiKeyCrypto.openWithSymmetric(account.recoveryArkEnvelope, key: recoveryKey) }
        catch { throw AccountKeyError.badRecoveryCode }  // correctly-formed code that fails to decrypt == wrong code
        let ark = SymmetricKey(data: arkBytes)
        // The key state comes from the same answer as the recovery envelope it opened.
        try await registerThisDevice(ark: ark, keyStateId: account.keyStateId)
        storeARK(ark, keyStateId: account.keyStateId)
    }

    func unlockAtStartup() async throws -> UnlockResult {
        let deviceKeyId = try deviceKeyProvider.deviceKeyId()
        let envelope: DeviceEnvelopeDTO?
        do {
            envelope = try await api.getDeviceEnvelope(deviceKeyId: deviceKeyId)
        } catch KeyAPIError.http(401, _) {
            // No valid auth token: caller isn't signed in, distinct from a signed-in
            // device that simply hasn't joined yet.
            return .notSignedIn
        }
        guard let envelope else {
            // No envelope for this device (404). Before calling that "needs to join": a bootstrap
            // on this device may have parked its registration (review A8). Finish it from the
            // local copy; if the server still refuses, this session runs on the ARK it holds and
            // the next unlock retries. A named entry refused with `key_state_changed` holds an
            // ARK from before an account reset: it is dropped and never unlocks anything.
            if let parked = pendingRegistrations.load(deviceKeyId: deviceKeyId) {
                let priv = try deviceKeyProvider.loadOrCreatePrivateKey()
                let ark = SymmetricKey(data: try PhiKeyCrypto.openWithPrivateKey(parked.envelope, privateKey: priv))
                do {
                    try await registerThisDevice(ark: ark, keyStateId: parked.keyStateId)
                    pendingRegistrations.clear(deviceKeyId: deviceKeyId)
                    AppLogInfo("[phi-sync] finished the parked device registration")
                } catch AccountKeyError.keyStateChanged {
                    pendingRegistrations.clear(deviceKeyId: deviceKeyId)
                    AppLogWarn("[phi-sync] parked device registration is from before an account reset; dropped it")
                    return .needsJoin
                } catch {
                    AppLogWarn("[phi-sync] parked device registration still failing (\(PhiSyncLog.describe(error))); retrying next unlock")
                }
                storeARK(ark, keyStateId: parked.keyStateId)
                return .unlocked
            }
            return .needsJoin
        }
        let priv = try deviceKeyProvider.loadOrCreatePrivateKey()
        let arkBytes = try PhiKeyCrypto.openWithPrivateKey(envelope.arkEnvelope, privateKey: priv)
        storeARK(SymmetricKey(data: arkBytes), keyStateId: envelope.keyStateId)
        return .unlocked
    }

    /// True if the account has been bootstrapped by some device (recovery envelope exists).
    func accountExists() async throws -> Bool { try await api.getAccount() != nil }

    /// New device asks an already-authorized device to admit it. Returns the request id
    /// plus the verification code the user compares against the approver's screen.
    @MainActor
    func requestJoinApproval() async throws -> JoinTicket {
        let previous = joinRequestTail
        let generation = UUID()
        joinRequestGeneration = generation
        let task = Task {
            _ = await previous?.result
            return try await createJoinApproval()
        }
        joinRequestTail = task
        defer { if generation == joinRequestGeneration { joinRequestTail = nil } }
        return try await task.value
    }

    private func createJoinApproval() async throws -> JoinTicket {
        let pub = try await withdrawOutstandingJoinRequests()
        let id = try await api.postJoinRequest(publicKey: pub,
            name: Host.current().localizedName ?? "Mac", platform: platform)
        return JoinTicket(requestId: id, verificationCode: PhiKeyCrypto.verificationCode(forPublicKey: pub))
    }

    /// Withdraws every pending join ticket for this device's exact public key and returns that
    /// key. Older clients and interrupted cancellations may leave pending tickets behind. Match
    /// the full public key, never the display name or its short verification code. A failed
    /// withdrawal throws, which blocks the replacement request.
    @discardableResult
    func withdrawOutstandingJoinRequests() async throws -> Data {
        let pub = try deviceKeyProvider.loadOrCreatePrivateKey().publicKey.rawRepresentation
        for request in try await api.listPendingJoinRequests() where request.requestingPublicKey == pub {
            try await cancelJoinApproval(requestId: request.requestId)
        }
        return pub
    }

    /// The account-authenticated deny endpoint also lets the requester withdraw its ticket.
    /// Terminal or already-removed tickets need no further cleanup.
    func cancelJoinApproval(requestId: String) async throws {
        do { try await api.denyJoinRequest(id: requestId) }
        catch JoinRequestError.notPending {}
        catch JoinRequestError.notFound {}
    }

    /// Polls a pending join request. On approval, opens the sealed ARK with this device's
    /// private key, caches it, and registers this device so future startups unlock directly.
    /// The registration names the key state the approver granted with the envelope (same
    /// answer). A grant from a key state the account no longer has answers `.expired`: the
    /// ARK is not cached, and the user starts a new request against the account as it is now.
    func pollJoin(requestId: String) async throws -> JoinPollResult {
        let dto = try await api.getJoinRequest(id: requestId)
        try Task.checkCancellation()
        switch dto.status {
        case "approved":
            let priv = try deviceKeyProvider.loadOrCreatePrivateKey()
            let arkBytes = try PhiKeyCrypto.openWithPrivateKey(dto.grantedArkEnvelope, privateKey: priv)
            let ark = SymmetricKey(data: arkBytes)
            do {
                try await registerThisDevice(ark: ark, keyStateId: dto.grantedKeyStateId)
            } catch AccountKeyError.keyStateChanged {
                AppLogWarn("[phi-sync] join grant is from before an account reset; the request must start again")
                return .expired
            }
            try Task.checkCancellation()
            storeARK(ark, keyStateId: dto.grantedKeyStateId)
            return .approved
        case "denied":  return .denied
        case "expired": return .expired
        default:        return .pending(deadline: dto.deadline)
        }
    }

    // MARK: - Reset requests (docs/sync.md, "Starting over from a Mac that is not set up for sync")

    /// This device's key id, which a reset request is journaled and authorized under.
    func currentDeviceKeyId() throws -> String { try deviceKeyProvider.deviceKeyId() }

    /// The verification code of this device's public key (`PhiKeyCrypto.verificationCode`), the
    /// key a start-over request sends, for a request journaled under `journaledDeviceKeyID`. The
    /// Mac set up for sync shows the same code before it lets this Mac join (docs/sync.md). Nil
    /// when this device's key id is another one now (the key was replaced since the request),
    /// or the key cannot be read: no code is better than one for a key the request does not name.
    func startOverVerificationCode(journaledDeviceKeyID: String) -> String? {
        guard let id = try? deviceKeyProvider.deviceKeyId(), id == journaledDeviceKeyID,
              let key = try? deviceKeyProvider.loadOrCreatePrivateKey() else { return nil }
        return PhiKeyCrypto.verificationCode(forPublicKey: key.publicKey.rawRepresentation)
    }

    /// `PUT /keys/v1/reset-requests/{operation}` with this device's public key, name and
    /// platform: the same values a join request sends. The caller withdraws outstanding join
    /// tickets and journals the operation first.
    func requestSyncReset(operationId: UUID, deviceKeyId: String) async throws -> ResetRequestDTO {
        let pub = try deviceKeyProvider.loadOrCreatePrivateKey().publicKey.rawRepresentation
        return try await api.putResetRequest(operationId: operationId, deviceKeyId: deviceKeyId,
            publicKey: pub, name: Host.current().localizedName ?? "Mac", platform: platform)
    }

    func syncResetStatus(operationId: UUID) async throws -> ResetRequestDTO {
        try await api.getResetRequest(operationId: operationId)
    }

    /// Withdraws the request. `.withdrawn` when the server holds no pending request of this
    /// device any more because of this cancel or without anything left to finish: 200, 404 (gone
    /// with the account), 403 `not_requester`, or 409 `not_pending` for a request already
    /// `cancelled` or `executed`. `.ended(status)` when the request had already reached another
    /// terminal status (`approved`, `denied`, `blocked`, `expired`): the other Mac's answer stands
    /// and the caller shows it instead of dropping the journal (review finding 2; an approved
    /// request's journal is the way to finish the join). A 409 that names no status is followed
    /// by one status read; a read that fails throws and the caller keeps the journal.
    @discardableResult
    func cancelSyncReset(operationId: UUID, deviceKeyId: String) async throws -> SyncResetCancelOutcome {
        let status: String
        do {
            try await api.cancelResetRequest(operationId: operationId, deviceKeyId: deviceKeyId)
            return .withdrawn
        } catch ResetRequestError.notFound {
            return .withdrawn
        } catch ResetRequestError.notRequester {
            return .withdrawn
        } catch ResetRequestError.notPending(let named) {
            if let named {
                status = named
            } else {
                do { status = try await api.getResetRequest(operationId: operationId).status }
                catch ResetRequestError.notFound { return .withdrawn }
            }
        }
        switch status {
        case "cancelled", "executed": return .withdrawn
        case "approved", "denied", "blocked", "expired": return .ended(status: status)
        // Still pending after a not_pending answer, or a status this client does not know:
        // nothing was withdrawn and nothing is known to stand; keep the journal.
        default: throw ResetRequestError.notPending(status: status)
        }
    }

    func executeSyncReset(operationId: UUID, deviceKeyId: String) async throws {
        try await api.executeResetRequest(operationId: operationId, deviceKeyId: deviceKeyId)
    }

    /// Registers this device, and — on the one refusal that can never clear on its own —
    /// re-mints its identity and retries once (review A10). The server answers 409
    /// `device_revoked` to a fingerprint it has revoked, forever; the old code re-posted
    /// the same key on every join attempt and surfaced it as an endless "waiting for
    /// approval" or "invalid recovery code". The ARK is already in hand here (opened with
    /// the old key), so a fresh key can seal it and register.
    ///
    /// 409 `key_state_changed` is not that refusal: the client reports it as
    /// `KeyAPIError.keyStateChanged`, never as `http(409)`, so it rotates nothing and is not
    /// retried. It surfaces as `AccountKeyError.keyStateChanged`.
    private func registerThisDevice(ark: SymmetricKey, keyStateId: String?) async throws {
        do {
            do {
                try await postRegistration(ark: ark, keyStateId: keyStateId)
            } catch KeyAPIError.http(409, let body) {
                AppLogWarn("[phi-sync] device registration refused (409 \(body.prefix(64))); rotating the device key and retrying once")
                try deviceKeyProvider.rotate()
                try await postRegistration(ark: ark, keyStateId: keyStateId)
            }
        } catch KeyAPIError.keyStateChanged {
            throw AccountKeyError.keyStateChanged
        }
    }

    private func postRegistration(ark: SymmetricKey, keyStateId: String?) async throws {
        let priv = try deviceKeyProvider.loadOrCreatePrivateKey()
        let deviceKeyId = try deviceKeyProvider.deviceKeyId()
        let arkBytes = ark.withUnsafeBytes { Data($0) }
        let envelope = try PhiKeyCrypto.sealToPublicKey(arkBytes, recipient: priv.publicKey)
        try await api.postDevice(deviceKeyId: deviceKeyId, publicKey: priv.publicKey.rawRepresentation,
            name: Host.current().localizedName ?? "Mac", platform: platform, arkEnvelope: envelope,
            keyStateId: keyStateId)
    }

    /// Names the key state of this device's own envelope when it was written unnamed (by a
    /// build or a service from before key states). The caller supplies the evidence that `ark`
    /// is that key state's ARK (`PhiDomainKeyManager`: `ark` opened the account's existing
    /// `phi` key, bound to `keyStateId` or, unbound, read with `keyStateId` as the account's
    /// current key state); the service checks in the write that `keyStateId` is current.
    ///
    /// Acts only while this manager still holds `ark` with no key state; re-seals it to this
    /// device's key and replaces the envelope under that name, then records the name next to
    /// the ARK if the ARK has not changed meanwhile, and calls `onKeyStateNamed`. Best effort:
    /// a failure is logged and changes nothing; the result tells the caller whether trying
    /// again with the same evidence can help (`failed`, `busy`) or not (`refused`: the service
    /// answered `key_state_changed`; `notHeld`: this manager no longer holds `ark`). One write
    /// at a time.
    @discardableResult
    func nameKeyState(_ keyStateId: String, provenFor ark: SymmetricKey) async -> KeyStateNamingResult {
        guard !keyStateId.isEmpty else { return .notHeld }
        let start = beginKeyStateNaming(for: ark)
        guard start == .named else { return start }
        do {
            let priv = try deviceKeyProvider.loadOrCreatePrivateKey()
            let deviceKeyId = try deviceKeyProvider.deviceKeyId()
            let envelope = try PhiKeyCrypto.sealToPublicKey(ark.withUnsafeBytes { Data($0) },
                                                            recipient: priv.publicKey)
            try await api.putDeviceEnvelope(deviceKeyId: deviceKeyId, arkEnvelope: envelope, keyStateId: keyStateId)
        } catch {
            endKeyStateNaming(recording: nil, for: ark)
            AppLogWarn("[phi-sync] could not name this device's key state (\(PhiSyncLog.describe(error)))")
            if case KeyAPIError.keyStateChanged = error { return .refused }
            return .failed
        }
        endKeyStateNaming(recording: keyStateId, for: ark)
        AppLogInfo("[phi-sync] named this device's key state")
        onKeyStateNamed?()
        return .named
    }

    /// `.named` here means "go ahead": this manager holds `ark` unnamed and no other naming
    /// is in flight, which is now marked.
    private func beginKeyStateNaming(for ark: SymmetricKey) -> KeyStateNamingResult {
        arkLock.lock()
        defer { arkLock.unlock() }
        guard arkStorage == ark else { return .notHeld }
        guard keyStateIdStorage == nil else { return .alreadyNamed }
        guard !keyStateNamingInFlight else { return .busy }
        keyStateNamingInFlight = true
        return .named
    }

    private func endKeyStateNaming(recording keyStateId: String?, for ark: SymmetricKey) {
        arkLock.lock()
        defer { arkLock.unlock() }
        keyStateNamingInFlight = false
        if let keyStateId, arkStorage == ark, keyStateIdStorage == nil { keyStateIdStorage = keyStateId }
    }
}
