// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import PhiDataCore

/// The user's deletion of a Profile on the core (step R5, core ABI 1.45,
/// docs/phi-data-core.md, "The user's deletion of a Profile (R5)"): the
/// preview for the one confirmation, the work under an operation that the
/// app's record keeps until the answer, and the resume at every mount.

/// The three works of the deletion (`AccountSession`).
protocol DataCoreProfileDeletionWorks: AnyObject, Sendable {
    func previewProfileDeletion(profile: String) async throws -> Phi_Host_V1_ProfileDeletionPreview
    func deleteLocalProfile(operation: UUID, profile: String, spaces: [String]) async throws
        -> Phi_Host_V1_LocalProfileDeletion
    func listProfileDeletions() async throws -> [Phi_Host_V1_OpenProfileDeletion]
}

extension AccountSession: DataCoreProfileDeletionWorks {}

/// The app's durable record of the deletions it sent, in the account's core
/// directory (`core/profile-deletions.json`): per Profile the operation and the
/// Spaces that the user confirmed, written before the work and removed when
/// the core's answer ends the work (`DELETED`, `REFUSED`, `NOT_DELETED`,
/// `OPERATION_REUSED`). An answer that leaves the deletion open
/// (`UNRESOLVED`, `UNAVAILABLE`, a work that threw) keeps it, so that the same
/// work goes again. It holds nothing secret. Any thread.
final class DataCoreProfileDeletionRecord: @unchecked Sendable {
    struct Entry: Codable, Equatable, Sendable {
        var profile: String
        var operation: UUID
        var spaces: [String]
    }

    struct Contents: Codable, Equatable, Sendable {
        var entries: [Entry] = []
    }

    static let fileName = "profile-deletions.json"

    private let lock = NSLock()
    let fileURL: URL

    init(fileURL: URL) { self.fileURL = fileURL }

    func read() throws -> Contents {
        try lock.withLock { try load() }
    }

    func entry(_ profile: String) throws -> Entry? {
        try read().entries.first { $0.profile == profile }
    }

    func put(_ entry: Entry) throws {
        try update { contents in
            contents.entries.removeAll { $0.profile == entry.profile }
            contents.entries.append(entry)
        }
    }

    func remove(_ profile: String) throws {
        try update { $0.entries.removeAll { $0.profile == profile } }
    }

    private func update(_ change: (inout Contents) -> Void) throws {
        try lock.withLock {
            var contents = try load()
            change(&contents)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try JSONEncoder().encode(contents).write(to: fileURL, options: .atomic)
        }
    }

    private func load() throws -> Contents {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return Contents() }
        return try JSONDecoder().decode(Contents.self, from: Data(contentsOf: fileURL))
    }
}

/// What the app shows after a deletion work.
enum DataCoreProfileDeletionAnswer: Equatable, Sendable {
    case deleted
    /// With the Space of `SPACE_NOT_DELETABLE`.
    case refused(Phi_Host_V1_ProfileDeletionRefusal, space: String?)
    /// A Space whose windows did not leave, or nil when the native Profile
    /// was not deleted.
    case notDeleted(space: String?)
    /// The deletion is still open: Try again sends the same work.
    case unresolved
    case unavailable
    case operationReused
    /// The record could not be written (nothing was sent), or the work threw.
    case failed
}

/// The deletions of one account's mount. Main actor for the published set;
/// the works run off it.
@MainActor
final class DataCoreProfileDeletions: ObservableObject {
    /// The Profiles with an open deletion: listed by the core or kept in the
    /// record. The app shows them as being deleted.
    @Published private(set) var open: Set<String> = []
    let record: DataCoreProfileDeletionRecord
    private let note: (String) -> Void

    init(record: DataCoreProfileDeletionRecord, note: @escaping (String) -> Void = { _ in }) {
        self.record = record
        self.note = note
    }

    /// The preview for the one confirmation.
    nonisolated func preview(_ profile: String, works: DataCoreProfileDeletionWorks) async throws
        -> Phi_Host_V1_ProfileDeletionPreview {
        try await works.previewProfileDeletion(profile: profile)
    }

    /// The operation of a deletion of `profile`: the record's while it keeps
    /// one, the core's listed operation of a prepared or dispatched deletion,
    /// otherwise a new one. A deletion that answered `NOT_DELETED` is no longer
    /// in the record, so a new attempt takes a new operation (the core's
    /// operation of a declined native deletion answers the same again).
    nonisolated static func operation(for profile: String, record: DataCoreProfileDeletionRecord,
                                      open: Phi_Host_V1_OpenProfileDeletion?) throws -> UUID {
        if let kept = try record.entry(profile) { return kept.operation }
        if let open, let listed = uuid(open.operation) { return listed }
        return UUID()
    }

    /// Deletes the Profile with the Spaces that the user confirmed. The record
    /// holds the work before it is sent.
    func delete(_ profile: String, spaces: [String], open: Phi_Host_V1_OpenProfileDeletion?,
                works: DataCoreProfileDeletionWorks) async -> DataCoreProfileDeletionAnswer {
        let entry: DataCoreProfileDeletionRecord.Entry
        do {
            entry = .init(profile: profile, operation: try Self.operation(for: profile, record: record, open: open),
                          spaces: spaces)
            try record.put(entry)
        } catch {
            note("[DataCoreProfileDeletion] the record cannot be written: \(type(of: error))")
            return .failed
        }
        self.open.insert(profile)
        let answer = await Self.send(entry, works: works, record: record, note: note)
        await refresh(works: works)
        return answer
    }

    /// Try again of an open deletion: the record's work again.
    func retry(_ profile: String, works: DataCoreProfileDeletionWorks) async -> DataCoreProfileDeletionAnswer {
        guard let entry = try? record.entry(profile) else { return .failed }
        let answer = await Self.send(entry, works: works, record: record, note: note)
        await refresh(works: works)
        return answer
    }

    /// At a mount: every work that the record keeps is sent again (with the
    /// core's listed operation when the core lists another one), and every
    /// listed deletion that is prepared or dispatched under an operation is
    /// sent with it. A deletion in its Space phase that the record does not
    /// keep stays open until the user deletes the Profile again (its Spaces
    /// need the user's confirmation). Answers what each resumed work answered.
    @discardableResult
    func resume(works: DataCoreProfileDeletionWorks) async -> [String: DataCoreProfileDeletionAnswer] {
        let listed: [Phi_Host_V1_OpenProfileDeletion]
        do {
            listed = try await works.listProfileDeletions()
        } catch {
            note("[DataCoreProfileDeletion] the open deletions cannot be listed: \(type(of: error))")
            return [:]
        }
        var entries = (try? record.read().entries) ?? []
        for open in listed {
            guard let operation = Self.uuid(open.operation) else { continue }
            if let index = entries.firstIndex(where: { $0.profile == open.profile }) {
                entries[index].operation = operation
            } else {
                entries.append(.init(profile: open.profile, operation: operation, spaces: []))
            }
        }
        var answers: [String: DataCoreProfileDeletionAnswer] = [:]
        for entry in entries {
            try? record.put(entry)
            answers[entry.profile] = await Self.send(entry, works: works, record: record, note: note)
        }
        await refresh(works: works)
        return answers
    }

    /// The open deletions again: the core's listing and the record.
    func refresh(works: DataCoreProfileDeletionWorks) async {
        let listed = (try? await works.listProfileDeletions())?.map(\.profile) ?? []
        let kept = ((try? record.read().entries) ?? []).map(\.profile)
        open = Set(listed + kept)
    }

    nonisolated private static func send(_ entry: DataCoreProfileDeletionRecord.Entry,
                                         works: DataCoreProfileDeletionWorks,
                                         record: DataCoreProfileDeletionRecord,
                                         note: (String) -> Void) async -> DataCoreProfileDeletionAnswer {
        let answer: Phi_Host_V1_LocalProfileDeletion
        do {
            answer = try await works.deleteLocalProfile(operation: entry.operation, profile: entry.profile,
                                                        spaces: entry.spaces)
        } catch {
            note("[DataCoreProfileDeletion] the work failed: \(type(of: error))")
            return .failed
        }
        note("[DataCoreProfileDeletion] \(entry.profile): \(answer.outcome)")
        let shown: DataCoreProfileDeletionAnswer
        var ends = true
        switch answer.outcome {
        case .deleted: shown = .deleted
        case .refused: shown = .refused(answer.refusal, space: answer.space.isEmpty ? nil : answer.space)
        case .notDeleted: shown = .notDeleted(space: answer.space.isEmpty ? nil : answer.space)
        case .operationReused: shown = .operationReused
        case .unresolved:
            shown = .unresolved
            ends = false
        case .unavailable:
            shown = .unavailable
            ends = false
        case .unspecified, .UNRECOGNIZED(_):
            shown = .failed
            ends = false
        }
        if ends {
            do { try record.remove(entry.profile) } catch {
                note("[DataCoreProfileDeletion] the record cannot be updated: \(type(of: error))")
            }
        }
        return shown
    }

    nonisolated static func uuid(_ bytes: Data) -> UUID? {
        guard bytes.count == 16 else { return nil }
        return bytes.withUnsafeBytes { raw in UUID(uuid: raw.loadUnaligned(as: uuid_t.self)) }
    }
}

/// The app's wording of the deletion.
enum DataCoreProfileDeletionText {
    /// One line per Space that the deletion removes, and the Profile's own
    /// pinned tabs.
    static func removals(_ preview: Phi_Host_V1_ProfileDeletionPreview) -> [String] {
        var lines = preview.spaces.map { space -> String in
            let parts = [
                count(space.bookmarks, NSLocalizedString("settings.profiles.deleteConfirmation.bookmarks", value: "%lld bookmarks", comment: "Delete-profile confirmation - a count of what a Space or the profile holds; %lld is the number")),
                count(space.folders, NSLocalizedString("settings.profiles.deleteConfirmation.folders", value: "%lld folders", comment: "Delete-profile confirmation - a count of what a Space or the profile holds; %lld is the number")),
                count(space.pins, NSLocalizedString("settings.profiles.deleteConfirmation.pins", value: "%lld pinned tabs", comment: "Delete-profile confirmation - a count of what a Space or the profile holds; %lld is the number")),
                count(space.rules, NSLocalizedString("settings.profiles.deleteConfirmation.rules", value: "%lld URL rules", comment: "Delete-profile confirmation - a count of what a Space or the profile holds; %lld is the number")),
            ].compactMap { $0 }
            let name = space.name.isEmpty ? space.space : space.name
            return parts.isEmpty
                ? String(format: NSLocalizedString("settings.profiles.deleteConfirmation.emptySpace", value: "“%@” (empty)",
                                                   comment: "Delete-profile confirmation - a Space of the profile that holds nothing; %@ is its name"), name)
                : String(format: NSLocalizedString("settings.profiles.deleteConfirmation.space", value: "“%1$@”: %2$@",
                                                   comment: "Delete-profile confirmation - a Space of the profile and what it holds; %1$@ is its name, %2$@ the counts"),
                         name, parts.joined(separator: ", "))
        }
        if let pins = count(preview.profilePins, NSLocalizedString("settings.profiles.deleteConfirmation.profilePins",
                            value: "%lld pinned tabs of the profile", comment: "Delete-profile confirmation - a count of what a Space or the profile holds; %lld is the number")) {
            lines.append(pins)
        }
        return lines
    }

    /// The confirmation's text above the existing browser-data paragraph.
    static func summary(_ preview: Phi_Host_V1_ProfileDeletionPreview) -> String {
        let lines = removals(preview)
        let head = preview.spaces.isEmpty
            ? NSLocalizedString("settings.profiles.deleteConfirmation.noSpaces", value: "This profile has no Spaces.",
                                comment: "Delete-profile confirmation - the profile has no Spaces")
            : NSLocalizedString("settings.profiles.deleteConfirmation.spaces",
                                value: "Its Spaces are deleted first, with everything in them:",
                                comment: "Delete-profile confirmation - lead-in to the list of the profile's Spaces that are deleted")
        var text = ([head] + lines.map { "• " + $0 }).joined(separator: "\n")
        if preview.hasOpen {
            text += "\n\n" + NSLocalizedString("settings.profiles.deleteConfirmation.resume",
                value: "Deleting this profile was started before and isn’t finished. Delete continues it.",
                comment: "Delete-profile confirmation - the profile's deletion is open and the button continues it")
        }
        return text
    }

    /// A count above zero in its format; nil for zero.
    private static func count(_ value: UInt32, _ format: String) -> String? {
        guard value > 0 else { return nil }
        return String.localizedStringWithFormat(format, Int(value))
    }

    /// The message of an answer; nil for `deleted`.
    static func message(_ answer: DataCoreProfileDeletionAnswer, spaceName: (String) -> String) -> String? {
        switch answer {
        case .deleted:
            return nil
        case .refused(let reason, let space):
            return refusal(reason, space: space.map(spaceName))
        case .notDeleted(let space?):
            return String(format: NSLocalizedString("settings.profiles.deleteFailure.windowsStayed",
                value: "The windows of “%@” couldn’t be closed, so the profile wasn’t deleted. Close them and try again.",
                comment: "Delete-profile error - the windows of one of the profile's Spaces did not leave; %@ is the Space"),
                          spaceName(space))
        case .notDeleted(nil):
            return NSLocalizedString("settings.profiles.deleteFailure.notDeleted",
                value: "The profile’s Spaces were deleted, but the profile itself couldn’t be removed from this Mac. Try deleting it again.",
                comment: "Delete-profile error - the native profile was not deleted")
        case .unresolved:
            return NSLocalizedString("settings.profiles.deleteFailure.unresolved",
                value: "Deleting the profile is still open: Phi didn’t get an answer in time. Try again to continue it.",
                comment: "Delete-profile error - the deletion is open; the user can retry")
        case .unavailable:
            return NSLocalizedString("settings.profiles.deleteFailure.unavailable",
                value: "Phi couldn’t check the profile or one of its Spaces right now. Nothing was deleted in this step. Try again in a moment.",
                comment: "Delete-profile error - the app could not observe the profile or a Space")
        case .operationReused:
            return NSLocalizedString("settings.profiles.deleteFailure.operationReused",
                value: "This deletion collided with other work. Nothing was changed. Try deleting the profile again.",
                comment: "Delete-profile error - the operation names other work")
        case .failed:
            return NSLocalizedString("settings.profiles.deleteFailure.failed",
                value: "Phi couldn’t start or finish deleting the profile. Try again.",
                comment: "Delete-profile error - the work could not be sent or failed")
        }
    }

    /// Every refusal of the core.
    static func refusal(_ reason: Phi_Host_V1_ProfileDeletionRefusal, space: String?) -> String {
        switch reason {
        case .notFound:
            NSLocalizedString("settings.profiles.deleteRefused.notFound", value: "This profile no longer exists. Nothing was changed.",
                              comment: "Delete-profile refusal - the store has no such profile")
        case .absent:
            NSLocalizedString("settings.profiles.deleteRefused.absent", value: "This profile isn’t on this Mac any more. Nothing was changed.",
                              comment: "Delete-profile refusal - the profile is absent on this device")
        case .deletionOpen:
            NSLocalizedString("settings.profiles.deleteRefused.deletionOpen", value: "This profile is already being deleted. Nothing else was changed.",
                              comment: "Delete-profile refusal - another deletion of the profile is open")
        case .defaultProfile:
            NSLocalizedString("settings.profiles.deleteRefused.defaultProfile", value: "The default profile can’t be deleted.",
                              comment: "Delete-profile refusal - the default profile")
        case .lastProfile:
            NSLocalizedString("settings.profiles.deleteRefused.lastProfile", value: "This is the only profile left on this Mac, so it can’t be deleted.",
                              comment: "Delete-profile refusal - no other profile is available")
        case .noOtherSpace:
            NSLocalizedString("settings.profiles.deleteRefused.noOtherSpace", value: "No Space of another profile would be left. Create a Space in another profile first. Nothing was changed.",
                              comment: "Delete-profile refusal - no user Space of another available profile would be left")
        case .cleanupPending:
            NSLocalizedString("settings.profiles.deleteRefused.cleanupPending", value: "A change to this Mac’s sync setup is still being finished. Try again when it’s done. Nothing was changed.",
                              comment: "Delete-profile refusal - a cleanup of the sync setup is pending")
        case .setupOpen:
            NSLocalizedString("settings.profiles.deleteRefused.setupOpen", value: "Sync setup is in progress. Finish or cancel it first. Nothing was changed.",
                              comment: "Delete-profile refusal - a pairing or profile registration is open")
        case .renameOpen:
            NSLocalizedString("settings.profiles.deleteRefused.renameOpen", value: "A rename of this profile isn’t finished yet. Try again in a moment. Nothing was changed.",
                              comment: "Delete-profile refusal - a rename waits for its answer")
        case .notEnrolled:
            NSLocalizedString("settings.profiles.deleteRefused.notEnrolled", value: "This profile belongs to your sync account, but this Mac isn’t set up for sync. Set up sync first. Nothing was changed.",
                              comment: "Delete-profile refusal - a mapped profile or Space without enrollment")
        case .spaceNotDeletable:
            String(format: NSLocalizedString("settings.profiles.deleteRefused.spaceNotDeletable", value: "The Space “%@” of this profile can’t be deleted, so the profile can’t be either. Nothing was changed.",
                                             comment: "Delete-profile refusal - a Space of the profile the core never deletes; %@ is the Space"),
                   space ?? "")
        case .syncPending:
            NSLocalizedString("settings.profiles.deleteRefused.syncPending", value: "Sync is still finishing changes to this profile. Try again in a moment. Nothing was changed.",
                              comment: "Delete-profile refusal - sync work waits")
        case .spacesChanged:
            NSLocalizedString("settings.profiles.deleteRefused.spacesChanged", value: "The profile’s Spaces changed while you confirmed. Delete it again to see them. Nothing was changed.",
                              comment: "Delete-profile refusal - a Space that the user did not confirm")
        case .importing:
            NSLocalizedString("settings.profiles.deleteRefused.importing", value: "An import into this profile is running. Try again when it’s finished. Nothing was changed.",
                              comment: "Delete-profile refusal - an import runs")
        case .agentRunning:
            NSLocalizedString("settings.profiles.deleteRefused.agentRunning", value: "An agent is working in this profile. Try again when it’s finished. Nothing was changed.",
                              comment: "Delete-profile refusal - an agent works in the profile")
        case .unspecified, .UNRECOGNIZED(_):
            NSLocalizedString("settings.profiles.deleteRefused.other", value: "This profile can’t be deleted now. Nothing was changed.",
                              comment: "Delete-profile refusal - a reason this version does not know")
        }
    }
}
