// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if !PHI_OSS_BUILD
import Foundation
import PhiDataCore

/// Where the core's hints for Chromium's own sync go. The app's one is
/// `DataCoreAppChromiumHints`, over the bridge's `notifyPhiSyncInvalidation`;
/// a test brings a fake.
protocol DataCoreChromiumHintSink: Sendable {
    /// Whether the signed-in account is the mount's.
    func isCurrent(accountID: String) async -> Bool
    /// One call of `notifyPhiSyncInvalidation`. `userInitiated` is nil for
    /// the four-argument form; true asks for the five-argument form, which
    /// the sink replaces with the four-argument one when the framework has
    /// no such selector.
    func notify(accountID: String, profile: String, dataTypes: [UInt32],
                excludingClient: String, userInitiated: Bool?) async
}

/// Passes the core's hints for Chromium's own sync on as the legacy
/// coordinator does (`PhiChromiumCoordinator.swift`, the `pull` of
/// `PhiSyncInvalidationCoordinator`): a catch-up is one call for every
/// Profile, with "the user asked" when it is so; a hint is one call per
/// Profile of the account. The legacy coordinator and this path must never
/// both tell Chromium for one account (docs/phi-data-core.md).
enum DataCoreChromiumHints {
    static func forward(_ invalidation: Phi_Host_V1_ChromiumInvalidation, accountID: String,
                        sink: DataCoreChromiumHintSink) async {
        guard await sink.isCurrent(accountID: accountID) else { return }
        switch invalidation.hints {
        case .catchUp(let catchUp)?:
            await sink.notify(accountID: accountID, profile: "", dataTypes: [], excludingClient: "",
                              userInitiated: catchUp.userInitiated ? true : nil)
        case .profiles(let hints)?:
            for hint in hints.profiles {
                await sink.notify(accountID: accountID, profile: hint.profile,
                                  dataTypes: hint.dataTypes.map(\.id),
                                  excludingClient: hint.excludingClient, userInitiated: nil)
            }
        case nil:
            return
        }
    }
}

/// Forwards the hints of one mount in the order in which they came, one at a
/// time, from the session's event thread, which it never blocks.
final class DataCoreChromiumHintForwarder: Sendable {
    private let continuation: AsyncStream<Phi_Host_V1_ChromiumInvalidation>.Continuation

    init(accountID: String, sink: DataCoreChromiumHintSink) {
        let (stream, continuation) = AsyncStream<Phi_Host_V1_ChromiumInvalidation>.makeStream()
        self.continuation = continuation
        Task.detached {
            for await invalidation in stream {
                await DataCoreChromiumHints.forward(invalidation, accountID: accountID, sink: sink)
            }
        }
    }

    func take(_ invalidation: Phi_Host_V1_ChromiumInvalidation) {
        continuation.yield(invalidation)
    }

    /// The mount ends: no further hint is taken. One that waits still goes
    /// through the gate of the signed-in account.
    func finish() {
        continuation.finish()
    }
}
#endif
