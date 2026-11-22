// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import PhiDataCore

/// The core's works of the setup that the app's flow uses (`AccountSession`,
/// ABI 1.38). A protocol so that the hostless witnesses can script answers that
/// a synthetic service cannot produce.
protocol DataCoreSetupWorks: AnyObject, Sendable {
    func inspectSetup() async throws -> Phi_Host_V1_SetupState
    func createAccountKeys(show: (UnsafeRawBufferPointer) throws -> Void) async throws -> Phi_Host_V1_AccountKeysState
    func confirmRecovery(_ code: String) async throws -> Phi_Host_V1_RecoveryOutcome
    func joinWithRecovery(_ code: String, name: String, platform: String) async throws -> Phi_Host_V1_JoinOutcome
    func registerDevice(name: String, platform: String) async throws -> Phi_Host_V1_DeviceRegistrationOutcome
    func reviewPairing() async throws -> Phi_Host_V1_PairingReview
    func evaluatePairing(choices: Phi_Host_V1_PairingChoices) async throws -> Phi_Host_V1_PairingEvaluation
    func confirmPairing(choices: Phi_Host_V1_PairingChoices?) async throws -> Phi_Host_V1_PairingOutcome
    func cancelPairing() async throws -> Phi_Host_V1_PairingCancellationOutcome
    func cancelJoin() async throws -> Phi_Host_V1_JoinCancellation
}

extension AccountSession: DataCoreSetupWorks {}

/// Who may set up and unlock the core's sync (step A4): an account's store in
/// a build with sign-in. The guest's store never syncs, and the open-source
/// build (no sign-in) mounts only the guest's store (`DataCoreAdmission.admits`).
enum DataCoreSyncStart {
    static func allowed(_ owner: DataCoreMountOwner, buildSupportsAuthentication: Bool) -> Bool {
        buildSupportsAuthentication && owner.syncs
    }
}

/// What stops the setup of this version (docs/phi-data-core.md, "Joining an
/// account"): it needs the core's device management (step A7).
enum DataCoreSetupStop: Equatable, Sendable {
    /// The service removed this Mac from the account.
    case revoked
}

/// A step that did not go through, with a retry.
enum DataCoreSetupProblem: Equatable, Sendable {
    case notSignedIn
    /// The service did not answer, or not usably.
    case unavailable
    case deviceKeyMissing
    case deviceKeyChanged
    /// Another work of the setup runs.
    case busy
    /// The native Profile list could not be read.
    case profilesUnavailable
    /// The core cannot tell yet whether a Profile that the pairing asked for
    /// was made; a retry asks again.
    case profileUnresolved
    /// An answer this flow does not expect.
    case failed
}

/// The pages of the pairing with choices, in the legacy wizard's order.
enum DataCorePairingStep: Equatable, Sendable {
    case profiles
    case spaces
    /// What the chosen Spaces of the account overwrite, and the confirmation.
    case review
}

/// What a pairing page says above its rows after the core answered.
enum DataCorePairingNote: Equatable, Sendable {
    /// The choices are not a plan yet.
    case incomplete
    /// The core refused a choice.
    case refused
    /// What the user chose from no longer holds (the account changed, or a
    /// staged pairing differs): the core reviewed again.
    case reviewedAgain
    /// A Profile that the pairing asked this Mac to make was not made; the
    /// pairing was cancelled and reviewed again.
    case profileNotCreated
}

/// The pages of the setup (the page plan is the app's, core open point 24).
enum DataCoreSetupPage: Equatable, Sendable {
    case checking
    case introduction
    /// The recovery code of new keys. It lives only in this value, so only
    /// while this page shows: leaving the page drops it, and showing it again
    /// asks the core again (the same code while this mount lasts).
    case recoveryCode(String)
    /// The code of new keys typed again. `wrongCode` after a code that opens
    /// nothing; `canShowAgain` while the core still holds the code.
    case confirmCode(wrongCode: Bool, canShowAgain: Bool)
    /// The account's keys were made by another device: the notice of this
    /// pre-release version, once before each join attempt sends anything.
    case joinNotice
    /// The account's recovery code, to join it. `wrongCode` after a code that
    /// opens nothing.
    case joinCode(wrongCode: Bool)
    /// The pairing with choices; the rows are `DataCoreSetupFlow.pairing`.
    case pairing(DataCorePairingStep, note: DataCorePairingNote?)
    case working
    case done
    /// A join was cancelled. `deviceStays`: the service holds this Mac in the
    /// account's devices (core open point 28 (b)), until device management
    /// can remove it.
    case cancelled(deviceStays: Bool)
    case stop(DataCoreSetupStop)
    case problem(DataCoreSetupProblem)

    /// The page's name for the log. No code reaches a log.
    var logName: String {
        switch self {
        case .checking: "checking"
        case .introduction: "introduction"
        case .recoveryCode: "recoveryCode"
        case .confirmCode(let wrong, _): wrong ? "confirmCode(wrong)" : "confirmCode"
        case .joinNotice: "joinNotice"
        case .joinCode(let wrong): wrong ? "joinCode(wrong)" : "joinCode"
        case .pairing(let step, let note): "pairing(\(step), \(note.map { "\($0)" } ?? "-"))"
        case .working: "working"
        case .done: "done"
        case .cancelled(let stays): "cancelled(deviceStays: \(stays))"
        case .stop(let stop): "stop(\(stop))"
        case .problem(let problem): "problem(\(problem))"
        }
    }
}

/// The rows of a pairing with choices: what the review showed, the options of
/// the last evaluation, and the user's choices, from which the confirmation is
/// built unchanged.
struct DataCorePairingDraft: Equatable, Sendable {
    enum ProfileTarget: Equatable, Sendable {
        case accountProfile(String)
        case registerNew
    }

    enum AccountProfileTarget: Equatable, Sendable {
        case adoptedBy(String)
        case create
    }

    enum SpaceTarget: Equatable, Sendable {
        case accountSpace(String)
        case addAsNew
    }

    let view: Phi_Host_V1_PairingView
    var options: Phi_Host_V1_PairingOptions?
    /// By the native ID of a Profile of this Mac.
    var profiles: [String: ProfileTarget] = [:]
    /// By the ID of a Profile of the account.
    var accountProfiles: [String: AccountProfileTarget] = [:]
    /// By the local ID of a Space of this Mac.
    var spaces: [String: SpaceTarget] = [:]

    /// The review's proposal for each Profile of this Mac.
    init(view: Phi_Host_V1_PairingView) {
        self.view = view
        for profile in view.profiles {
            switch profile.proposal {
            case .accountProfile(let id)?: profiles[profile.id] = .accountProfile(id)
            case .registerNew?: profiles[profile.id] = .registerNew
            case nil: break
            }
        }
    }

    /// Takes what the evaluation says the model takes where the user chose
    /// nothing, and the selection of a row that no choice changes.
    mutating func take(_ evaluated: Phi_Host_V1_PairingOptions) {
        options = evaluated
        for row in evaluated.profiles where row.fixed || profiles[row.profile] == nil {
            switch row.selection {
            case .accountProfile(let id)?: profiles[row.profile] = .accountProfile(id)
            case .registerNew?: profiles[row.profile] = .registerNew
            case nil: break
            }
        }
        for row in evaluated.accountProfiles where accountProfiles[row.accountProfile] == nil {
            switch row.choice {
            case .adoptedBy(let local)?: accountProfiles[row.accountProfile] = .adoptedBy(local)
            case .create?: accountProfiles[row.accountProfile] = .create
            case nil: break
            }
        }
        for row in evaluated.spaces where spaces[row.space] == nil {
            switch row.assignment {
            case .accountSpace(let id)?: spaces[row.space] = .accountSpace(id)
            case .addAsNew?: spaces[row.space] = .addAsNew
            case nil:
                if row.hasSuggestion { spaces[row.space] = .accountSpace(row.suggestion) }
            }
        }
    }

    /// The choices that the confirmation sends: exactly these rows.
    var choices: Phi_Host_V1_PairingChoices {
        var choices = Phi_Host_V1_PairingChoices()
        for profile in view.profiles {
            guard let target = profiles[profile.id] else { continue }
            var choice = Phi_Host_V1_PairingProfileChoice()
            choice.profile = profile.id
            switch target {
            case .accountProfile(let id): choice.accountProfile = id
            case .registerNew: choice.registerNew = Phi_Host_V1_Empty()
            }
            choices.profiles.append(choice)
        }
        for account in view.accountProfiles {
            switch accountProfiles[account.id] {
            case .adoptedBy(let local)?:
                var choice = Phi_Host_V1_PairingAccountProfileChoice()
                choice.accountProfile = account.id
                choice.adoptedBy = local
                choices.accountProfiles.append(choice)
            case .create?:
                choices.create.append(account.id)
                if (account.hasName ? account.name : "").trimmingCharacters(in: .whitespaces).isEmpty {
                    choices.newProfileName = DataCorePairingDraft.newProfileName
                }
            case nil:
                break
            }
        }
        for space in view.spaces {
            guard let target = spaces[space.id] else { continue }
            var choice = Phi_Host_V1_PairingSpaceChoice()
            choice.space = space.id
            switch target {
            case .accountSpace(let id): choice.accountSpace = id
            case .addAsNew: choice.addAsNew = Phi_Host_V1_Empty()
            }
            choices.spaces.append(choice)
        }
        return choices
    }

    /// The name of a new native Profile for a Profile of the account whose name
    /// is blank.
    static var newProfileName: String {
        NSLocalizedString("sync.core.pairing.newProfileName", value: "Profile",
                          comment: "Sync setup - name of a new profile made for an account profile without a name")
    }
}

/// The setup of sync over the core's works (steps A3 and A5): where it stands,
/// new keys with their recovery code and its confirmation, or the join of an
/// account whose keys another device made with that account's recovery code;
/// then the registration of this Mac and the pairing, with the user's choices
/// when the account holds Profiles or Spaces. Main actor.
@MainActor
final class DataCoreSetupFlow: ObservableObject {
    @Published private(set) var page: DataCoreSetupPage = .checking
    /// The rows of a pairing with choices, while its pages show.
    @Published private(set) var pairing: DataCorePairingDraft?
    private let works: DataCoreSetupWorks
    private let deviceName: String
    private let platform: String
    private let note: (String) -> Void
    private let onPaired: () -> Void
    /// Whether this mount's core still holds the code it handed out.
    private var codeWaitsInCore = false

    init(works: DataCoreSetupWorks, deviceName: String, platform: String = "macos",
         note: @escaping (String) -> Void = { _ in }, onPaired: @escaping () -> Void = {}) {
        self.works = works
        self.deviceName = deviceName
        self.platform = platform
        self.note = note
        self.onPaired = onPaired
    }

    /// Asks the core where the setup stands and shows its page; a setup that an
    /// earlier mount left goes on where it stands.
    func start() async {
        pairing = nil
        show(.checking)
        do {
            let state = try await works.inspectSetup()
            if state.busy { return show(.problem(.busy)) }
            switch state.stage {
            case .notBegun: show(.introduction)
            case .recoveryCode: await createKeys()
            case .confirmRecovery: show(.confirmCode(wrongCode: false, canShowAgain: false))
            case .keysConfirmed, .joined, .pairingStaged: await finish()
            case .joinRequired: show(.joinNotice)
            case .revoked: show(.stop(.revoked))
            case .paired: paired()
            case .unspecified, .UNRECOGNIZED(_): show(.problem(.failed))
            }
        } catch {
            fail(error)
        }
    }

    /// The introduction's Continue: the core makes the keys in memory and hands
    /// out their recovery code, or says that another device made them.
    func begin() async { await createKeys() }

    /// "I've saved it": the code page closes and its code is dropped.
    func codeSaved() {
        guard case .recoveryCode = page else { return }
        show(.confirmCode(wrongCode: false, canShowAgain: codeWaitsInCore))
    }

    /// Back from the confirmation: the core hands out the same code again.
    func showCodeAgain() async {
        guard case .confirmCode(_, true) = page else { return }
        await createKeys()
    }

    /// The code of new keys typed again. The caller clears its field.
    func confirm(_ code: String) async {
        guard case .confirmCode(_, let canShowAgain) = page else { return }
        show(.working)
        do {
            switch try await works.confirmRecovery(code) {
            case .confirmed:
                codeWaitsInCore = false
                await finish()
            case .wrongCode: show(.confirmCode(wrongCode: true, canShowAgain: canShowAgain))
            case .nothingToConfirm: await start()
            case .joinRequired: show(.joinNotice)
            case .notSignedIn: show(.problem(.notSignedIn))
            case .unavailable: show(.problem(.unavailable))
            case .deviceKeyMissing: show(.problem(.deviceKeyMissing))
            case .deviceKeyChanged: show(.problem(.deviceKeyChanged))
            case .busy: show(.problem(.busy))
            case .unspecified, .UNRECOGNIZED(_): show(.problem(.failed))
            }
        } catch {
            fail(error)
        }
    }

    /// The notice's Continue: the page for the account's recovery code.
    func noticeAccepted() {
        guard page == .joinNotice else { return }
        show(.joinCode(wrongCode: false))
    }

    /// Joins the account with its recovery code; the code enters the core
    /// through the secret call. The caller clears its field.
    func join(_ code: String) async {
        guard case .joinCode = page else { return }
        show(.working)
        do {
            switch try await works.joinWithRecovery(code, name: deviceName, platform: platform) {
            case .joined: await finish()
            case .wrongCode: show(.joinCode(wrongCode: true))
            case .noAccountKeys, .notJoinable: await start()
            case .notSignedIn: show(.problem(.notSignedIn))
            case .unavailable: show(.problem(.unavailable))
            case .deviceKeyMissing: show(.problem(.deviceKeyMissing))
            case .deviceKeyChanged: show(.problem(.deviceKeyChanged))
            case .busy: show(.problem(.busy))
            case .unspecified, .UNRECOGNIZED(_): show(.problem(.failed))
            }
        } catch {
            fail(error)
        }
    }

    /// A problem page's Try again: where the setup stands now.
    func retry() async { await start() }

    // MARK: The pairing with choices

    func choose(profile local: String, _ target: DataCorePairingDraft.ProfileTarget) async {
        guard var draft = pairing else { return }
        draft.profiles[local] = target
        await evaluate(draft)
    }

    func choose(accountProfile account: String, _ target: DataCorePairingDraft.AccountProfileTarget?) async {
        guard var draft = pairing else { return }
        draft.accountProfiles[account] = target
        await evaluate(draft)
    }

    func choose(space local: String, _ target: DataCorePairingDraft.SpaceTarget) async {
        guard var draft = pairing else { return }
        draft.spaces[local] = target
        await evaluate(draft)
    }

    /// Continue: Profiles, then Spaces (when this Mac has any that need a
    /// choice), then the review of what is overwritten.
    func pairingContinue() {
        guard case .pairing(let step, _) = page, let draft = pairing else { return }
        switch step {
        case .profiles: show(.pairing(draft.view.spaces.isEmpty ? .review : .spaces, note: nil))
        case .spaces: show(.pairing(.review, note: nil))
        case .review: break
        }
    }

    func pairingBack() {
        guard case .pairing(let step, _) = page, let draft = pairing else { return }
        switch step {
        case .profiles: break
        case .spaces: show(.pairing(.profiles, note: nil))
        case .review: show(.pairing(draft.view.spaces.isEmpty ? .profiles : .spaces, note: nil))
        }
    }

    /// Finish: the confirmation with exactly the rows' choices.
    func confirmPairing() async {
        guard case .pairing(_, _) = page, let draft = pairing else { return }
        show(.working)
        do {
            switch try await works.confirmPairing(choices: draft.choices) {
            case .paired: paired()
            case .choicesIncomplete:
                await evaluate(draft, step: .profiles, note: .incomplete)
            case .choicesRefused:
                await evaluate(draft, step: .profiles, note: .refused)
            case .nothingReviewed, .choicesRequired:
                await review(note: .reviewedAgain)
            case .choicesDiffer:
                // A staged pairing goes on only with its own choices: cancel it
                // and review again.
                _ = try await works.cancelPairing()
                await review(note: .reviewedAgain)
            case .profileNotCreated:
                _ = try await works.cancelPairing()
                await review(note: .profileNotCreated)
            case .profileUnresolved: show(.problem(.profileUnresolved))
            case .registerDevice: await finish()
            case .profilesUnavailable: show(.problem(.profilesUnavailable))
            case .notSignedIn: show(.problem(.notSignedIn))
            case .unavailable: show(.problem(.unavailable))
            case .deviceKeyMissing: show(.problem(.deviceKeyMissing))
            case .deviceKeyChanged: show(.problem(.deviceKeyChanged))
            case .busy: show(.problem(.busy))
            case .unspecified, .UNRECOGNIZED(_): show(.problem(.failed))
            }
        } catch {
            fail(error)
        }
    }

    /// Cancel: a pairing that is staged is cancelled first, then a join, as the
    /// core requires. Answers whether the sheet can close at once; after a
    /// cancelled join the page says what stays at the service.
    func cancel() async -> Bool {
        let joinedStages: Set<Phi_Host_V1_SetupStage> = [.joined, .pairingStaged]
        guard let state = try? await works.inspectSetup(), joinedStages.contains(state.stage) else {
            pairing = nil
            return true
        }
        show(.working)
        do {
            _ = try await works.cancelPairing()
            let cancelled = try await works.cancelJoin()
            switch cancelled.outcome {
            case .cancelled:
                pairing = nil
                show(.cancelled(deviceStays: cancelled.deviceRegistered))
                return false
            case .nothingStaged:
                pairing = nil
                return true
            case .paired: paired()
            case .busy: show(.problem(.busy))
            case .pairingStaged, .unspecified, .UNRECOGNIZED(_): show(.problem(.failed))
            }
        } catch {
            fail(error)
        }
        return false
    }

    // MARK: Steps

    private func createKeys() async {
        show(.working)
        var code: String?
        do {
            let state = try await works.createAccountKeys { bytes in
                code = String(decoding: bytes, as: UTF8.self)
            }
            switch state {
            case .recoveryCode:
                guard let code, !code.isEmpty else { return show(.problem(.failed)) }
                codeWaitsInCore = true
                show(.recoveryCode(code))
            case .confirmRecovery: show(.confirmCode(wrongCode: false, canShowAgain: false))
            case .confirmed: await finish()
            case .joinRequired: show(.joinNotice)
            case .notSignedIn: show(.problem(.notSignedIn))
            case .unavailable: show(.problem(.unavailable))
            case .deviceKeyMissing: show(.problem(.deviceKeyMissing))
            case .busy: show(.problem(.busy))
            case .unspecified, .UNRECOGNIZED(_): show(.problem(.failed))
            }
        } catch {
            fail(error)
        }
    }

    /// Registers this Mac (or checks it again), then reviews the account.
    private func finish() async {
        show(.working)
        do {
            switch try await works.registerDevice(name: deviceName, platform: platform) {
            case .registered: break
            case .nothingToRegister, .confirmRecovery: return await start()
            case .joinRequired: return show(.joinNotice)
            case .revoked: return show(.stop(.revoked))
            case .notSignedIn: return show(.problem(.notSignedIn))
            case .unavailable: return show(.problem(.unavailable))
            case .deviceKeyMissing: return show(.problem(.deviceKeyMissing))
            case .deviceKeyChanged: return show(.problem(.deviceKeyChanged))
            case .busy: return show(.problem(.busy))
            case .unspecified, .UNRECOGNIZED(_): return show(.problem(.failed))
            }
            await review(note: nil)
        } catch {
            fail(error)
        }
    }

    /// Reviews what the account and this Mac hold: an account that holds
    /// nothing of another device is paired at once, otherwise the pages of the
    /// choices show.
    private func review(note pageNote: DataCorePairingNote?) async {
        show(.working)
        pairing = nil
        do {
            let review = try await works.reviewPairing()
            switch review.state {
            case .nothingToChoose:
                switch try await works.confirmPairing(choices: nil) {
                case .paired: paired()
                case .profilesUnavailable: show(.problem(.profilesUnavailable))
                case .notSignedIn: show(.problem(.notSignedIn))
                case .unavailable: show(.problem(.unavailable))
                case .deviceKeyMissing: show(.problem(.deviceKeyMissing))
                case .deviceKeyChanged: show(.problem(.deviceKeyChanged))
                case .busy: show(.problem(.busy))
                case .choicesRequired, .nothingReviewed, .choicesDiffer, .registerDevice, .choicesIncomplete,
                     .choicesRefused, .profileUnresolved, .profileNotCreated, .unspecified, .UNRECOGNIZED(_):
                    show(.problem(.failed))
                }
            case .choicesRequired:
                await evaluate(DataCorePairingDraft(view: review.view), step: .profiles, note: pageNote)
            case .paired: paired()
            case .profileNotCreated:
                _ = try await works.cancelPairing()
                show(.problem(.failed))
            case .profileUnresolved: show(.problem(.profileUnresolved))
            case .registerDevice: show(.problem(.failed))
            case .profilesUnavailable: show(.problem(.profilesUnavailable))
            case .notSignedIn: show(.problem(.notSignedIn))
            case .unavailable: show(.problem(.unavailable))
            case .deviceKeyMissing: show(.problem(.deviceKeyMissing))
            case .deviceKeyChanged: show(.problem(.deviceKeyChanged))
            case .busy: show(.problem(.busy))
            case .unspecified, .UNRECOGNIZED(_): show(.problem(.failed))
            }
        } catch {
            fail(error)
        }
    }

    /// Evaluates the rows' choices and shows the step; the core writes nothing.
    private func evaluate(_ draft: DataCorePairingDraft, step: DataCorePairingStep? = nil,
                          note pageNote: DataCorePairingNote? = nil) async {
        let current: DataCorePairingStep
        if let step { current = step } else if case .pairing(let shown, _) = page { current = shown } else { current = .profiles }
        do {
            let evaluation = try await works.evaluatePairing(choices: draft.choices)
            switch evaluation.state {
            case .evaluated:
                var next = draft
                next.take(evaluation.options)
                pairing = next
                show(.pairing(current, note: pageNote))
            case .choicesRefused:
                pairing = draft
                show(.pairing(current, note: .refused))
            case .nothingReviewed: await review(note: .reviewedAgain)
            case .busy: show(.problem(.busy))
            case .unspecified, .UNRECOGNIZED(_): show(.problem(.failed))
            }
        } catch {
            fail(error)
        }
    }

    private func paired() {
        codeWaitsInCore = false
        pairing = nil
        show(.done)
        onPaired()
    }

    private func fail(_ error: Error) {
        // The type only: an error of a work carries no code, but nothing of
        // it is needed here.
        note("[DataCoreSetup] a work failed: \(type(of: error))")
        show(.problem(.failed))
    }

    private func show(_ next: DataCoreSetupPage) {
        page = next
        note("[DataCoreSetup] page \(next.logName)")
    }
}
