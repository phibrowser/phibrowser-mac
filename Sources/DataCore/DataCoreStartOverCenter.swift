// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import PhiDataCore

/// The user's answer to the "Was that you?" alert or on the Settings → Sync
/// banner. Closing the alert (Escape, Not Now) is `dismiss` and decides
/// nothing.
enum DataCoreStartOverChoice: Equatable, Sendable { case approve, decline, dismiss }

/// Shows the alert, the code step and the message after an answer
/// (`DataCoreStartOverAlertPresenter` in the app).
@MainActor
protocol DataCoreStartOverPresenting: AnyObject {
    /// Schedules the "Was that you?" alert. When its turn comes, `isCurrent`
    /// says whether it is still to be shown and `canApprove` whether it
    /// offers Yes. `answer` is called at most once, and not for an alert that
    /// was not shown.
    func presentPrompt(_ request: Phi_Host_V1_StartOverRequest, canApprove: @escaping @MainActor () -> Bool,
                       isCurrent: @escaping @MainActor () -> Bool,
                       answer: @escaping @MainActor (DataCoreStartOverChoice) -> Void)
    /// Schedules the code step after Yes or Approve. `confirm` is called
    /// exactly once: false for Cancel, and when `isCurrent` is false at its
    /// turn.
    func presentCode(_ request: Phi_Host_V1_StartOverRequest, isCurrent: @escaping @MainActor () -> Bool,
                     confirm: @escaping @MainActor (Bool) -> Void)
    func presentAnswer(_ answer: DataCoreStartOverAnswer)
    /// Ends the alert or the code step of this request, if one is on screen,
    /// as if the user had closed it.
    func close(_ joinRequestID: String)
}

/// The key-service works of answering a request (`AccountDataCore` in the
/// app); nil when the work did not run.
protocol DataCoreStartOverSource: AnyObject {
    func listJoinRequests() async -> Phi_Host_V1_JoinRequests?
    func approveJoinRequest(_ id: String, code: String) async -> Phi_Host_V1_JoinRequestDecisionOutcome?
    func denyJoinRequest(_ id: String) async -> Phi_Host_V1_JoinRequestDecisionOutcome?
}

/// The requests that this process has already asked the user about. One for
/// the process, so that an account that is closed and mounted again (a
/// sign-out and in) does not ask twice.
@MainActor
final class DataCoreStartOverLedger {
    static let shared = DataCoreStartOverLedger()
    private var prompted: Set<String> = []
    func hasPrompted(_ joinRequestID: String) -> Bool { prompted.contains(joinRequestID) }
    func markPrompted(_ joinRequestID: String) { prompted.insert(joinRequestID) }
    func forget(_ joinRequestID: String) { prompted.remove(joinRequestID) }
}

/// Another device's request to start sync over, on a Mac that is set up for
/// sync (docs/phi-data-core.md, "Starting sync over"): when it is read, when
/// the "Was that you?" alert asks about it, and the one way in which an
/// answer is sent. The alert and the banner of Settings → Sync show the same
/// `pending` and answer through the same `answer(_:to:)`, so they cannot
/// disagree.
///
/// Owned by `AccountDataCore`; only for an account's store of a build that
/// offers starting over (`isOffered`). Its log lines name no device, code,
/// date or identifier.
@MainActor
final class DataCoreStartOverCenter: ObservableObject {
    enum Trigger: String, Sendable {
        /// The core's notice: a request was made or ended, or the stream
        /// connected anew.
        case notice
        /// The mount's sync became ready (a launch, a setup, a new unlock).
        case ready
        /// The Mac woke.
        case wake
        /// A round ended while the invalidation stream is not open.
        case fallback
        /// A read that got no answer, again.
        case retry
        /// After an answer of this Mac.
        case answer
        /// The setup sheet closed.
        case setupClosed

        /// Whether the answer of a read that already runs may be older than
        /// the reason to read, so that one more read follows it.
        var needsALaterRead: Bool {
            switch self {
            case .notice, .ready, .answer, .setupClosed: true
            case .wake, .fallback, .retry: false
            }
        }
    }

    /// Between two reads for `fallback`: the interval at which the core polls
    /// while its stream is down.
    static let fallbackInterval: TimeInterval = 60
    /// The pauses before a read without an answer is made again. After the
    /// last one, the next trigger reads.
    static let retryPauses: [Duration] = [.seconds(5), .seconds(15), .seconds(60)]

    /// The pending request as last read; nil when there is none or this Mac
    /// cannot answer any.
    @Published private(set) var pending: Phi_Host_V1_StartOverRequest?
    /// The requests whose answer is under way, the code step included.
    @Published private(set) var answering: Set<String> = []
    /// Requests that the service refused to approve although they were still
    /// pending: their date has passed whatever this Mac's clock says.
    @Published private var approvalClosed: Set<String> = []

    /// Whether the setup sheet is on screen. The core runs one key-service
    /// work at a time, so nothing is read meanwhile, and no alert covers the
    /// sheet; what was missed is read when it closes.
    var setupOnScreen = false {
        didSet {
            guard oldValue, !setupOnScreen, readOwed else { return }
            Task { await check(.setupClosed) }
        }
    }

    private weak var source: DataCoreStartOverSource?
    private let works: DataCoreKeyServiceWorks
    private let presenter: DataCoreStartOverPresenting
    private let ledger: DataCoreStartOverLedger
    private let isCurrentAccount: @MainActor () -> Bool
    private let now: () -> Date
    private let pause: @Sendable (Duration) async -> Void
    private let note: (String) -> Void

    private var state: DataCoreSyncState = .notStarted
    /// Raised when the mount can no longer answer: an answer that a read of
    /// before still gets is not taken.
    private var generation = 0
    private var reading: Task<Void, Never>?
    private var readAgain = false
    private var readOwed = false
    private var lastRead: Date?
    private var retry: Task<Void, Never>?
    private var retries = 0
    /// Counts the prompts; `openPrompt` is the one that waits for the user.
    private var promptNumber = 0
    private var openPrompt: Int?

    init(source: DataCoreStartOverSource, works: DataCoreKeyServiceWorks, presenter: DataCoreStartOverPresenting,
         ledger: DataCoreStartOverLedger? = nil,
         isCurrentAccount: @escaping @MainActor () -> Bool,
         now: @escaping () -> Date = Date.init,
         pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
         note: @escaping (String) -> Void = { _ in }) {
        self.source = source
        self.works = works
        self.presenter = presenter
        self.ledger = ledger ?? .shared
        self.isCurrentAccount = isCurrentAccount
        self.now = now
        self.pause = pause
        self.note = note
    }

    /// Whether a store is asked at all: an account's store in a build with
    /// sign-in that offers starting over, never the guest's.
    static func isOffered(_ owner: DataCoreMountOwner, buildSupportsAuthentication: Bool, offersStartOver: Bool) -> Bool {
        offersStartOver && DataCoreSyncStart.allowed(owner, buildSupportsAuthentication: buildSupportsAuthentication)
    }

    private var mayRead: Bool { state == .ready && isCurrentAccount() }

    // MARK: What happens to the mount

    /// The mount's sync state. A state that passes (a new unlock, no
    /// connection, a sign-in to renew) keeps what is known; one in which this
    /// Mac is not part of the account's sync, or has no mount, ends it.
    func take(_ state: DataCoreSyncState) {
        let wasReady = self.state == .ready
        self.state = state
        switch state {
        case .ready:
            if !wasReady { Task { await check(.ready) } }
        case .unlocking, .resolving, .waiting, .notSignedIn, .deviceKeyUnavailable:
            break
        case .notStarted, .needsJoin, .deviceKeyMissing, .stopped:
            end()
        }
    }

    private func end() {
        generation += 1
        readOwed = false
        retry?.cancel()
        retry = nil
        retries = 0
        lastRead = nil
        // An alert or a code step that closes here was not answered: the next
        // mount that finds the request asks again.
        if let id = pending?.joinRequestID, openPrompt != nil || answering.contains(id) { ledger.forget(id) }
        set(nil)
    }

    // MARK: Reading

    /// Reads the account's pending request. A trigger that arrives while a
    /// read runs shares its answer, or is followed by one more read that
    /// starts after it (`needsALaterRead`).
    func check(_ trigger: Trigger) async {
        guard mayRead else { return }
        guard !setupOnScreen else {
            readOwed = true
            return
        }
        if trigger == .fallback, let lastRead, now().timeIntervalSince(lastRead) < Self.fallbackInterval { return }
        if trigger != .retry { retries = 0 }
        if let reading {
            if trigger.needsALaterRead { readAgain = true }
            await reading.value
            return
        }
        let read = Task { @MainActor [weak self] in
            repeat {
                self?.readAgain = false
                await self?.readOnce(trigger)
            } while self?.readAgain == true && self?.mayRead == true
            // No suspension since the last read, so no trigger joins a task
            // that has nothing more to say.
            self?.reading = nil
        }
        reading = read
        await read.value
    }

    private func readOnce(_ trigger: Trigger) async {
        guard let source else { return }
        retry?.cancel()
        retry = nil
        readOwed = false
        lastRead = now()
        let generation = generation
        let answer = await works.run { await source.listJoinRequests() }
        guard generation == self.generation else { return }
        if !take(answer) { retryLater(trigger) }
    }

    private func retryLater(_ trigger: Trigger) {
        guard retries < Self.retryPauses.count else {
            note("the pending request could not be read (\(trigger.rawValue)); the next trigger reads")
            return
        }
        let length = Self.retryPauses[retries]
        retries += 1
        let pause = pause
        retry = Task { @MainActor [weak self] in
            await pause(length)
            guard !Task.isCancelled else { return }
            await self?.check(.retry)
        }
    }

    /// Takes the answer of a read, this one's or the Sync pane's. False when
    /// it says nothing (busy, no connection, a refused sign-in): what is
    /// known stays, and nobody is asked.
    @discardableResult
    func take(_ answer: Phi_Host_V1_JoinRequests?) -> Bool {
        guard let answer, answer.outcome == .listed else { return false }
        guard mayRead else { return true }
        retries = 0
        set(answer.hasStartOver ? answer.startOver : nil)
        promptIfNeeded()
        return true
    }

    /// The pending request changed; an alert about one that no longer waits
    /// closes.
    private func set(_ request: Phi_Host_V1_StartOverRequest?) {
        guard pending != request else { return }
        let gone = pending.flatMap { $0.joinRequestID == request?.joinRequestID ? nil : $0.joinRequestID }
        if gone != nil || pending == nil {
            note(request == nil ? "no request to start sync over waits any more"
                 : "a request to start sync over waits for an answer")
        }
        pending = request
        if let gone {
            openPrompt = nil
            presenter.close(gone)
        }
    }

    private func isPending(_ request: Phi_Host_V1_StartOverRequest) -> Bool {
        isCurrentAccount() && pending?.joinRequestID == request.joinRequestID
    }

    // MARK: Asking

    private func promptIfNeeded() {
        guard let request = pending else { return }
        guard !setupOnScreen else {
            readOwed = true
            return
        }
        let id = request.joinRequestID
        guard !ledger.hasPrompted(id), !answering.contains(id) else { return }
        ledger.markPrompted(id)
        promptNumber += 1
        let number = promptNumber
        openPrompt = number
        note("the user is asked about it")
        presenter.presentPrompt(request, canApprove: { [weak self] in
            self?.canApprove(request) ?? false
        }, isCurrent: { [weak self] in
            guard let self else { return false }
            return self.openPrompt == number && self.isPending(request) && !self.answering.contains(id)
        }, answer: { [weak self] choice in
            if self?.openPrompt == number { self?.openPrompt = nil }
            Task { @MainActor in await self?.answer(choice, to: request) }
        })
    }

    /// Whether this Mac may still let the asking device join: the core says
    /// so, the request's date has not come since that read, and the service
    /// did not refuse it for its date.
    func canApprove(_ request: Phi_Host_V1_StartOverRequest) -> Bool {
        guard let pending, pending.joinRequestID == request.joinRequestID else { return false }
        return pending.approvable && !pending.verificationCode.isEmpty
            && Int64(now().timeIntervalSince1970 * 1000) < pending.executeAfterMs
            && !approvalClosed.contains(pending.joinRequestID)
    }

    // MARK: Answering

    /// Sends the user's answer, says what it means and reads again. The code
    /// step comes before anything of an approval is sent. A second answer to
    /// a request while one is under way is dropped. The user's press is the
    /// only caller.
    @discardableResult
    func answer(_ choice: DataCoreStartOverChoice,
                to request: Phi_Host_V1_StartOverRequest) async -> DataCoreStartOverAnswer? {
        let id = request.joinRequestID
        guard choice != .dismiss else {
            note("the alert closed without an answer")
            return nil
        }
        guard let source, isCurrentAccount(), !answering.contains(id) else { return nil }
        answering.insert(id)
        if choice == .approve {
            guard canApprove(request) else {
                answering.remove(id)
                note("no approval any more")
                presenter.presentAnswer(.failed(.expired))
                return .failed(.expired)
            }
            guard await confirmCode(request) else {
                answering.remove(id)
                note("the code step closed without an answer")
                return nil
            }
        }
        let outcome = await works.run {
            choice == .approve
                ? await source.approveJoinRequest(id, code: request.verificationCode)
                : await source.denyJoinRequest(id)
        }
        answering.remove(id)
        note("answer to a request to start sync over: \(outcome.map { "\($0)" } ?? "not sent")")
        let answer = DataCoreStartOverAnswer.of(outcome)
        // An account that was left meanwhile shows nothing more.
        guard isCurrentAccount() else { return answer }
        if answer == .approved || answer == .declined, pending?.joinRequestID == id { set(nil) }
        presenter.presentAnswer(answer)
        await check(.answer)
        if choice == .approve, answer == .failed(.expired), pending?.joinRequestID == id { approvalClosed.insert(id) }
        return answer
    }

    /// Shows the request's code and waits for the user's comparison.
    private func confirmCode(_ request: Phi_Host_V1_StartOverRequest) async -> Bool {
        let same = await withCheckedContinuation { continuation in
            presenter.presentCode(request, isCurrent: { [weak self] in
                self?.isPending(request) ?? false
            }, confirm: { continuation.resume(returning: $0) })
        }
        return same && isCurrentAccount()
    }
}
