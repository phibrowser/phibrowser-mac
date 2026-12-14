// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import PhiDataCore

/// The core's works of the setup that the app's flow uses (`AccountSession`,
/// ABI 1.38; the replace of ABI 1.44). A protocol so that the hostless
/// witnesses can script answers that a synthetic service cannot produce.
protocol DataCoreSetupWorks: DataCoreReplaceWorks {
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
    /// The join by approval (ABI 1.59).
    func joinByApproval(name: String, platform: String) async throws -> Phi_Host_V1_JoinApproval
    func checkJoinApproval() async throws -> Phi_Host_V1_JoinApproval
}

extension AccountSession: DataCoreSetupWorks {}

/// The core's works of asking to start sync over (ABI 1.64): a Mac that is not
/// set up asks the service to delete the account's synced data, waits for the
/// date, and deletes it on the user's Continue. Apart from `DataCoreSetupWorks`
/// so that only a flow of a build that offers it can send them
/// (`DataCoreStartOverContext`; docs/phi-data-core.md, "Starting sync over").
protocol DataCoreStartOverWorks {
    func startOver(name: String, platform: String) async throws -> Phi_Host_V1_StartOverState
    func readStartOver() async throws -> Phi_Host_V1_StartOverState
    func cancelStartOver() async throws -> Phi_Host_V1_StartOverState
    func finishStartOver() async throws -> Phi_Host_V1_StartOverState
}

extension AccountSession: DataCoreStartOverWorks {}

/// The user's fresh sign-in before asking to start over (the development
/// line's `InteractiveReauthenticationResult` at `3d5863f2`).
enum DataCoreFreshSignIn: Equatable, Sendable {
    /// New credentials of the same account are stored.
    case signedIn
    /// The user left the sign-in.
    case cancelled
    /// The browser signed in to another account; nothing was stored.
    case wrongAccount
    case failed
}

/// What the setup needs to offer starting over: the works and the user's
/// fresh sign-in. Nil offers nothing (`DataCoreSyncBackend.offersStartOver`:
/// only builds that talk to the staging service).
struct DataCoreStartOverContext {
    let works: DataCoreStartOverWorks
    /// The interactive sign-in that the service checks (a sign-in of about
    /// the last ten minutes); it returns when the user finished or left it.
    let signIn: @MainActor () async -> DataCoreFreshSignIn
    /// Ends a sign-in that still waits in the browser.
    let cancelSignIn: @MainActor () -> Void
}

/// How a request to start sync over ended, or why it was not made; each
/// page offers the way back to the choice of how this Mac joins.
enum DataCoreStartOverEnd: Equatable, Sendable {
    /// A device of the account was used recently (`DEVICES_ACTIVE`); when, in
    /// milliseconds since 1970, 0 when the service did not say.
    case devicesActive(lastActiveMs: Int64)
    /// Another device's request waits (`REQUEST_EXISTS`), until its date.
    case requestExists(executeAfterMs: Int64)
    /// A device of the account declined it.
    case denied
    /// It ran out unanswered; it can be asked again.
    case expired
    /// The service refused the deletion: a device of the account was active
    /// since the request (`BLOCKED`).
    case blocked(lastActiveMs: Int64)
}

/// What the explanation page says above its buttons after a sign-in that
/// did not go through.
enum DataCoreStartOverNote: Equatable, Sendable {
    case signInFailed
    case wrongAccount
}

/// Who may set up and unlock the core's sync (step A4): an account's store in
/// a build with sign-in. The guest's store never syncs, and the open-source
/// build (no sign-in) mounts only the guest's store (`DataCoreAdmission.admits`).
enum DataCoreSyncStart {
    static func allowed(_ owner: DataCoreMountOwner, buildSupportsAuthentication: Bool) -> Bool {
        buildSupportsAuthentication && owner.syncs
    }
}

/// A step that did not go through, with a retry.
enum DataCoreSetupProblem: Equatable, Sendable {
    case notSignedIn
    /// The service did not answer, or not usably.
    case unavailable
    case deviceKeyMissing
    case deviceKeyChanged
    /// The Keychain could not be read (or written) now (core ABI 1.67): no key
    /// was created and nothing was sent; Try again sends the step again.
    case deviceKeyUnavailable
    /// Another work of the setup runs.
    case busy
    /// Too many requests to join wait in the account (`TOO_MANY_PENDING`).
    case tooManyPending
    /// The core did not admit the join by recovery code (`NOT_JOINABLE`):
    /// a cleanup of another kind waits, the service refused the removal that
    /// the join ran first, or the store holds a way into the account that has
    /// not ended. Also a registration that answers `revoked` after a join
    /// attempt. Said on its own page, so that the join does not go back to
    /// the notice without a word (the coordinator's ruling of 2026-12-03).
    case notJoinable
    /// The request to start sync over was not made, or not as asked
    /// (`CONFLICT`, `DEVICE_KNOWN`, `NOT_OFFERED`).
    case startOverNotSent
    /// The service still found no recent sign-in after the user signed in
    /// twice (`STALE_AUTHENTICATION` again).
    case staleSignIn
    /// Continue went unanswered: whether the data was deleted is read again
    /// (`ReadStartOver`), never asked again by itself.
    case startOverNotFinished
    /// The withdrawal of the request went unanswered.
    case startOverNotCancelled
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
    /// How this Mac joins, as the legacy client asks: a request that another
    /// device approves, or the account's recovery code (ABI 1.59).
    case joinMethod
    /// The request waits for another device: the code that the user compares
    /// there (no secret), and when the request stops waiting in milliseconds
    /// since 1970, 0 while it is not known.
    case waitingForApproval(code: String, expiresMs: Int64)
    /// Another device denied the request, or nobody approved it in time.
    case approvalDenied
    case approvalExpired
    /// Starting sync over (ABI 1.64): the explanation, with a note after a
    /// sign-in that did not go through.
    case startOverExplanation(DataCoreStartOverNote?)
    /// The fresh sign-in waits in the browser.
    case startOverSigningIn
    /// The request waits for its date (milliseconds since 1970); the code
    /// that a device of the account shows before it lets this Mac join (no
    /// secret).
    case startOverWaiting(executeAfterMs: Int64, code: String)
    /// The date has come: Continue deletes the account's synced data.
    case startOverReady(code: String)
    case startOverEnded(DataCoreStartOverEnd)
    /// The pairing with choices; the rows are `DataCoreSetupFlow.pairing`.
    case pairing(DataCorePairingStep, note: DataCorePairingNote?)
    /// The sync method (the legacy wizard's step): merge, or use the
    /// account's data, with what each side holds.
    case method(DataCoreReplaceOffer)
    /// The confirmation of "use your account's data". `planChanged` after the
    /// core said that what the page showed no longer holds.
    case confirmReplace(DataCoreReplaceOffer, planChanged: Bool)
    /// The duties and the core's work run.
    case replacing
    /// The data is replaced and a native Profile is not removed yet
    /// (`PROFILES_REMAIN`): Try again sends the same work.
    case replaceRetry
    /// The replace was not sent, or the core refused it. Nothing changed.
    case replaceRefused(DataCoreReplaceRefusal)
    case working
    case done
    /// A join was cancelled. `deviceStays`: the service holds this Mac in the
    /// account's devices (core open point 28 (b)), until device management
    /// can remove it.
    case cancelled(deviceStays: Bool)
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
        case .joinMethod: "joinMethod"
        case .waitingForApproval: "waitingForApproval"
        case .approvalDenied: "approvalDenied"
        case .approvalExpired: "approvalExpired"
        case .startOverExplanation(let note): note.map { "startOverExplanation(\($0))" } ?? "startOverExplanation"
        case .startOverSigningIn: "startOverSigningIn"
        case .startOverWaiting: "startOverWaiting"
        case .startOverReady: "startOverReady"
        case .startOverEnded(let end): "startOverEnded(\(Self.logName(end)))"
        case .pairing(let step, let note): "pairing(\(step), \(note.map { "\($0)" } ?? "-"))"
        case .method: "method"
        case .confirmReplace(_, let changed): changed ? "confirmReplace(planChanged)" : "confirmReplace"
        case .replacing: "replacing"
        case .replaceRetry: "replaceRetry"
        case .replaceRefused(let refusal): "replaceRefused(\(refusal))"
        case .working: "working"
        case .done: "done"
        case .cancelled(let stays): "cancelled(deviceStays: \(stays))"
        case .problem(let problem): "problem(\(problem))"
        }
    }

    /// The end's name only: no date reaches a log.
    private static func logName(_ end: DataCoreStartOverEnd) -> String {
        switch end {
        case .devicesActive: "devicesActive"
        case .requestExists: "requestExists"
        case .denied: "denied"
        case .expired: "expired"
        case .blocked: "blocked"
        }
    }

    /// Whether the flow reads the request of this page every interval.
    var polls: Bool {
        switch self {
        case .waitingForApproval, .startOverWaiting: true
        default: false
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
                // The core refuses a confirmation with `create` and no
                // `new_profile_name` (`setup_pairing.rs`), whether or not a
                // name is blank; it uses the name only for a blank one.
                choices.newProfileName = DataCorePairingDraft.newProfileName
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
    /// The host duties and the record of "use your account's data"; nil
    /// offers no replace.
    private let replace: DataCoreReplaceContext?
    /// The view of the review that the method page stands for: Merge shows its
    /// pairing pages.
    private var methodView: Phi_Host_V1_PairingView?
    /// The offer that the method page showed last.
    private var offer: DataCoreReplaceOffer?
    /// The core answered `REPLACED` (the record says so): the pairing takes
    /// the replace's choices.
    private var replaced = false
    /// The read of a waiting request every `approvalInterval` (3 seconds, as
    /// the legacy client polls), while the waiting page shows. A loop ends
    /// when its generation is no longer the current one or the page changed;
    /// it is never cancelled from inside, so a read that approved goes on to
    /// the registration in the same task.
    private var approvalPolling = false
    private var approvalGeneration = 0
    /// Also the interval of the reads of a request to start sync over while
    /// its waiting page shows (the host guide's "every few seconds"), beside
    /// the read at once on the core's notice (`startOverNoticed`).
    private let approvalInterval: Duration
    /// Starting sync over (ABI 1.64); nil offers nothing.
    private let startOver: DataCoreStartOverContext?
    /// Counts the fresh sign-ins, so that one the user left is not taken.
    private var signInGeneration = 0

    init(works: DataCoreSetupWorks, deviceName: String, platform: String = "macos",
         replace: DataCoreReplaceContext? = nil, startOver: DataCoreStartOverContext? = nil,
         note: @escaping (String) -> Void = { _ in }, onPaired: @escaping () -> Void = {},
         approvalInterval: Duration = .seconds(3)) {
        self.approvalInterval = approvalInterval
        self.works = works
        self.deviceName = deviceName
        self.platform = platform
        self.replace = replace
        self.startOver = startOver
        self.note = note
        self.onPaired = onPaired
    }

    /// Whether the choice of how this Mac joins offers starting over.
    var offersStartOver: Bool { startOver != nil }

    /// Asks the core where the setup stands and shows its page; a setup that an
    /// earlier mount left goes on where it stands. A replace that the record
    /// keeps goes first: one that the core has not answered `REPLACED` for is
    /// sent again with its operation and Profiles; after `REPLACED` the
    /// pairing takes the replace's choices.
    func start() async {
        pairing = nil
        show(.checking)
        do {
            let state = try await works.inspectSetup()
            if state.busy { return show(.problem(.busy)) }
            if let replace {
                let contents: DataCoreReplaceRecord.Contents?
                do {
                    contents = try replace.record.read()
                } catch {
                    note("[DataCoreSetup] the replace record cannot be read: \(type(of: error))")
                    return show(.problem(.failed))
                }
                if let contents {
                    if !contents.replaced { return await send(contents) }
                    replaced = true
                }
            }
            switch state.stage {
            case .notBegun: show(.introduction)
            case .recoveryCode: await createKeys()
            case .confirmRecovery: show(.confirmCode(wrongCode: false, canShowAgain: false))
            case .keysConfirmed, .joined, .pairingStaged: await finish()
            // An enrollment that ended (this Mac must join again, or the
            // service revoked it): the core reads the account first. One with
            // keys answers `joinRequired`, and the notice shows as before
            // (the core's join runs the cleanup it needs, core M6-4 fix A);
            // for one without keys the core runs the reconfiguration and
            // hands out the code of new keys (core open point 63, the
            // coordinator's ruling R5 of 2026-12-03).
            case .joinRequired, .revoked: await createKeys()
            case .paired: paired()
            // A request to join waits for another device (ABI 1.59): its page
            // again, and one read at once.
            case .awaitingApproval:
                show(.waitingForApproval(code: state.verificationCode, expiresMs: 0))
                await checkApproval()
            // A request to start sync over goes on (ABI 1.64): where it
            // stands now, and its page. Only a flow that can ask holds one.
            case .startOverPending: await readStartOver()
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
            // The keys that wait in memory still wait; Try again leads back
            // to the confirmation.
            case .deviceKeyUnavailable: show(.problem(.deviceKeyUnavailable))
            case .busy: show(.problem(.busy))
            case .unspecified, .UNRECOGNIZED(_): show(.problem(.failed))
            }
        } catch {
            fail(error)
        }
    }

    /// The notice's Continue: the choice of how this Mac joins.
    func noticeAccepted() {
        guard page == .joinNotice else { return }
        show(.joinMethod)
    }

    /// "Enter a recovery code" on the method page or after a request ended.
    func chooseRecoveryCode() {
        guard [.joinMethod, .approvalDenied, .approvalExpired].contains(page) else { return }
        show(.joinCode(wrongCode: false))
    }

    /// "Request approval from another device": the core asks the service, or
    /// goes on with the request that it holds.
    func requestApproval() async {
        guard [.joinMethod, .approvalDenied, .approvalExpired].contains(page) else { return }
        show(.working)
        do {
            await take(try await works.joinByApproval(name: deviceName, platform: platform))
        } catch {
            fail(error)
        }
    }

    /// One read of the waiting request.
    func checkApproval() async {
        guard case .waitingForApproval = page else { return }
        do {
            await take(try await works.checkJoinApproval())
        } catch {
            stopApprovalPoll()
            fail(error)
        }
    }

    /// The waiting page's "Use a recovery code": the request is withdrawn
    /// first, so that the join with the code is admitted.
    func useRecoveryCode() async {
        guard case .waitingForApproval = page else { return }
        if await withdraw() { show(.joinCode(wrongCode: false)) }
    }

    /// Withdraws the waiting request; false when a problem page shows.
    private func withdraw() async -> Bool {
        stopApprovalPoll()
        show(.working)
        do {
            switch try await works.cancelJoin().outcome {
            case .cancelled, .nothingStaged: return true
            case .paired: paired()
            case .busy: show(.problem(.busy))
            // The core never opens the request now; its withdrawal at the
            // service is finished by the next cancel or request.
            case .unavailable: show(.problem(.unavailable))
            case .pairingStaged, .unspecified, .UNRECOGNIZED(_): show(.problem(.failed))
            }
        } catch {
            fail(error)
        }
        return false
    }

    /// What a request or a read answered.
    private func take(_ answer: Phi_Host_V1_JoinApproval) async {
        let waiting: Bool
        if case .waitingForApproval = page { waiting = true } else { waiting = false }
        switch answer.outcome {
        case .waiting:
            var expires = answer.expiresMs
            if expires == 0, case .waitingForApproval(_, let known) = page { expires = known }
            show(.waitingForApproval(code: answer.verificationCode, expiresMs: expires))
            startApprovalPoll()
        case .approved:
            stopApprovalPoll()
            await finish()
        case .denied: stopApprovalPoll(); show(.approvalDenied)
        case .expired: stopApprovalPoll(); show(.approvalExpired)
        case .cancelled, .nothingStaged, .refused: stopApprovalPoll(); show(.joinMethod)
        // While the page waits, a read that went unanswered or met another
        // work is tried again by the next poll.
        case .unavailable where waiting, .busy where waiting: startApprovalPoll()
        case .tooManyPending: stopApprovalPoll(); show(.problem(.tooManyPending))
        case .notJoinable: stopApprovalPoll(); show(.problem(.notJoinable))
        case .notSignedIn: stopApprovalPoll(); show(.problem(.notSignedIn))
        case .unavailable: stopApprovalPoll(); show(.problem(.unavailable))
        case .deviceKeyMissing: stopApprovalPoll(); show(.problem(.deviceKeyMissing))
        case .deviceKeyChanged: stopApprovalPoll(); show(.problem(.deviceKeyChanged))
        // A request that the store holds stays as it was; Try again reads
        // where the setup stands.
        case .deviceKeyUnavailable: stopApprovalPoll(); show(.problem(.deviceKeyUnavailable))
        case .busy: stopApprovalPoll(); show(.problem(.busy))
        case .unspecified, .UNRECOGNIZED(_): stopApprovalPoll(); show(.problem(.failed))
        }
    }

    private func startApprovalPoll() {
        guard !approvalPolling else { return }
        approvalPolling = true
        approvalGeneration += 1
        let generation = approvalGeneration
        let interval = approvalInterval
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: interval)
                guard let self, self.approvalGeneration == generation, self.page.polls else { return }
                if case .startOverWaiting = self.page {
                    await self.readStartOver()
                } else {
                    await self.checkApproval()
                }
            }
        }
    }

    private func stopApprovalPoll() {
        approvalPolling = false
        approvalGeneration += 1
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
            // The account holds no keys any more: where the setup stands now
            // (the introduction of new keys).
            case .noAccountKeys: await start()
            // Before the core's M6-4 fix A this went to `start()` and, over
            // an enrollment that ended, back to the notice without a message.
            case .notJoinable: show(.problem(.notJoinable))
            case .notSignedIn: show(.problem(.notSignedIn))
            case .unavailable: show(.problem(.unavailable))
            case .deviceKeyMissing: show(.problem(.deviceKeyMissing))
            case .deviceKeyChanged: show(.problem(.deviceKeyChanged))
            case .deviceKeyUnavailable: show(.problem(.deviceKeyUnavailable))
            case .busy: show(.problem(.busy))
            case .unspecified, .UNRECOGNIZED(_): show(.problem(.failed))
            }
        } catch {
            fail(error)
        }
    }

    /// A problem page's Try again: where the setup stands now.
    func retry() async { await start() }

    // MARK: Starting sync over (ABI 1.64)

    /// "Start over without the old data" on the choice of how this Mac
    /// joins: the explanation. The core withdraws a request to join that
    /// waits when the request to start over is sent.
    func showStartOver() {
        guard startOver != nil, page == .joinMethod else { return }
        show(.startOverExplanation(nil))
    }

    /// Back from the explanation or from the end of a request: the choice of
    /// how this Mac joins. A request whose answer is not known stays with the
    /// core, and the next setup asks about it.
    func leaveStartOver() {
        switch page {
        case .startOverExplanation, .startOverEnded: show(.joinMethod)
        default: break
        }
    }

    /// "Start over again" after a request ran out: the explanation.
    func startOverAgain() {
        guard page == .startOverEnded(.expired) else { return }
        show(.startOverExplanation(nil))
    }

    /// The explanation's Continue: the user's fresh sign-in, then the
    /// request.
    func continueStartOver() async {
        guard case .startOverExplanation = page, startOver != nil else { return }
        await signInThenAsk(staleRetryLeft: true)
    }

    /// Cancel while the sign-in waits in the browser: the explanation again;
    /// the sign-in's answer, when it comes, is not taken.
    func cancelStartOverSignIn() {
        guard page == .startOverSigningIn else { return }
        signInGeneration += 1
        startOver?.cancelSignIn()
        show(.startOverExplanation(nil))
    }

    /// The request is sent only after a sign-in that the user made for it;
    /// after `STALE_AUTHENTICATION` once more after a second one, never in a
    /// loop.
    private func signInThenAsk(staleRetryLeft: Bool) async {
        guard let startOver else { return }
        signInGeneration += 1
        let generation = signInGeneration
        show(.startOverSigningIn)
        let signedIn = await startOver.signIn()
        guard generation == signInGeneration, page == .startOverSigningIn else { return }
        switch signedIn {
        case .signedIn: await ask(startOver.works, staleRetryLeft: staleRetryLeft)
        case .cancelled: show(.startOverExplanation(nil))
        case .wrongAccount: show(.startOverExplanation(.wrongAccount))
        case .failed: show(.startOverExplanation(.signInFailed))
        }
    }

    private func ask(_ works: DataCoreStartOverWorks, staleRetryLeft: Bool) async {
        show(.working)
        do {
            let state = try await works.startOver(name: deviceName, platform: platform)
            if state.outcome == .staleAuthentication {
                if staleRetryLeft { return await signInThenAsk(staleRetryLeft: false) }
                return show(.problem(.staleSignIn))
            }
            await take(state)
        } catch {
            fail(error)
        }
    }

    /// One read of where the request stands; it never deletes. At a start
    /// over a stage `START_OVER_PENDING`, and every interval while the
    /// waiting page shows.
    func readStartOver() async {
        guard let works = startOver?.works else { return show(.problem(.failed)) }
        let polled = page.polls
        if !polled { show(.working) }
        do {
            await take(try await works.readStartOver())
        } catch {
            stopApprovalPoll()
            fail(error)
        }
    }

    /// The core's notice that a request to start sync over was made or ended
    /// (ABI 1.62): while the waiting or the ready page shows, one read at
    /// once (an approval, a decline or a withdrawal elsewhere shows without
    /// waiting for the next interval). Never while a work of the page runs:
    /// the page is then `working`.
    func startOverNoticed() async {
        switch page {
        case .startOverWaiting, .startOverReady: await readStartOver()
        default: break
        }
    }

    /// "Cancel request" on the waiting or the ready page: the request is
    /// withdrawn, nothing is deleted, and this Mac can join another way.
    func cancelStartOverRequest() async {
        switch page {
        case .startOverWaiting, .startOverReady: break
        default: return
        }
        guard let works = startOver?.works else { return }
        stopApprovalPoll()
        show(.working)
        do {
            let state = try await works.cancelStartOver()
            switch state.outcome {
            case .none: show(.joinMethod)
            case .unavailable, .busy: show(.problem(.startOverNotCancelled))
            default: await take(state)
            }
        } catch {
            fail(error)
        }
    }

    /// The ready page's Continue: the only sender of `FinishStartOver`, once
    /// for each press. The page changes before the work is sent, so a second
    /// press finds no ready page; no answer sends it again (a lost answer is
    /// settled by a read, which never deletes).
    func finishStartOver() async {
        guard case .startOverReady = page, let works = startOver?.works else { return }
        show(.working)
        do {
            let state = try await works.finishStartOver()
            switch state.outcome {
            case .unavailable, .busy: show(.problem(.startOverNotFinished))
            default: await take(state)
            }
        } catch {
            fail(error)
        }
    }

    /// What a request, a read, a withdrawal or Continue answered. Nothing
    /// here sends `StartOver` or `FinishStartOver`.
    private func take(_ state: Phi_Host_V1_StartOverState) async {
        let waiting: Bool
        if case .startOverWaiting = page { waiting = true } else { waiting = false }
        switch state.outcome {
        case .pending:
            show(.startOverWaiting(executeAfterMs: state.executeAfterMs, code: state.verificationCode))
            startApprovalPoll()
        case .ready:
            stopApprovalPoll()
            show(.startOverReady(code: state.verificationCode))
        // A device of the account let this Mac join instead; nothing is
        // deleted. The core holds the join by approval of the request's join
        // request: its check opens it, then the registration and the pairing.
        case .approved:
            stopApprovalPoll()
            show(.working)
            do {
                await take(try await works.checkJoinApproval())
            } catch {
                fail(error)
            }
        case .denied: stopApprovalPoll(); show(.startOverEnded(.denied))
        case .expired: stopApprovalPoll(); show(.startOverEnded(.expired))
        case .blocked: stopApprovalPoll(); show(.startOverEnded(.blocked(lastActiveMs: state.lastActiveMs)))
        case .devicesActive: stopApprovalPoll(); show(.startOverEnded(.devicesActive(lastActiveMs: state.lastActiveMs)))
        case .requestExists:
            stopApprovalPoll()
            show(.startOverEnded(.requestExists(executeAfterMs: state.executeAfterMs)))
        // The account's synced data was deleted, or the account has no keys:
        // this Mac makes the account's new keys (the first-device setup).
        case .executed, .accountEmpty:
            stopApprovalPoll()
            await createKeys()
        // No request any longer (withdrawn elsewhere, or forgotten).
        case .none: stopApprovalPoll(); show(.joinMethod)
        // Continue before the date by the service's clock: nothing was
        // deleted. The waiting page with the service's date; its next read
        // brings the code back.
        case .tooEarly:
            show(.startOverWaiting(executeAfterMs: state.executeAfterMs, code: ""))
            startApprovalPoll()
        case .staleAuthentication: stopApprovalPoll(); show(.problem(.staleSignIn))
        case .deviceKnown, .conflict, .notOffered: stopApprovalPoll(); show(.problem(.startOverNotSent))
        case .notJoinable: stopApprovalPoll(); show(.problem(.notJoinable))
        case .notSignedIn: stopApprovalPoll(); show(.problem(.notSignedIn))
        case .deviceKeyMissing: stopApprovalPoll(); show(.problem(.deviceKeyMissing))
        // Nothing was journaled or sent, not even by Continue; Try again
        // reads where the request stands.
        case .deviceKeyUnavailable: stopApprovalPoll(); show(.problem(.deviceKeyUnavailable))
        // While the page waits, a read that went unanswered or met another
        // work is tried again by the next read.
        case .unavailable where waiting, .busy where waiting: startApprovalPoll()
        case .unavailable: stopApprovalPoll(); show(.problem(.unavailable))
        case .busy: stopApprovalPoll(); show(.problem(.busy))
        case .unspecified, .UNRECOGNIZED(_): stopApprovalPoll(); show(.problem(.failed))
        }
    }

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
            // Nothing was written; what the pairing created stays.
            case .deviceKeyUnavailable: show(.problem(.deviceKeyUnavailable))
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
        stopApprovalPoll()
        // A fresh sign-in that still waits in the browser ends with the sheet.
        // A request to start sync over stays (its stage is no join): the next
        // setup shows its page again.
        if page == .startOverSigningIn {
            signInGeneration += 1
            startOver?.cancelSignIn()
        }
        let joinedStages: Set<Phi_Host_V1_SetupStage> = [.joined, .pairingStaged, .awaitingApproval]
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
            case .unavailable: show(.problem(.unavailable))
            case .pairingStaged, .unspecified, .UNRECOGNIZED(_): show(.problem(.failed))
            }
        } catch {
            fail(error)
        }
        return false
    }

    // MARK: "Use your account's data"

    /// The method page's Merge: the pairing pages of the review.
    func chooseMerge() async {
        guard case .method = page, let view = methodView else { return }
        await evaluate(DataCorePairingDraft(view: view), step: .profiles)
    }

    /// The method page's "Use your account's data": its confirmation.
    func chooseAccountData() {
        guard case .method(let offer) = page else { return }
        show(.confirmReplace(offer, planChanged: false))
    }

    /// Back from the confirmation, or from a refusal: the method page.
    func backToMethod() async {
        switch page {
        case .confirmReplace(let offer, _): show(.method(offer))
        case .replaceRefused:
            if let offer, methodView != nil { show(.method(offer)) } else { await start() }
        default: break
        }
    }

    /// "Replace this Mac's data": the host duties, then the record, then the
    /// core's work. Nothing is sent when a duty is not met or the record
    /// cannot be written.
    func confirmReplace() async {
        guard case .confirmReplace(let offer, _) = page, offer.replaceable, let replace else { return }
        show(.replacing)
        let profiles = offer.plan.removedProfiles
        if let refusal = await DataCoreReplaceDuties.perform(replace.host, removing: profiles) {
            return show(.replaceRefused(refusal))
        }
        let contents = DataCoreReplaceRecord.Contents(operation: UUID(), profiles: profiles, replaced: false)
        do {
            try replace.record.write(contents)
        } catch {
            note("[DataCoreSetup] the replace record cannot be written: \(type(of: error))")
            return show(.problem(.failed))
        }
        await send(contents)
    }

    /// The retry page's Try again: the same work as the record keeps.
    func retryReplace() async {
        guard page == .replaceRetry else { return }
        await start()
    }

    /// Sends the work that the record names and shows what its answer means.
    private func send(_ contents: DataCoreReplaceRecord.Contents) async {
        guard let replace else { return show(.problem(.failed)) }
        show(.replacing)
        do {
            let answer = try await DataCoreReplaceWork.send(contents, works: works, record: replace.record)
            switch answer.outcome {
            case .replaced:
                replaced = true
                await finish()
            case .profilesRemain: show(.replaceRetry)
            case .nothingReviewed, .accountEmpty, .defaultUnavailable:
                // Nothing changed: where the setup stands now, and the offer
                // as the core sees it now.
                await finish()
            case .planChanged: await reoffer()
            case .history: show(.replaceRefused(.history))
            case .pendingWork: show(.replaceRefused(.pendingWork))
            case .importedData: show(.replaceRefused(.importedData))
            case .profileNotDeletable: show(.replaceRefused(.profileNotDeletable))
            case .paired: paired()
            case .busy: show(.problem(.busy))
            case .operationReused, .unspecified, .UNRECOGNIZED(_): show(.problem(.failed))
            }
        } catch {
            fail(error)
        }
    }

    /// After `PLAN_CHANGED`: the preview again, and its confirmation with a
    /// note; without an offer now, the pairing as the review stands.
    private func reoffer() async {
        do {
            let preview = try await works.previewReplace()
            guard preview.state == .previewed, let view = methodView,
                  let offer = DataCoreReplaceOffer.offered(preview.plan, view: view) else { return await finish() }
            self.offer = offer
            show(.confirmReplace(offer, planChanged: true))
        } catch {
            fail(error)
        }
    }

    /// The offer for the review that waits; nil without one.
    private enum Offering {
        case offer(DataCoreReplaceOffer)
        case none
        case busy
    }

    private func offering(_ view: Phi_Host_V1_PairingView) async throws -> Offering {
        guard replace != nil else { return .none }
        let preview = try await works.previewReplace()
        switch preview.state {
        case .previewed:
            return DataCoreReplaceOffer.offered(preview.plan, view: view).map(Offering.offer) ?? .none
        case .busy: return .busy
        case .nothingReviewed, .unspecified, .UNRECOGNIZED(_): return .none
        }
    }

    /// The pairing after a replace (open point 27 (d), the legacy client's
    /// rule): every Profile of this Mac takes the review's proposal (the
    /// default Profile and the namesakes map to their account Profiles), and
    /// every account Profile that no Profile of this Mac stands for and that
    /// can be made here is made. Confirmed without pages when the core says
    /// that this is a plan; otherwise the pairing pages show these choices.
    private func pairAfterReplace(_ view: Phi_Host_V1_PairingView) async {
        do {
            var draft = DataCorePairingDraft(view: view)
            var evaluation = try await works.evaluatePairing(choices: draft.choices)
            guard evaluation.state == .evaluated else {
                return await evaluate(draft, step: .profiles)
            }
            draft.take(evaluation.options)
            for row in evaluation.options.accountProfiles where row.creatable && draft.accountProfiles[row.accountProfile] == nil {
                draft.accountProfiles[row.accountProfile] = .create
            }
            evaluation = try await works.evaluatePairing(choices: draft.choices)
            guard evaluation.state == .evaluated else {
                return await evaluate(draft, step: .profiles)
            }
            draft.take(evaluation.options)
            pairing = draft
            guard evaluation.options.complete else { return show(.pairing(.profiles, note: .incomplete)) }
            show(.pairing(.review, note: nil))
            await confirmPairing()
        } catch {
            fail(error)
        }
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
            // No key was created and no keys wait in memory.
            case .deviceKeyUnavailable: show(.problem(.deviceKeyUnavailable))
            case .busy: show(.problem(.busy))
            // This store holds a request to start sync over (ABI 1.64).
            case .startOverPending: await readStartOver()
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
            // After a join attempt: not the notice again, which would loop
            // without a word (the coordinator's ruling of 2026-12-03).
            case .revoked: return show(.problem(.notJoinable))
            case .notSignedIn: return show(.problem(.notSignedIn))
            case .unavailable: return show(.problem(.unavailable))
            case .deviceKeyMissing: return show(.problem(.deviceKeyMissing))
            case .deviceKeyChanged: return show(.problem(.deviceKeyChanged))
            case .deviceKeyUnavailable: return show(.problem(.deviceKeyUnavailable))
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
                case .deviceKeyUnavailable: show(.problem(.deviceKeyUnavailable))
                case .busy: show(.problem(.busy))
                case .choicesRequired, .nothingReviewed, .choicesDiffer, .registerDevice, .choicesIncomplete,
                     .choicesRefused, .profileUnresolved, .profileNotCreated, .unspecified, .UNRECOGNIZED(_):
                    show(.problem(.failed))
                }
            case .choicesRequired:
                if replaced { return await pairAfterReplace(review.view) }
                // The sync method page, where the core offers the replace; not
                // again after the user chose to merge (a page note).
                if pageNote == nil {
                    switch try await offering(review.view) {
                    case .offer(let offer):
                        methodView = review.view
                        self.offer = offer
                        return show(.method(offer))
                    case .busy: return show(.problem(.busy))
                    case .none: break
                    }
                }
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
            case .deviceKeyUnavailable: show(.problem(.deviceKeyUnavailable))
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
            var sent = draft.choices
            let evaluation = try await works.evaluatePairing(choices: sent)
            switch evaluation.state {
            case .evaluated:
                var next = draft
                next.take(evaluation.options)
                // What the draft took where the user chose nothing (the
                // suggested Space of the account) is shown as the row's
                // selection, so it is evaluated as a choice: otherwise the
                // options say "incomplete" for rows that look chosen, and
                // Finish stays off until the user picks the same value again
                // (finding V4 of the device run, 2026-11-24). Bounded: a
                // taken value can bring at most a few more.
                for _ in 0..<3 where next.choices != sent {
                    sent = next.choices
                    let again = try await works.evaluatePairing(choices: sent)
                    guard again.state == .evaluated else { break }
                    next.take(again.options)
                }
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
        methodView = nil
        offer = nil
        replaced = false
        // The replace's choices were sent: its record ends here.
        if let replace {
            do { try replace.record.remove() } catch {
                note("[DataCoreSetup] the replace record cannot be removed: \(type(of: error))")
            }
        }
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
