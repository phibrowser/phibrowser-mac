// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if !PHI_OSS_BUILD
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
/// each answer runs in a task of its own. It logs no token, body or key.
final class DataCoreEffects: @unchecked Sendable {
    private weak var answers: DataCoreEffectAnswers?
    private let endpoint: DataCoreEndpoint
    private let transport: DataCoreHTTPTransport
    private let deviceKeys: DataCoreDeviceKeySource
    private let streams: DataCoreStreams
    private let profiles: DataCoreProfiles?
    private let spaces: DataCoreSpaceEffects?

    /// Without `profiles` the Profile effects are declined, and without
    /// `spaces` the Space effects.
    init(answers: DataCoreEffectAnswers,
         endpoint: DataCoreEndpoint,
         transport: DataCoreHTTPTransport,
         deviceKeys: DataCoreDeviceKeySource,
         streamTransport: DataCoreStreamTransport,
         profiles: DataCoreProfiles? = nil,
         spaces: DataCoreSpaceEffects? = nil) {
        self.answers = answers
        self.endpoint = endpoint
        self.transport = transport
        self.deviceKeys = deviceKeys
        self.profiles = profiles
        self.spaces = spaces
        streams = DataCoreStreams(answers: answers, endpoint: endpoint, transport: streamTransport)
    }

    /// Takes one effect of the session. It returns at once.
    func handle(_ effect: Phi_Host_V1_Effect) {
        guard let answers else { return }
        switch effect.kind {
        case .http?:
            let endpoint = endpoint
            let transport = transport
            Task.detached {
                let completion = await DataCoreHTTP.answer(effect, endpoint: endpoint, transport: transport)
                try? answers.completeEffect(completion)
            }
        case .readDeviceKey?, .createDeviceKey?:
            let deviceKeys = deviceKeys
            Task.detached {
                DataCoreDeviceKey.answer(effect, source: deviceKeys, answers: answers)
            }
        case .openInvalidationStream?:
            streams.open(effect)
        case _ where DataCoreProfiles.handles(effect):
            guard let profiles else {
                try? answers.completeEffect(effect.declined())
                return
            }
            Task.detached {
                let completion = await profiles.answer(effect)
                try? answers.completeEffect(completion)
            }
        case _ where DataCoreSpaceEffects.handles(effect):
            guard let spaces else {
                try? answers.completeEffect(effect.declined())
                return
            }
            Task.detached {
                let completion = await spaces.answer(effect)
                try? answers.completeEffect(completion)
            }
        default:
            // No executor yet: the work that asked fails without waiting.
            try? answers.completeEffect(effect.declined())
        }
    }

    /// The core closed the stream that this effect token opened.
    func streamClosed(_ stream: Phi_Host_V1_EffectToken) {
        streams.close(stream)
    }

    /// The session closes: its stream ends with it.
    func closeStreams() {
        streams.closeAll()
    }
}
#endif
