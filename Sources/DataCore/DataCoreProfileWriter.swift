// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if !PHI_OSS_BUILD
import Foundation
import PhiDataCore

/// What became of a new Profile made through the core (`AddProfile`).
enum DataCoreProfileAddition: Equatable, Sendable {
    /// The native Profile exists and the store holds its row.
    case added(profile: String, name: String)
    /// The app's creation refuses the name. Nothing was made.
    case nameTaken
    /// The app made no Profile for this creation and will make none, for
    /// example because Chromium's creation failed.
    case notCreated
    /// The Profile that this creation made exists no more.
    case gone
    /// The creation stays open: the core lists it, and the app takes it
    /// forward at the next mount (`resumeOpenAdditions`).
    case open
    /// Nothing was added: the app could not check the name, a pairing runs,
    /// the operation was reused, or the work could not be sent or answered
    /// (the mount closed). The reason is for the log.
    case unavailable(String)

    /// The outcome of one answer of the core.
    static func of(_ answer: Phi_Host_V1_ProfileAddition) -> DataCoreProfileAddition {
        switch answer.outcome {
        case .added:
            return .added(profile: answer.profile, name: answer.name)
        case .nameTaken:
            return .nameTaken
        case .notCreated:
            return .notCreated
        case .gone:
            return .gone
        case .unresolved:
            return .open
        case .unavailable:
            return .unavailable("the app could not check the name")
        case .notNow:
            return .unavailable("not now")
        case .operationReused:
            return .unavailable("operation reused")
        default:
            return .unavailable("unexpected answer \(answer.outcome.rawValue)")
        }
    }

    /// The log's words for it, without the Profile's name.
    var logDescription: String {
        switch self {
        case .added(let profile, _): return "added \(profile)"
        case .nameTaken: return "name taken"
        case .notCreated: return "not created"
        case .gone: return "gone"
        case .open: return "open"
        case .unavailable(let reason): return "unavailable (\(reason))"
        }
    }
}

/// What became of the user's rename of a Profile through the core
/// (`RenameLocalProfile`).
enum DataCoreProfileRenaming: Equatable, Sendable {
    /// The native Profile has this name now, and the store holds it.
    case renamed(name: String)
    /// The Profile has that name already.
    case unchanged
    /// The app would refuse the name for this Profile. Nothing was renamed.
    case nameTaken
    /// The app did not rename the Profile and will not, or the native
    /// Profile is not there.
    case notRenamed
    /// The rename stays open: the core takes it forward by itself after the
    /// next mount, and the Profiles family shows its outcome.
    case open
    /// Nothing was renamed: the app could not observe the Profile or check
    /// the name, a pairing or another rename of the Profile runs, the
    /// operation was reused, or the work could not be sent or answered.
    case unavailable(String)

    static func of(_ answer: Phi_Host_V1_LocalProfileRename) -> DataCoreProfileRenaming {
        switch answer.outcome {
        case .renamed:
            return .renamed(name: answer.name)
        case .unchanged:
            return .unchanged
        case .nameTaken:
            return .nameTaken
        case .notRenamed, .gone:
            return .notRenamed
        case .unresolved:
            return .open
        case .unavailable:
            return .unavailable("the app could not observe the Profile or check the name")
        case .notNow:
            return .unavailable("not now")
        case .operationReused:
            return .unavailable("operation reused")
        default:
            return .unavailable("unexpected answer \(answer.outcome.rawValue)")
        }
    }

    var logDescription: String {
        switch self {
        case .renamed: return "renamed"
        case .unchanged: return "unchanged"
        case .nameTaken: return "name taken"
        case .notRenamed: return "not renamed"
        case .open: return "open"
        case .unavailable(let reason): return "unavailable (\(reason))"
        }
    }
}

/// The Profile works of one mounted session (docs/phi-data-core.md,
/// "Profiles"): a new Profile and the user's rename. The core decides; the
/// app's Profile executors (`DataCoreProfiles`) make and rename the native
/// Profile when the core asks. Nothing here starts the core's sync.
struct DataCoreProfileWriter: Sendable {
    let session: AccountSession

    /// Pages of open creations that one resume reads at most.
    static let resumePages = 8

    /// Makes a new Profile through the core under one operation. The answer
    /// is `.added` only once the store holds the Profile's row, so a Space
    /// created for it next is accepted. The core follows the device's native
    /// list before its own check, so a native Profile made outside the core,
    /// or one deleted natively, does not refuse the creation. A creation that
    /// the core leaves open is not sent again here: it is listed, and the next
    /// mount takes it forward. A store without its first rows makes nothing.
    func add(name: String, operation: UUID = UUID()) async -> DataCoreProfileAddition {
        do {
            return .of(try await session.addProfile(operation: operation, name: name))
        } catch {
            return .unavailable("not answered: \(error)")
        }
    }

    /// The user's rename of the native Profile `profile` under one
    /// operation. Every native Profile goes through the core, which follows
    /// the device's native list before its own check. A native Profile that
    /// the store does not hold yet (made outside the core and not followed
    /// since) is refused before the core asks the app anything, so this
    /// answers `.unavailable`; once a mount or a work has followed the device,
    /// it is renamed.
    func rename(profile: String, to name: String, operation: UUID = UUID()) async -> DataCoreProfileRenaming {
        do {
            return .of(try await session.renameLocalProfile(operation: operation, profile: profile, name: name))
        } catch {
            return .unavailable("not answered: \(error)")
        }
    }

    /// Takes forward the creations that an earlier mount left open (a crash,
    /// a closed mount, a list that could not be read): `AddProfile` again for
    /// each, with its operation and its name, as the core asks of an app that
    /// starts again. Nobody waits for them.
    func resumeOpenAdditions() async -> [DataCoreProfileAddition] {
        let session = session
        return await Self.resume(pages: Self.resumePages,
                                 list: { try await session.pendingProfileAdditions() },
                                 add: { try await session.addProfile(operation: $0, name: $1) })
    }

    /// The rule of `resumeOpenAdditions`: one page of open creations after
    /// the other while the core says there are more, at most `pages`, and no
    /// further page once a page finished none of its creations (the core
    /// would list the same ones again). An operation that is no UUID is
    /// skipped; a failed list or work ends the resume.
    static func resume(pages: Int,
                       list: () async throws -> Phi_Host_V1_ProfileAdditions,
                       add: (UUID, String) async throws -> Phi_Host_V1_ProfileAddition)
        async -> [DataCoreProfileAddition] {
        var outcomes: [DataCoreProfileAddition] = []
        for _ in 0..<max(pages, 0) {
            guard let page = try? await list() else { return outcomes }
            var finished = 0
            for pending in page.additions {
                guard let operation = uuid(pending.operation) else {
                    outcomes.append(.unavailable("an operation that is no UUID"))
                    continue
                }
                guard let answer = try? await add(operation, pending.name) else {
                    outcomes.append(.unavailable("not answered"))
                    return outcomes
                }
                let outcome = DataCoreProfileAddition.of(answer)
                outcomes.append(outcome)
                if outcome != .open { finished += 1 }
            }
            guard page.more, finished > 0 else { return outcomes }
        }
        return outcomes
    }

    /// The UUID of 16 bytes, as the binding sends an operation.
    static func uuid(_ bytes: Data) -> UUID? {
        guard bytes.count == 16 else { return nil }
        let b = [UInt8](bytes)
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                           b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
}
#endif
