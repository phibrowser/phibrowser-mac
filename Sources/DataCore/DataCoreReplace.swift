// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore

/// "Use your account's data" at the pairing (core ABI 1.44,
/// docs/phi-data-core.md, "Use your account's data"): the offer from the
/// core's preview, the host duties before the work, the app's record of the
/// work and its resume.

/// The app's own durable record of a replace of this account's store, in the
/// account's core directory (`core/pairing-replace.json`): the operation and
/// the Profiles that the work names (the core's rule (e): the same two again
/// resume it, also after a restart), and whether the core answered
/// `REPLACED`, after which the pairing that follows takes the replace's
/// choices (open point 27 (d)). It holds nothing secret. Any thread.
final class DataCoreReplaceRecord: @unchecked Sendable {
    struct Contents: Codable, Equatable, Sendable {
        var operation: UUID
        var profiles: [String]
        /// The core answered `REPLACED`: the data is replaced and the native
        /// Profiles are gone. Until then the same work is sent again.
        var replaced: Bool
    }

    static let fileName = "pairing-replace.json"

    private let lock = NSLock()
    let fileURL: URL

    init(fileURL: URL) { self.fileURL = fileURL }

    /// The record, or nil when there is none.
    func read() throws -> Contents? {
        try lock.withLock {
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
            return try JSONDecoder().decode(Contents.self, from: Data(contentsOf: fileURL))
        }
    }

    func write(_ contents: Contents) throws {
        try lock.withLock {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try JSONEncoder().encode(contents).write(to: fileURL, options: .atomic)
        }
    }

    func remove() throws {
        try lock.withLock {
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
            try FileManager.default.removeItem(at: fileURL)
        }
    }
}

/// The two works of the replace (`AccountSession`, ABI 1.44).
protocol DataCoreReplaceWorks: AnyObject, Sendable {
    func previewReplace() async throws -> Phi_Host_V1_ReplacePreview
    func replaceLocalData(operation: UUID, removing profiles: [String]) async throws -> Phi_Host_V1_LocalReplacement
}

extension AccountSession: DataCoreReplaceWorks {}

/// Sends the work that the record names and keeps the record truthful to the
/// answer: `REPLACED` marks it replaced; `PROFILES_REMAIN`, `BUSY`, an answer
/// this app does not know and a work that did not complete keep it, so that
/// the same work goes again; `PAIRED` and every answer that says that nothing
/// changed (no receipt holds this operation) remove it.
enum DataCoreReplaceWork {
    static func send(_ contents: DataCoreReplaceRecord.Contents, works: DataCoreReplaceWorks,
                     record: DataCoreReplaceRecord) async throws -> Phi_Host_V1_LocalReplacement {
        let answer = try await works.replaceLocalData(operation: contents.operation, removing: contents.profiles)
        switch answer.outcome {
        case .replaced:
            var replaced = contents
            replaced.replaced = true
            try record.write(replaced)
        case .profilesRemain, .busy, .unspecified, .UNRECOGNIZED(_):
            break
        case .paired, .nothingReviewed, .accountEmpty, .defaultUnavailable, .history, .pendingWork,
             .importedData, .profileNotDeletable, .operationReused, .planChanged:
            try record.remove()
        }
        return answer
    }

    /// At a mount: a work that the record keeps and that the core has not
    /// answered `REPLACED` for is sent again, so that the removal of its
    /// native Profiles goes on without the setup sheet. Nil when nothing was
    /// sent or the work did not complete.
    static func resume(works: DataCoreReplaceWorks, record: DataCoreReplaceRecord,
                       note: (String) -> Void = { _ in }) async -> Phi_Host_V1_LocalReplacementOutcome? {
        let contents: DataCoreReplaceRecord.Contents
        do {
            guard let read = try record.read(), !read.replaced else { return nil }
            contents = read
        } catch {
            note("[DataCoreReplace] the record cannot be read: \(type(of: error))")
            return nil
        }
        do {
            let answer = try await send(contents, works: works, record: record)
            note("[DataCoreReplace] resumed at the mount: \(answer.outcome)")
            return answer.outcome
        } catch {
            note("[DataCoreReplace] the resumed work failed: \(type(of: error))")
            return nil
        }
    }
}

/// What the method and the confirmation pages show: the core's plan and the
/// names of the Profiles that it removes, from the review that waits.
struct DataCoreReplaceOffer: Equatable, Sendable {
    let plan: Phi_Host_V1_ReplacePlan
    /// The names of `plan.removedProfiles`, in that order, as this Mac shows
    /// them (the review's names; the native ID when the review has none).
    let removedNames: [String]

    /// Whether the replace can start. `DEFAULT_UNAVAILABLE` shows the
    /// confirmation with the legacy note and no Replace.
    var replaceable: Bool { plan.admission == .replaceable }

    /// The offer of the core's preview for this review, or nil when the core
    /// does not admit one (the core's offer rule: an account that holds
    /// nothing) or this Mac holds nothing more than a new installation, as the
    /// legacy method step shows only for a Mac with data.
    static func offered(_ plan: Phi_Host_V1_ReplacePlan, view: Phi_Host_V1_PairingView) -> DataCoreReplaceOffer? {
        guard plan.admission == .replaceable || plan.admission == .defaultUnavailable,
              plan.device.holdsData else { return nil }
        let names = plan.removedProfiles.map { id in
            view.profiles.first { $0.id == id }.map(\.name).flatMap { $0.isEmpty ? nil : $0 } ?? id
        }
        return DataCoreReplaceOffer(plan: plan, removedNames: names)
    }
}

/// One Space of the store as the host duties see it.
struct DataCoreReplaceSpace: Equatable, Sendable {
    let id: String
    let profile: String
    /// An agent Space (ephemeral or persistent), by the app's predicate.
    let agent: Bool
}

/// What the host duties need of the app (the core's contract,
/// docs/reset-flows.md, "Host side": imports, agent tasks and the windows of
/// the affected Spaces and Profiles before the call). The app's one is
/// `DataCoreAppReplaceHost`; a test brings a fake.
protocol DataCoreReplaceHost: Sendable {
    /// The ID of the Space that the replace seeds anew (`default-space`).
    var defaultSpace: String { get }
    /// Whether the windows are this mount's.
    func isCurrent() async -> Bool
    /// Whether an import into a Space of the account runs; nil when the app
    /// cannot say.
    func importing() async -> Bool?
    /// The Spaces of the store, nil when they are not loaded.
    func spaces() async -> [DataCoreReplaceSpace]?
    /// Whether an agent task runs in one of the Spaces or in a Space of one of
    /// the Profiles; nil when the app cannot say.
    func agentTaskRuns(spaces: Set<String>, profiles: Set<String>) async -> Bool?
    /// Takes every window off the Space, retreating to `target`, and drops
    /// its parked windows. Whether every retreat succeeded.
    func takeWindowsOff(_ space: String, retreatingTo target: String) async -> Bool
    /// Whether a window shows the Space or can return to it; nil when the app
    /// cannot say.
    func showsSpace(_ space: String) async -> Bool?
}

/// Why the replace was not sent, or what the core refused. Nothing changed.
enum DataCoreReplaceRefusal: Equatable, Sendable {
    /// The windows are not this mount's (another account is signed in).
    case notCurrent
    /// An import runs.
    case importing
    /// An agent task runs in a Space that the replace removes.
    case agentRunning
    /// The Space that stays for the windows is missing or belongs to a
    /// Profile that the replace removes (the legacy client rebinds it; this
    /// branch cannot).
    case defaultSpace
    /// A window of a Space that the replace removes could not be closed.
    case windowsStayed
    /// The app cannot tell whether an import or an agent runs, or which
    /// Spaces the store holds.
    case unknown
    /// The core: a pairing was begun or the store synced.
    case history
    /// The core: work of the store is unfinished.
    case pendingWork
    /// The core: the store holds data imported from the earlier client.
    case importedData
    /// The core: a Profile to remove is being deleted or not held.
    case profileNotDeletable
}

/// The host duties before `replaceLocalData`, in the order the legacy client
/// checks them: the windows are the mount's, no import runs, no agent task
/// runs in a Space that goes, the Space that stays exists on a Profile that
/// stays, and every window of a Space that goes is closed. The Spaces that go
/// are every Space of the store but the agent Spaces of the Profiles that
/// stay (the core keeps those). The windows of the default Space stay: every
/// window retreats to it, as the legacy replace keeps that Space and its
/// windows; the core seeds it anew under the same ID.
enum DataCoreReplaceDuties {
    static let deadline: Duration = DataCoreSpaceEffects.hideDeadline

    /// The Spaces that the replace removes, in the store's order.
    static func removed(_ spaces: [DataCoreReplaceSpace], removing profiles: Set<String>) -> [DataCoreReplaceSpace] {
        spaces.filter { !$0.agent || profiles.contains($0.profile) }
    }

    /// Nil when every duty is met; the refusal otherwise.
    static func perform(_ host: DataCoreReplaceHost, removing profiles: [String],
                        deadline: Duration = deadline) async -> DataCoreReplaceRefusal? {
        let removing = Set(profiles)
        guard await host.isCurrent() else { return .notCurrent }
        switch await host.importing() {
        case true?: return .importing
        case nil: return .unknown
        case false?: break
        }
        guard let spaces = await host.spaces() else { return .unknown }
        let going = removed(spaces, removing: removing)
        switch await host.agentTaskRuns(spaces: Set(going.map(\.id)), profiles: removing) {
        case true?: return .agentRunning
        case nil: return .unknown
        case false?: break
        }
        let stays = host.defaultSpace
        guard let kept = spaces.first(where: { $0.id == stays }), !removing.contains(kept.profile) else {
            return .defaultSpace
        }
        for space in going where space.id != stays {
            let id = space.id
            let finished = await DataCoreSpaceEffects.within(deadline) { await host.takeWindowsOff(id, retreatingTo: stays) }
            guard finished == true, await host.showsSpace(id) == false else { return .windowsStayed }
        }
        return nil
    }
}

/// What the setup flow needs for the replace. Without it the flow offers no
/// replace.
struct DataCoreReplaceContext: Sendable {
    let host: DataCoreReplaceHost
    let record: DataCoreReplaceRecord
}
