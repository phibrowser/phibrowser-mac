// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore

/// What the effect executors need of a mounted session: the answers to an
/// effect, the device key's secret call, and the body of the invalidation
/// stream. `AccountSession` is one; a test can bring its own.
protocol DataCoreEffectAnswers: AnyObject, Sendable {
    func completeEffect(_ completion: Phi_Host_V1_EffectCompletion) throws
    func completeEffect(_ effect: Phi_Host_V1_Effect, deviceKey: UnsafeRawBufferPointer) throws
    func streamBytes(stream: Phi_Host_V1_EffectToken, data: Data) async throws
        -> Phi_Host_V1_StreamDeliveryOutcome
    func streamEnded(stream: Phi_Host_V1_EffectToken) async throws
        -> Phi_Host_V1_StreamDeliveryOutcome
}

extension AccountSession: DataCoreEffectAnswers {}

/// Answers the effects of one mounted session (docs/phi-data-core.md).
///
/// It answers the requests to the sync service, the device key, the
/// invalidation stream, the native Profiles (`DataCoreProfiles`) and the
/// windows of a Space (`DataCoreSpaceEffects`). An effect without an
/// executor is declined. It never blocks the thread that hands it an effect:
/// each answer runs in a task of its own. It logs no token, body or key:
/// `note` takes one line per answered effect with its kind and the time the
/// answer took (a request also its method, its path without the query and
/// its status), which is what tells a slow round's wait apart in the log.
final class DataCoreEffects: @unchecked Sendable {
    private weak var answers: DataCoreEffectAnswers?
    private let endpoint: DataCoreEndpoint
    private let transport: DataCoreHTTPTransport
    private let deviceKeys: DataCoreDeviceKeySource
    private let streams: DataCoreStreams
    private let profiles: DataCoreProfiles?
    private let spaces: DataCoreSpaceEffects?
    private let cleanup: DataCoreCleanupEffects?
    private let deletion: DataCoreAccountDeletionEffects?
    private let tally: DataCoreEffectTally?
    private let cleanupStep: (@Sendable (DataCoreCleanupStep) async -> Void)?
    private let note: (@Sendable (String) -> Void)?

    /// Without `profiles` the Profile effects are declined, without `spaces`
    /// the Space effects, without `cleanup` the three effects of the
    /// removal, the reset and the reconfiguration (ABI 1.43), and without
    /// `deletion` the two effects of the account deletion (ABI 1.50).
    /// `tally` counts the cleanup steps handed to the app and the device-key
    /// effects answered unavailable (`DataCoreCleanupWork`). `cleanupStep`
    /// hears of each cleanup step before the app begins it, and of a replaced
    /// device key before the core does (`DataCoreCleanupStep`); the step goes
    /// on when it returns, whatever it did.
    init(answers: DataCoreEffectAnswers,
         endpoint: DataCoreEndpoint,
         transport: DataCoreHTTPTransport,
         deviceKeys: DataCoreDeviceKeySource,
         streamTransport: DataCoreStreamTransport,
         profiles: DataCoreProfiles? = nil,
         spaces: DataCoreSpaceEffects? = nil,
         cleanup: DataCoreCleanupEffects? = nil,
         deletion: DataCoreAccountDeletionEffects? = nil,
         tally: DataCoreEffectTally? = nil,
         cleanupStep: (@Sendable (DataCoreCleanupStep) async -> Void)? = nil,
         note: (@Sendable (String) -> Void)? = nil) {
        self.answers = answers
        self.endpoint = endpoint
        self.transport = transport
        self.deviceKeys = deviceKeys
        self.profiles = profiles
        self.spaces = spaces
        self.cleanup = cleanup
        self.deletion = deletion
        self.tally = tally
        self.cleanupStep = cleanupStep
        self.note = note
        streams = DataCoreStreams(answers: answers, endpoint: endpoint, transport: streamTransport)
    }

    /// Takes one effect of the session. It returns at once.
    func handle(_ effect: Phi_Host_V1_Effect) {
        guard let answers else { return }
        let note = note
        let asked = DispatchTime.now()
        // Before anything answers it, so that the work that issued it sees it.
        tally?.handed(effect)
        let cleanupStep = cleanupStep
        let beginning = DataCoreCleanupStep(beginning: effect)
        switch effect.kind {
        case .http?:
            let endpoint = endpoint
            let transport = transport
            Task.detached {
                if let beginning { await cleanupStep?(beginning) }
                let completion = await DataCoreHTTP.answer(effect, endpoint: endpoint, transport: transport,
                                                           note: note)
                try? answers.completeEffect(completion)
            }
        case .readDeviceKey?, .createDeviceKey?:
            let deviceKeys = deviceKeys
            let tally = tally
            Task.detached {
                DataCoreDeviceKey.answer(effect, source: deviceKeys, answers: answers,
                                         answeredUnavailable: { tally?.answeredDeviceKeyUnavailable() })
                note?(Self.timing("device key", asked))
            }
        case .openInvalidationStream?:
            streams.open(effect)
        case _ where DataCoreProfiles.handles(effect):
            guard let profiles else {
                try? answers.completeEffect(effect.declined())
                return
            }
            Task.detached {
                if DataCoreProfiles.carriesNativeList(effect) {
                    // From the read of the list until the core has the
                    // answer (`DataCoreProfileListGate`).
                    await profiles.listGate.run {
                        let completion = await profiles.answer(effect)
                        try? answers.completeEffect(completion)
                    }
                } else {
                    let completion = await profiles.answer(effect)
                    try? answers.completeEffect(completion)
                }
                note?(Self.timing(Self.profileEffect(effect), asked))
            }
        case _ where DataCoreSpaceEffects.handles(effect):
            guard let spaces else {
                try? answers.completeEffect(effect.declined())
                return
            }
            Task.detached {
                let completion = await spaces.answer(effect)
                try? answers.completeEffect(completion)
                note?(Self.timing("Space windows", asked))
            }
        case _ where DataCoreCleanupEffects.handles(effect):
            guard let cleanup else {
                try? answers.completeEffect(effect.declined())
                return
            }
            Task.detached {
                if let beginning { await cleanupStep?(beginning) }
                let completion = cleanup.answer(effect)
                if let ending = DataCoreCleanupStep(ending: effect, with: completion) { await cleanupStep?(ending) }
                try? answers.completeEffect(completion)
            }
        case _ where DataCoreAccountDeletionEffects.handles(effect):
            guard let deletion else {
                try? answers.completeEffect(effect.declined())
                return
            }
            Task.detached {
                try? answers.completeEffect(deletion.answer(effect))
            }
        default:
            // No executor yet: the work that asked fails without waiting.
            try? answers.completeEffect(effect.declined())
        }
    }

    /// The log line of an answered effect: its kind and the whole
    /// milliseconds since the app took it.
    static func timing(_ kind: String, _ asked: DispatchTime) -> String {
        "effect \(kind) answered after \(DataCoreTiming.milliseconds(asked, DispatchTime.now())) ms"
    }

    /// The native Profile list by its name, as a round waits for it; the
    /// other Profile effects under one name.
    static func profileEffect(_ effect: Phi_Host_V1_Effect) -> String {
        if case .observeProfiles? = effect.kind { return "native Profile list" }
        return "Profile"
    }

    /// The core closed the stream that this effect token opened.
    func streamClosed(_ stream: Phi_Host_V1_EffectToken) {
        streams.close(stream)
    }

    /// Whether the invalidation stream is open now.
    var streamIsOpen: Bool { streams.isOpen }

    /// The session closes: its stream ends with it.
    func closeStreams() {
        streams.closeAll()
    }
}
/// The effect handler that `AccountSession.open(_:onEffect:)` takes before
/// the session's event thread starts (ABI 1.36), for executors that need the
/// session to answer: an effect that comes before `attach` waits here, in its
/// order, and goes to the executors when they are attached, so the mount's
/// first ask (its native Profile list, right after `Ready`) is answered at
/// once instead of being declined. Any thread; it never waits.
final class DataCoreEffectRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (Phi_Host_V1_Effect) -> Void)?
    private var waiting: [Phi_Host_V1_Effect] = []

    init() {}

    func handle(_ effect: Phi_Host_V1_Effect) {
        let target = lock.withLock { () -> (@Sendable (Phi_Host_V1_Effect) -> Void)? in
            guard let handler else {
                waiting.append(effect)
                return nil
            }
            return handler
        }
        target?(effect)
    }

    /// Attaches the executors and hands them every effect that waited.
    func attach(_ handler: @escaping @Sendable (Phi_Host_V1_Effect) -> Void) {
        let waited = lock.withLock { () -> [Phi_Host_V1_Effect] in
            self.handler = handler
            defer { waiting = [] }
            return waiting
        }
        waited.forEach(handler)
    }
}
