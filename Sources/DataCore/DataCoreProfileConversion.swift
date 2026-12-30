// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore

/// A user's Profile that becomes a Profile of the agents through the core
/// (core ABI 1.71, `MakeProfileDeviceOnly`; docs/phi-data-core.md,
/// "Device-only Profiles"). The core takes the Profile out of the account
/// when it is in it and the user confirmed, and keeps it device-only; the
/// app then writes its own agent mark (`PhiPreferences.AgentSpaces`), which
/// every later native list carries as `NativeProfile.device_only`.

/// The one work of the conversion (`AccountSession`).
protocol DataCoreProfileConversionWorks: AnyObject, Sendable {
    func makeProfileDeviceOnly(profile: String, removeFromAccount: Bool) async throws
        -> Phi_Host_V1_ProfileDeviceOnly
}

extension AccountSession: DataCoreProfileConversionWorks {}

/// A first-in-first-out lock of one mount over the native Profile list that
/// the app gives the core. Each answer that carries the list (the effects
/// `observeProfiles`, `checkProfileNames` and `compareProfileNames`) holds it
/// from the read of the list until the answer is handed to the core
/// (`DataCoreEffects`), and the conversion holds it from sending
/// `MakeProfileDeviceOnly` until the app's mark is written. So no list that
/// was read before the mark reaches the core between the command's answer
/// and the mark: a list either reached the core before the command was sent,
/// or it is read after the mark and carries it.
///
/// It cannot hold a conversion against a list for ever: the core answers
/// `MakeProfileDeviceOnly` in one store transaction that asks nothing of the
/// app, and its worker runs that work while other work waits for an effect
/// (an effect suspends only the work that raised it). A list effect that the
/// core raises while the command is in flight waits here until the mark is
/// written, and the command's answer does not depend on it.
actor DataCoreProfileListGate {
    private var held = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    private func acquire() async {
        guard held else {
            held = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// Hands the lock to the next waiter in order, or frees it.
    private func release() {
        if waiting.isEmpty {
            held = false
        } else {
            waiting.removeFirst().resume()
        }
    }

    /// Runs `body` while this caller holds the lock.
    nonisolated func run<T>(_ body: () async -> T) async -> T {
        await acquire()
        let result = await body()
        await release()
        return result
    }
}

enum DataCoreProfileConversion {
    /// The refusals that `ProfileManager.setProfileAgentOnly` answers, with
    /// the strings of the Mac development line, which Settings and the
    /// agents read.
    enum Refusal: String, Equatable, Sendable {
        case unknownProfile = "unknown_profile"
        case defaultProfile = "default_profile"
        case profileInUse = "profile_in_use"
        case profileSyncing = "profile_syncing"
        case profileSynced = "profile_synced"
        case syncRecordFailed = "sync_record_failed"
    }

    enum Result: Equatable, Sendable {
        /// The store keeps the Profile device-only now (`MARKED`, `REMOVED`
        /// or `ALREADY`) and the app's mark is written.
        case converted(Phi_Host_V1_ProfileDeviceOnlyOutcome)
        /// Nothing changed in the store, and no mark was written.
        case refused(Refusal)
    }

    /// Sends `MakeProfileDeviceOnly` and, when the store keeps the Profile
    /// device-only, writes the app's mark with `mark`, both under `gate`. The
    /// caller follows the native Profiles after this returns. Without a
    /// mounted store (`works` or `gate` nil) it refuses with
    /// `profile_syncing` and marks nothing: a mark that the store does not
    /// follow would hide a Profile that may stay in the account.
    static func makeDeviceOnly(profile: String, removeFromAccount: Bool,
                               works: DataCoreProfileConversionWorks?,
                               gate: DataCoreProfileListGate?,
                               mark: @escaping @Sendable () async -> Void) async -> Result {
        guard let works, let gate else { return .refused(.profileSyncing) }
        return await gate.run {
            let answer: Phi_Host_V1_ProfileDeviceOnly
            do {
                answer = try await works.makeProfileDeviceOnly(profile: profile,
                                                               removeFromAccount: removeFromAccount)
            } catch {
                return .refused(.syncRecordFailed)
            }
            let result = Self.result(of: answer)
            if case .converted = result { await mark() }
            return result
        }
    }

    /// The core's answer as the app's (docs/phi-data-core.md, "Device-only
    /// Profiles", the table of the conversion's answers).
    static func result(of answer: Phi_Host_V1_ProfileDeviceOnly) -> Result {
        switch answer.outcome {
        case .already, .marked, .removed:
            return .converted(answer.outcome)
        case .refused:
            return .refused(refusal(answer.refusal))
        case .unspecified, .UNRECOGNIZED:
            return .refused(.syncRecordFailed)
        }
    }

    static func refusal(_ refusal: Phi_Host_V1_ProfileDeviceOnlyRefusal) -> Refusal {
        switch refusal {
        case .notFound, .absent:
            return .unknownProfile
        case .defaultProfile:
            return .defaultProfile
        case .inUse, .deletionOpen:
            return .profileInUse
        case .inAccount:
            return .profileSynced
        case .syncPending, .setupOpen, .cleanupPending, .renameOpen, .notEnrolled:
            return .profileSyncing
        case .unspecified, .UNRECOGNIZED:
            return .syncRecordFailed
        }
    }

    /// The check of the way back to a user's Profile that only the core can
    /// make: while the store still sends the tombstone of the account Profile
    /// that the Profile left (`ProfileRow.leaving_account`), the change would
    /// wait in the store while the app showed the Profile, so it is refused
    /// with `profile_syncing` before the mark is dropped. A Profile that the
    /// store does not list, or no mounted store, passes: the store follows
    /// the next list by its own rules.
    static func backToUserRefusal(_ row: DataCoreProfileValue?) -> Refusal? {
        row?.leavingAccount == true ? .profileSyncing : nil
    }
}
