// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import CryptoKit
import Foundation
import PhiDataCore

/// The host's device key storage with the replacement of ABI 1.43
/// (docs/phi-data-core.md, "Device management (step A7b)"): the active key
/// that the unlock reads, at most one staged candidate under a reference, and
/// the old key that an activation keeps until it is retired.
protocol DataCoreDeviceKeyStore: DataCoreDeviceKeySource {
    /// The candidate staged under `reference`, or nil.
    func candidate(reference: String) throws -> Curve25519.KeyAgreement.PrivateKey?
    /// Keeps `raw` (32 bytes) as the candidate under `reference` unless one
    /// is staged there already: the first one stays.
    func stage(reference: String, raw: Data) throws
    /// Makes the candidate under `reference` the active key and keeps the
    /// replaced one under `reference` until `retire`; with no active key
    /// there is nothing to keep.
    func activate(reference: String) throws
    /// Whether the replaced key that `activate` kept still exists.
    func hasOld(reference: String) throws -> Bool
    /// Deletes the replaced key.
    func retire(reference: String) throws
    /// Deletes every candidate and every replaced key of this account that a
    /// rotation left, under any reference; the active key stays. Answers how
    /// many were deleted. The account deletion calls it.
    @discardableResult
    func removeRotationItems() throws -> Int
    /// The account deletion's lookup (ABI 1.50): whether the account's
    /// device key is absent, and under which of `references` no candidate
    /// is staged. It reads no key.
    func accountItems(references: [String]) throws -> (accountItemAbsent: Bool, absentReferences: [String])
    /// Deletes the account's device key and the candidate staged under each
    /// of `references`; an item that is absent counts as removed. The legacy
    /// shared item is never one of them.
    func removeAccountItems(references: [String]) throws
}

/// The core's handover of the new device key (`AccountSession.takeDeviceKey`).
protocol DataCoreDeviceKeyHandover: AnyObject, Sendable {
    func takeDeviceKey(for effect: Phi_Host_V1_Effect, _ keep: (UnsafeRawBufferPointer) throws -> Void) throws -> Bool
}

extension AccountSession: DataCoreDeviceKeyHandover {}

/// The app's own durable record of the cleanup of one account's store, in
/// the account's core directory (`core/sync-cleanup.json`): the barrier of
/// `quiesceSync` with its reference and enrollment epoch, the receipts of the
/// artifact removals, and the cleanup work that answered `pending` last, to
/// be sent again. It holds no key. Any thread.
final class DataCoreCleanupRecord: @unchecked Sendable {
    struct Contents: Codable, Equatable {
        var barrier: Barrier?
        var receipts: [String] = []
        /// `SyncCleanupMode` of the work to send again, while it is pending.
        var pending: Int?
        /// `SyncCleanupMode` of a cleanup that the core named as open when
        /// another one was sent (`otherPending`) and that this app has no
        /// record of having sent. Offered with its confirmation, never sent
        /// by itself: the store can have come with an imported backup.
        var named: Int?
    }

    struct Barrier: Codable, Equatable {
        var reference: String
        var epoch: Int64
    }

    static let fileName = "sync-cleanup.json"

    private let lock = NSLock()
    let fileURL: URL

    init(fileURL: URL) { self.fileURL = fileURL }

    func read() throws -> Contents {
        try lock.withLock { try load() }
    }

    func update(_ change: (inout Contents) -> Void) throws {
        try lock.withLock {
            var contents = try load()
            change(&contents)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try JSONEncoder().encode(contents).write(to: fileURL, options: .atomic)
        }
    }

    /// Whether a barrier holds; true when the record cannot be read, so a
    /// broken record never lets sync writers start.
    var barrierHeld: Bool {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return false }
        guard let contents = try? read() else { return true }
        return contents.barrier != nil
    }

    private func load() throws -> Contents {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return Contents() }
        return try JSONDecoder().decode(Contents.self, from: Data(contentsOf: fileURL))
    }
}

/// The host's sync artifacts of the version-1 allowlist on this branch. Each
/// artifact is mapped to what this branch itself writes; an artifact that
/// nothing of this branch writes is absent (the legacy key layer and engine,
/// which wrote them, are not built here; what an earlier legacy client left
/// in the account's defaults or the legacy store is the M6 import source and
/// is not this branch's to remove).
protocol DataCoreSyncArtifactStore: Sendable {
    func isPresent(_ artifact: Phi_Host_V1_SyncArtifact) throws -> Bool
    func remove(_ artifact: Phi_Host_V1_SyncArtifact) throws
}

/// This branch's mapping: the resolved key caches are the Chromium
/// passphrases that the app holds in memory (`DataCoreChromiumKeys`); every
/// other artifact has no instance on this branch.
struct DataCoreBranchSyncArtifacts: DataCoreSyncArtifactStore {
    let keys: DataCoreChromiumKeys

    func isPresent(_ artifact: Phi_Host_V1_SyncArtifact) throws -> Bool {
        switch artifact {
        case .resolvedKeys: return !keys.heldProfiles.isEmpty
        case .enrollment, .registrationEnvelopes, .mappings, .ownedCursors, .engineState, .settingSidecars,
             .defaultSpaceMirror, .spaceState, .profileDeletionIntents, .legacyMarker:
            return false
        case .unspecified, .UNRECOGNIZED(_):
            throw CocoaError(.featureUnsupported)
        }
    }

    func remove(_ artifact: Phi_Host_V1_SyncArtifact) throws {
        if artifact == .resolvedKeys { keys.dropAll() }
        _ = try isPresent(artifact)
    }
}

/// The three effects of the cleanup (ABI 1.43): `quiesceSync`,
/// `syncArtifacts` and `deviceKeyRotation`. It answers each from the record,
/// the artifact store and the key store; no key reaches a log or a note.
final class DataCoreCleanupEffects: @unchecked Sendable {
    private let record: DataCoreCleanupRecord
    private let artifacts: DataCoreSyncArtifactStore
    private let keys: DataCoreDeviceKeyStore
    private weak var handover: DataCoreDeviceKeyHandover?
    /// Stops what the app runs for sync on this mount: the Chromium
    /// passphrases (which tells Chromium) and the invalidation stream.
    private let quiesce: @Sendable () -> Void
    private let note: @Sendable (String) -> Void

    init(record: DataCoreCleanupRecord, artifacts: DataCoreSyncArtifactStore, keys: DataCoreDeviceKeyStore,
         handover: DataCoreDeviceKeyHandover?, quiesce: @escaping @Sendable () -> Void,
         note: @escaping @Sendable (String) -> Void = { _ in }) {
        self.record = record
        self.artifacts = artifacts
        self.keys = keys
        self.handover = handover
        self.quiesce = quiesce
        self.note = note
    }

    static func handles(_ effect: Phi_Host_V1_Effect) -> Bool {
        switch effect.kind {
        case .quiesceSync?, .syncArtifacts?, .deviceKeyRotation?: true
        default: false
        }
    }

    func answer(_ effect: Phi_Host_V1_Effect) -> Phi_Host_V1_EffectCompletion {
        switch effect.kind {
        case .quiesceSync(let ask)?: return quiesceSync(effect, ask)
        case .syncArtifacts(let ask)?: return syncArtifacts(effect, ask)
        case .deviceKeyRotation(let ask)?: return rotation(effect, ask)
        default: return effect.declined()
        }
    }

    /// The barrier: recorded durably before anything is stopped, so a
    /// relaunch keeps it (the record's barrier blocks the passphrases and
    /// the rounds' triggers until a new enrollment reaches `ready`).
    private func quiesceSync(_ effect: Phi_Host_V1_Effect,
                             _ ask: Phi_Host_V1_QuiesceSync) -> Phi_Host_V1_EffectCompletion {
        do {
            try record.update { $0.barrier = .init(reference: ask.reference, epoch: ask.enrollmentEpoch) }
        } catch {
            note("[DataCoreCleanup] barrier not recorded: \(type(of: error))")
            return effect.syncNotQuiesced()
        }
        quiesce()
        note("[DataCoreCleanup] barrier held")
        return effect.syncQuiesced()
    }

    private func syncArtifacts(_ effect: Phi_Host_V1_Effect,
                               _ ask: Phi_Host_V1_SyncArtifacts) -> Phi_Host_V1_EffectCompletion {
        guard let listed = try? effect.requestedSyncArtifacts() else { return effect.syncArtifactsUnavailable() }
        do {
            let contents = try record.read()
            let barrierIntact = contents.barrier?.reference == ask.reference
                && contents.barrier?.epoch == ask.enrollmentEpoch
            if ask.step == .remove {
                guard barrierIntact else { return effect.syncArtifactsUnavailable() }
                for artifact in listed { try artifacts.remove(artifact) }
                try record.update { if !$0.receipts.contains(ask.reference) { $0.receipts.append(ask.reference) } }
            }
            let removed = try listed.filter { try !artifacts.isPresent($0) }
            let receipt = try record.read().receipts.contains(ask.reference)
            note("[DataCoreCleanup] artifacts \(ask.step == .remove ? "removed" : "looked up"): "
                 + "\(removed.count) of \(listed.count) absent, receipt \(receipt)")
            return effect.syncArtifactsState(removed: removed, barrierIntact: barrierIntact, receipt: receipt)
        } catch {
            note("[DataCoreCleanup] artifacts unavailable: \(type(of: error))")
            return effect.syncArtifactsUnavailable()
        }
    }

    private func rotation(_ effect: Phi_Host_V1_Effect,
                          _ ask: Phi_Host_V1_DeviceKeyRotation) -> Phi_Host_V1_EffectCompletion {
        do {
            switch ask.step {
            case .lookup:
                break
            case .stage:
                var raw = Data()
                guard let handover, try handover.takeDeviceKey(for: effect, { bytes in
                    raw = Self.decodeHex(bytes) ?? Data()
                }), raw.count == 32 else {
                    raw.resetBytes(in: 0..<raw.count)
                    return effect.deviceKeyRotationUnavailable()
                }
                defer { raw.resetBytes(in: 0..<raw.count) }
                try keys.stage(reference: ask.reference, raw: raw)
            case .activate:
                let active = try keys.deviceKey(create: false)?.publicKey.rawRepresentation
                guard let candidate = try keys.candidate(reference: ask.reference),
                      candidate.publicKey.rawRepresentation == ask.candidate else {
                    return effect.deviceKeyRotationUnavailable()
                }
                if active != ask.candidate {
                    // The contract of ACTIVATE (core `phi_host.proto`,
                    // `DeviceKeyRotation`, ABI 1.58, the coordinator's ruling
                    // B1 of 2026-12-03): the candidate replaces the expected
                    // old key, or takes the place of a key that is gone (no
                    // active key at all, as after the import of a record
                    // whose Keychain item was lost); there is then no old key
                    // to keep. Any other active key is never replaced.
                    guard active == nil || active == ask.expectedOld else {
                        return effect.deviceKeyRotationUnavailable()
                    }
                    try keys.activate(reference: ask.reference)
                }
            case .retire:
                guard try keys.deviceKey(create: false)?.publicKey.rawRepresentation == ask.candidate else {
                    return effect.deviceKeyRotationUnavailable()
                }
                try keys.retire(reference: ask.reference)
            case .unspecified, .UNRECOGNIZED(_):
                return effect.deviceKeyRotationUnavailable()
            }
            let active = try keys.deviceKey(create: false)?.publicKey.rawRepresentation
            let candidate = try keys.candidate(reference: ask.reference)?.publicKey.rawRepresentation
            let oldKept = try keys.hasOld(reference: ask.reference)
            // "The old key is deleted": the candidate is active and no old
            // key is kept under the reference. After an activation over a
            // missing key nothing was kept, so this is true at once, which
            // the contract allows ("a host may answer the old key retired at
            // once"); the core still sends RETIRE, which deletes nothing then.
            let oldRetired = candidate != nil && active == candidate && !oldKept
            note("[DataCoreCleanup] device key \(ask.step): candidate \(candidate != nil), retired \(oldRetired)")
            return effect.deviceKeyRotationState(current: active, candidate: candidate, oldRetired: oldRetired)
        } catch {
            note("[DataCoreCleanup] device key unavailable: \(type(of: error))")
            return effect.deviceKeyRotationUnavailable()
        }
    }

    /// 64 lowercase hexadecimal characters to 32 bytes; nil otherwise.
    static func decodeHex(_ bytes: UnsafeRawBufferPointer) -> Data? {
        guard bytes.count == 64 else { return nil }
        var out = Data(count: 32)
        func value(_ c: UInt8) -> UInt8? {
            switch c {
            case 0x30...0x39: c - 0x30
            case 0x61...0x66: c - 0x61 + 10
            default: nil
            }
        }
        for index in 0..<32 {
            guard let high = value(bytes[index * 2]), let low = value(bytes[index * 2 + 1]) else {
                out.resetBytes(in: 0..<out.count)
                return nil
            }
            out[index] = high << 4 | low
        }
        return out
    }
}

/// Why a cleanup work gave no answer.
enum DataCoreCleanupFailure: Error, Equatable {
    /// The store refuses the cleanup for now (its `cleanupPending`): a pinned
    /// tab conflict waits for a decision, or an operation on this Mac is
    /// still in progress. Found in the first run of this branch's build
    /// (2026-11-24): the pane said "Couldn't connect to sync" for it.
    case blocked
    /// The work could not be sent, or failed for another reason.
    case unavailable
    /// A removal or a reset that the core never began because its key check
    /// could not read the Keychain (core ABI 1.67): nothing was changed or
    /// kept (`DataCoreCleanupWork`).
    case deviceKeyUnavailable

    init(_ error: Error) {
        if case AccountSessionError.failed(let store) = error, store.code == .cleanupPending {
            self = .blocked
        } else {
            self = .unavailable
        }
    }
}

/// What the app was handed and answered for the effects of the account's
/// mounts that a cleanup work's answer is judged by (`DataCoreCleanupWork`):
/// the cleanup steps that the core issued, counted when the effect is handed
/// to the app, and the device-key effects answered `deviceKeyUnavailable`
/// (core ABI 1.67), counted before the answer is completed. It holds no key.
/// Any thread.
final class DataCoreEffectTally: @unchecked Sendable {
    /// The two journaled first steps of a removal and a reset: the
    /// operation-bound `PUT /keys/v1/revoke-operations/{operation_uuid}` and
    /// `PUT /keys/v1/reset-operations/{operation_uuid}`, as the core's
    /// protocol documents them (`include/phi_host.proto`, `RemoveThisDevice`
    /// and `ResetAccountSyncData`). The core sends either only after it
    /// journaled the cleanup.
    static let cleanupStepPaths = ["/keys/v1/revoke-operations/", "/keys/v1/reset-operations/"]

    struct Counts: Equatable {
        var cleanupSteps = 0
        var deviceKeyUnavailable = 0
    }

    private let lock = NSLock()
    private var current = Counts()

    init() {}

    var counts: Counts { lock.withLock { current } }

    /// Whether `effect` is a step of a cleanup that the core journaled: one of
    /// the two PUTs above, or the barrier, the artifacts or the device key
    /// rotation of a removal, a reset or a reconfiguration (ABI 1.43).
    static func isCleanupStep(_ effect: Phi_Host_V1_Effect) -> Bool {
        switch effect.kind {
        case .http(let request)?:
            request.method == .put && cleanupStepPaths.contains { request.path.hasPrefix($0) }
        case .quiesceSync?, .syncArtifacts?, .deviceKeyRotation?:
            true
        default:
            false
        }
    }

    /// Counts `effect` when it is a cleanup step; called when the effect is
    /// handed to the app, before anything answers it.
    func handed(_ effect: Phi_Host_V1_Effect) {
        guard Self.isCleanupStep(effect) else { return }
        lock.withLock { current.cleanupSteps += 1 }
    }

    func answeredDeviceKeyUnavailable() { lock.withLock { current.deviceKeyUnavailable += 1 } }
}

/// A step of a journaled cleanup, as the shared device item needs it
/// (`DataCoreSharedDevice`, docs/sync.md, "Shared device item").
enum DataCoreCleanupStep: Equatable, Sendable {
    /// The core handed the app a step (`DataCoreEffectTally.isCleanupStep`);
    /// the app has not begun it: a request has not gone out.
    case begins
    /// The same for `quiesceSync`: the core retires the enrollment next.
    case retiresEnrollment
    /// The new device key is the active one; the core has not heard it yet.
    case keyReplaced

    /// The step that `effect` begins; nil when it is none of a cleanup.
    init?(beginning effect: Phi_Host_V1_Effect) {
        guard DataCoreEffectTally.isCleanupStep(effect) else { return nil }
        if case .quiesceSync? = effect.kind { self = .retiresEnrollment } else { self = .begins }
    }

    /// `keyReplaced` when `completion` says that `effect` activated the key.
    init?(ending effect: Phi_Host_V1_Effect, with completion: Phi_Host_V1_EffectCompletion) {
        guard case .deviceKeyRotation(let ask)? = effect.kind, ask.step == .activate,
              case .deviceKeyRotation(let state)? = completion.result, state.hasCurrent_p,
              state.current == ask.candidate else { return nil }
        self = .keyReplaced
    }
}

/// Sends a removal, a reset or a reconfiguration (ABI 1.43) and keeps the
/// app's record of a `pending` work, which the next mount and the pane's
/// continue button send again (docs/phi-data-core.md, "Device management
/// (step A7b)"). `AccountDataCore` runs every cleanup through it.
struct DataCoreCleanupWork {
    let record: DataCoreCleanupRecord
    let tally: DataCoreEffectTally

    /// The cleanup that the record keeps as pending; nil when none.
    var pendingMode: Phi_Host_V1_SyncCleanupMode? {
        (try? record.read())?.pending.flatMap(Phi_Host_V1_SyncCleanupMode.init(rawValue:))
    }

    /// The cleanup that the core named as open and that nobody confirmed in
    /// this app; nil when none.
    var namedMode: Phi_Host_V1_SyncCleanupMode? {
        (try? record.read())?.named.flatMap(Phi_Host_V1_SyncCleanupMode.init(rawValue:))
    }

    /// Sends `mode` with `send` and keeps a `pending` answer's mode in the
    /// record only where the core began the cleanup (`unbegun`); any other
    /// answer of that mode clears it. The mode of an `otherPending` answer is
    /// kept as named, unless it is the one that the record keeps to be sent.
    /// A removal or a reset that answers `pending` without that evidence keeps
    /// nothing, so nothing is ever sent again without a new confirmation: it
    /// is `.deviceKeyUnavailable` when the app answered a device-key effect
    /// unavailable meanwhile (which only chooses the message), otherwise
    /// `.unavailable`.
    func run(_ mode: Phi_Host_V1_SyncCleanupMode,
             send: (Phi_Host_V1_SyncCleanupMode) async throws -> Phi_Host_V1_SyncCleanup) async
        -> Result<Phi_Host_V1_SyncCleanup, DataCoreCleanupFailure> {
        let resent = pendingMode == mode
        let before = tally.counts
        let answer: Phi_Host_V1_SyncCleanup
        do {
            answer = try await send(mode)
        } catch {
            return .failure(DataCoreCleanupFailure(error))
        }
        let after = tally.counts
        if Self.unbegun(mode: mode, outcome: answer.outcome, resent: resent,
                        cleanupStepDuringWork: after.cleanupSteps > before.cleanupSteps) {
            let keychain = after.deviceKeyUnavailable > before.deviceKeyUnavailable
            return .failure(keychain ? .deviceKeyUnavailable : .unavailable)
        }
        try? record.update {
            switch answer.outcome {
            case .busy: break
            case .pending: ($0.pending, $0.named) = (answer.mode.rawValue, nil)
            case .otherPending where $0.pending == answer.mode.rawValue: $0.named = nil
            case .otherPending: ($0.pending, $0.named) = (nil, answer.mode.rawValue)
            default: ($0.pending, $0.named) = (nil, nil)
            }
        }
        return .success(answer)
    }

    /// Whether a `pending` answer is of a removal or a reset that the core
    /// never began, so that nothing is owed and nothing is kept. The core's
    /// answer does not say: it answers `pending` for a work that it journaled
    /// and also for one cut off before its journal (its key check waiting for
    /// the Keychain, or the device list of an imported enrollment waiting for
    /// the service, when either does not answer usably or the mount closes).
    /// Such a work is kept only on positive evidence that the core began it:
    /// while it ran, the app was handed one of its journaled steps
    /// (`DataCoreEffectTally.isCleanupStep`), which the core issues only after
    /// it journaled the cleanup. The setup's works run one at a time, so those
    /// steps are this work's. Not judged here: a resend of the work that the
    /// record keeps (it stays pending), the reconfiguration (journaled before
    /// its first effect), `otherPending` (the core read a journaled cleanup of
    /// the named kind), `busy` and every final outcome. The rule fails towards
    /// sending nothing without the user: were the evidence ever missed for a
    /// journaled cleanup, the journal stays in the core and holds sync, and the
    /// user's next removal or reset of that kind continues it after its
    /// confirmation.
    static func unbegun(mode: Phi_Host_V1_SyncCleanupMode, outcome: Phi_Host_V1_SyncCleanupOutcome,
                        resent: Bool, cleanupStepDuringWork: Bool) -> Bool {
        (mode == .removeThisDevice || mode == .resetAccountSyncData)
            && outcome == .pending && !resent && !cleanupStepDuringWork
    }

    /// `run(_:send:)` with the session's own work of `mode`.
    func run(_ mode: Phi_Host_V1_SyncCleanupMode, on session: AccountSession) async
        -> Result<Phi_Host_V1_SyncCleanup, DataCoreCleanupFailure> {
        await run(mode) { mode in
            switch mode {
            case .removeThisDevice: try await session.removeThisDevice()
            case .resetAccountSyncData: try await session.resetAccountSyncData()
            case .reconfigure: try await session.reconfigureSync()
            case .unspecified, .UNRECOGNIZED(_): throw CocoaError(.featureUnsupported)
            }
        }
    }
}

/// What the Sync pane says for a cleanup's answer (step A7b).
enum DataCoreCleanupText {
    static func message(_ failure: DataCoreCleanupFailure) -> String {
        switch failure {
        case .blocked:
            NSLocalizedString("sync.core.cleanup.blocked",
                              value: "Phi can’t do this on this Mac yet. A pinned tab conflict or an operation that is still in progress has to be settled first.",
                              comment: "Sync settings - the store refuses a removal, a reset or a new setup for now")
        case .unavailable:
            NSLocalizedString("sync.setup.connectionFailed", value: "Couldn’t connect to sync. Check your connection and try again.",
                              comment: "Sync setup request failed")
        case .deviceKeyUnavailable:
            NSLocalizedString("sync.core.cleanup.deviceKeyUnavailable",
                              value: "Phi can’t read this Mac’s sync key right now, so nothing was changed. Unlock your keychain and try again.",
                              comment: "Sync settings - a removal of this Mac or a reset did nothing because this Mac's private sync key could not be read for now, for example because the keychain is locked; the user can start it again")
        }
    }

    /// The button that continues a pending cleanup (step A7b), named after
    /// what it continues, so that it is never taken for the Try Again of an
    /// unlock beside it.
    static func continueTitle(_ mode: Phi_Host_V1_SyncCleanupMode) -> String {
        switch mode {
        case .removeThisDevice:
            NSLocalizedString("sync.core.cleanup.remove.continue", value: "Continue Removing This Mac",
                              comment: "Sync settings - button that continues a removal of this Mac from the account's sync that did not finish")
        case .resetAccountSyncData:
            NSLocalizedString("sync.core.cleanup.reset.continue", value: "Continue Reset",
                              comment: "Sync settings - button that continues a reset of the account's sync data that did not finish")
        case .reconfigure, .unspecified, .UNRECOGNIZED(_):
            NSLocalizedString("sync.core.cleanup.reconfigure.continue", value: "Continue Setting Up Again",
                              comment: "Sync settings - button that continues clearing this Mac's sync setup that did not finish")
        }
    }

    static func message(_ cleanup: Phi_Host_V1_SyncCleanup) -> String {
        switch cleanup.outcome {
        case .deviceRemoved:
            NSLocalizedString("sync.core.cleanup.deviceRemoved", value: "This Mac was removed from your account’s sync. Your browsing data stays on this Mac.",
                              comment: "Sync settings - after this Mac was removed from the account")
        case .accountSyncDataDeleted:
            NSLocalizedString("sync.core.cleanup.reset", value: "Your account’s sync data was deleted and this Mac was removed. Your browsing data stays on this Mac.",
                              comment: "Sync settings - after the account's sync data was reset")
        case .reconfigured:
            NSLocalizedString("sync.core.cleanup.reconfigured", value: "Sync was set up again from the start on this Mac. Set it up to sync.",
                              comment: "Sync settings - after this Mac's sync was reconfigured")
        case .lastActiveDevice:
            NSLocalizedString("sync.core.cleanup.lastActiveDevice", value: "This Mac is the last device that syncs with your account, so it can’t be removed. You can reset your account’s sync data instead.",
                              comment: "Sync settings - removal refused for the last active device")
        case .notLastDevice:
            NSLocalizedString("sync.core.cleanup.notLastDevice", value: "Another device still syncs with your account, so its sync data can’t be reset. Nothing was deleted.",
                              comment: "Sync settings - reset refused while another device is active")
        case .deviceNotFound:
            NSLocalizedString("sync.core.cleanup.deviceNotFound", value: "Your account doesn’t know this Mac as an active device. Nothing was changed.",
                              comment: "Sync settings - the service does not know this Mac")
        case .operationConflict:
            NSLocalizedString("sync.core.cleanup.operationConflict", value: "The service tied this request to another device. Nothing was changed; try again.",
                              comment: "Sync settings - the service bound the removal to another device")
        case .notRegistered:
            NSLocalizedString("sync.core.cleanup.notRegistered", value: "This Mac isn’t set up for sync, so there’s nothing to remove.",
                              comment: "Sync settings - no registration to remove or clear")
        case .notSignedIn:
            NSLocalizedString("sync.status.pause.failure.signInExpired", value: "Your sign-in needs to be renewed.",
                              comment: "Sync status - the sync service refused the sign-in")
        case .pending:
            NSLocalizedString("sync.core.cleanup.pending", value: "This didn’t finish yet. Phi continues it the next time it starts, or now with the button below. Sync stays off until it finishes.",
                              comment: "Sync settings - a cleanup that waits to be resumed")
        case .otherPending:
            NSLocalizedString("sync.core.cleanup.otherPending", value: "An earlier request for this Mac hasn’t finished. Finish it first.",
                              comment: "Sync settings - another cleanup waits")
        case .busy:
            NSLocalizedString("sync.core.setup.problem.busy", value: "Setup is still busy with an earlier step. Try again in a moment.",
                              comment: "Sync setup - error when another step of the setup still runs")
        case .unspecified, .UNRECOGNIZED(_):
            NSLocalizedString("sync.setup.saveFailed", value: "Couldn’t save sync setup on this device. Try again.",
                              comment: "Sync setup - local enrollment or recovery confirmation could not be saved")
        }
    }
}

/// The key-service reads of the Sync pane (`AccountDataCore` in the app).
protocol DataCoreDevicePaneSource: AnyObject {
    func listDevices() async -> Phi_Host_V1_AccountDevices?
    func listJoinRequests() async -> Phi_Host_V1_JoinRequests?
}

/// What the Devices card shows of the account's devices.
enum DataCoreDeviceListing: Equatable {
    case loading
    case listed([Phi_Host_V1_AccountDevice])
    case notSignedIn
    case unavailable
}

/// The key-service works of an account's mount that the Sync pane and
/// `DataCoreStartOverCenter` send, one after the other. The core runs one such
/// work of a mount at a time and answers another that arrives meanwhile with
/// `busy`, doing nothing.
@MainActor
final class DataCoreKeyServiceWorks {
    private var tail: Task<Void, Never>?

    nonisolated init() {}

    /// Runs `work` after every work that `run` was given before it has ended.
    func run<T: Sendable>(_ work: @escaping @MainActor () async -> T) async -> T {
        let previous = tail
        let task = Task { @MainActor () -> T in
            await previous?.value
            return await work()
        }
        tail = Task { @MainActor in _ = await task.value }
        return await task.value
    }
}

/// The Sync pane's work with the key service (docs/phi-data-core.md, "Device
/// management (step A7b)"): the device list, the requests that wait for an
/// approval, and, through `run`, the decisions and the cleanups.
///
/// The pane's works run one after the other (`DataCoreKeyServiceWorks`) and
/// never meet each other. Before (device run of
/// 2026-12-07) the list read when the pane opened met the first request poll,
/// was answered `busy`, the card showed only "Setup is still busy…" and no
/// later read was made while the pane stayed open. A list read that still
/// meets other work (the setup's, or work outside the pane) is not shown: the
/// last list stays, or the card keeps loading, and the next poll reads again.
@MainActor
final class DataCoreDevicePaneWork {
    private(set) var devices: DataCoreDeviceListing = .loading {
        willSet { willChange() }
    }
    private(set) var requests: [Phi_Host_V1_PendingJoinRequest] = [] {
        willSet { willChange() }
    }
    /// A list read that the core answered `busy`: the next poll reads again.
    private(set) var devicesOwed = false
    /// Called before `devices` or `requests` change (the pane's
    /// `objectWillChange`).
    var willChange: () -> Void = {}
    /// Takes each answer of the request list: another device's request to
    /// start sync over (core ABI 1.61) comes with it, apart from `requests`,
    /// and `DataCoreStartOverCenter` keeps it.
    var listed: (Phi_Host_V1_JoinRequests) -> Void = { _ in }
    /// The works of the bound account's mount.
    var works = DataCoreKeyServiceWorks()
    private var generation = 0

    init() {}

    /// Runs `work` after every work that was given before it has ended.
    func run<T: Sendable>(_ work: @escaping @MainActor () async -> T) async -> T {
        await works.run(work)
    }

    /// Another account (or none) is bound: what was read is dropped, and the
    /// answer of a read that still runs is not taken.
    func reset() {
        generation += 1
        devicesOwed = false
        if devices != .loading { devices = .loading }
        if !requests.isEmpty { requests = [] }
    }

    /// Reads the account's devices. A list already shown stays while the read
    /// runs.
    func refreshDevices(_ source: DataCoreDevicePaneSource) async {
        let generation = generation
        switch devices {
        case .listed, .loading: break
        case .notSignedIn, .unavailable: devices = .loading
        }
        let answer = await run { await source.listDevices() }
        guard generation == self.generation else { return }
        guard let answer else {
            devicesOwed = false
            devices = .unavailable
            return
        }
        switch answer.outcome {
        case .listed:
            devicesOwed = false
            devices = .listed(answer.devices)
        case .notSignedIn:
            devicesOwed = false
            devices = .notSignedIn
        // Nothing was read: what the card shows stays, and the next poll reads.
        case .busy:
            devicesOwed = true
        case .unavailable, .unspecified, .UNRECOGNIZED(_):
            devicesOwed = false
            devices = .unavailable
        }
    }

    /// Reads the waiting requests; none while this Mac cannot approve
    /// (`mayApprove` false: its sync is not ready).
    func refreshRequests(_ source: DataCoreDevicePaneSource?, mayApprove: Bool) async {
        guard mayApprove, let source else {
            if !requests.isEmpty { requests = [] }
            return
        }
        let generation = generation
        let answer = await run { await source.listJoinRequests() }
        guard generation == self.generation, let answer else { return }
        listed(answer)
        switch answer.outcome {
        case .listed:
            if requests != answer.requests { requests = answer.requests }
        case .notSignedIn:
            if !requests.isEmpty { requests = [] }
        // Unanswered or busy: the rows stay until the next read.
        case .unavailable, .busy, .unspecified, .UNRECOGNIZED(_): break
        }
    }

    /// One tick of the pane's poll: a list read that met other work again,
    /// then the waiting requests.
    func poll(_ source: DataCoreDevicePaneSource?, mayApprove: Bool) async {
        if devicesOwed, let source { await refreshDevices(source) }
        await refreshRequests(source, mayApprove: mayApprove)
    }
}

/// What the user is told after answering another device's
/// request to start sync over (core ABI 1.61; the development line's
/// `SyncResetAnswerOutcome` at `3d5863f2`). The approval is the request's
/// join request approved with the code that the user compared; the decline is
/// the core's own route for the request.
enum DataCoreStartOverAnswer: Equatable, Sendable {
    /// That device joins instead, and nothing is deleted.
    case approved
    /// Declined: somebody else may have signed in to the account, and the
    /// user is warned so.
    case declined
    /// The answer did not go through, or the request no longer waits; the
    /// alert says why with the outcome's text (`DataCoreJoinRequestText`).
    case failed(Phi_Host_V1_JoinRequestDecisionOutcome?)

    /// The answer of an approval or a decline. A request that no longer
    /// waits reads as expired, as on the development line ("That request
    /// already expired.").
    static func of(_ outcome: Phi_Host_V1_JoinRequestDecisionOutcome?) -> DataCoreStartOverAnswer {
        switch outcome {
        case .approved?: .approved
        case .declinedStartOver?, .denied?: .declined
        case .alreadyResolved?: .failed(.expired)
        default: .failed(outcome)
        }
    }
}
