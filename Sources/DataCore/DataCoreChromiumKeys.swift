// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore

/// The core's work that hands out a Profile's Chromium sync passphrase
/// (`AccountSession.chromiumPassphrase`, ABI 1.39). A protocol so that the
/// hostless witnesses can script the answers.
protocol DataCorePassphraseSource: AnyObject, Sendable {
    @discardableResult
    func chromiumPassphrase(profile: String, use: (UnsafeRawBufferPointer) throws -> Void) async throws
        -> Phi_Host_V1_ChromiumPassphrase
}

extension AccountSession: DataCorePassphraseSource {}

/// The Chromium sync passphrases that the app may hold for one account's
/// mount (docs/phi-data-core.md, "The Chromium passphrase (step A6)").
/// Chromium asks for a Profile's passphrase synchronously on its UI thread
/// (`getPhiProfileSyncInfo`), so the app keeps, in memory only, the
/// passphrase of each Profile that the core answered `ready` for, with the
/// Profile of the account from the same answer, as the legacy key layer kept
/// its resolved keys. A refresh asks the core again for every Profile of
/// the device and every Profile held: a `ready` answer replaces the entry,
/// any other answer (and a failed ask) removes it. `dropAll` removes every
/// entry and makes the answers of a refresh that is still running count for
/// nothing. A change of what is held is told through `notify`, which tells
/// Chromium as the legacy layer did. No passphrase reaches a log, the
/// defaults, a file or telemetry: the notes name the Profile and the
/// answer only. Any thread.
final class DataCoreChromiumKeys: @unchecked Sendable {
    struct Info: Equatable, Sendable {
        /// The Profile of the account (its UUID) that Chromium's sync of the
        /// Profile belongs to.
        let accountProfile: String
        let passphrase: String
    }

    private let lock = NSLock()
    private var held: [String: Info] = [:]
    private var epoch = 0
    private var tail: Task<Void, Never>?
    private let notify: @Sendable () -> Void
    private let note: @Sendable (String) -> Void

    init(notify: @escaping @Sendable () -> Void, note: @escaping @Sendable (String) -> Void = { _ in }) {
        self.notify = notify
        self.note = note
    }

    /// The held passphrase of `profile`: a dictionary read, for Chromium's
    /// synchronous ask.
    func info(for profile: String) -> Info? {
        lock.withLock { held[profile] }
    }

    /// The Profiles whose passphrase is held.
    var heldProfiles: Set<String> {
        lock.withLock { Set(held.keys) }
    }

    /// Asks the core again for each Profile of `profiles` and each Profile
    /// held, after any refresh that runs. `profiles` is read on the main
    /// actor (the read model's Profiles).
    @discardableResult
    func refresh(_ source: DataCorePassphraseSource,
                 profiles: @escaping @MainActor @Sendable () -> [String]) -> Task<Void, Never> {
        lock.withLock {
            let previous = tail
            let started = epoch
            let task = Task { [weak self] in
                await previous?.value
                let listed = await MainActor.run { profiles() }
                await self?.ask(source, profiles: listed, epoch: started)
            }
            tail = task
            return task
        }
    }

    /// The mount closed, the user signed out or the account changed:
    /// nothing is held any more, and a refresh that still runs changes
    /// nothing.
    func dropAll() {
        let hadAny = lock.withLock { () -> Bool in
            epoch += 1
            let hadAny = !held.isEmpty
            held.removeAll()
            return hadAny
        }
        if hadAny { notify() }
    }

    private func ask(_ source: DataCorePassphraseSource, profiles: [String], epoch started: Int) async {
        let asked = Set(profiles).union(heldProfiles).sorted()
        for profile in asked {
            guard lock.withLock({ epoch == started }) else { return }
            var secret: String?
            var answer: Phi_Host_V1_ChromiumPassphrase?
            do {
                answer = try await source.chromiumPassphrase(profile: profile) { bytes in
                    secret = String(decoding: bytes, as: UTF8.self)
                }
            } catch {
                note("[DataCoreChromiumKeys] \(profile): ask failed (\(type(of: error)))")
            }
            let changed = lock.withLock { () -> Bool in
                guard epoch == started else { return false }
                let before = held[profile]
                if let answer, answer.outcome == .ready, let secret, !secret.isEmpty, !answer.accountProfile.isEmpty {
                    held[profile] = Info(accountProfile: answer.accountProfile, passphrase: secret)
                } else {
                    held[profile] = nil
                }
                return held[profile] != before
            }
            secret = nil
            if let answer { note("[DataCoreChromiumKeys] \(profile): \(Self.name(answer.outcome))") }
            if changed { notify() }
        }
    }

    /// The answer's name for the log; never the passphrase.
    static func name(_ outcome: Phi_Host_V1_ChromiumPassphraseOutcome) -> String {
        switch outcome {
        case .ready: "ready"
        case .locked: "locked"
        case .withdrawn: "withdrawn"
        case .unmapped: "unmapped"
        case .notEligible: "notEligible"
        case .unspecified: "unspecified"
        case .UNRECOGNIZED(let value): "unrecognized(\(value))"
        }
    }
}
