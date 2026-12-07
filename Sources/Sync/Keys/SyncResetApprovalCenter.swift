// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// The user's answer to the "Was that you?" alert. Closing the alert (Escape, **Not Now**) is
/// `.dismiss` and decides nothing.
enum SyncResetPromptChoice: Equatable, Sendable { case approve, decline, dismiss }

/// What the user is told after an answer reached the server, or failed to.
enum SyncResetAnswerOutcome: Equatable {
    /// "That Mac can now set up sync. Nothing was deleted."
    case approved
    /// The compromise warning with the button to the account page.
    case declined
    /// The answer did not go through; the request stays pending. Carries the error copy.
    case failed(String)
}

/// Shows the alert and the outcome messages. The production presenter is
/// `SyncResetApprovalAlertPresenter` (AppKit); tests substitute a recording fake.
@MainActor
protocol SyncResetApprovalPresenting: AnyObject {
    /// Schedules the "Was that you?" alert for `request`. When it comes up, `isCurrent` says
    /// whether the request is still the pending one (it may have been answered meanwhile, and
    /// then nothing is shown). `answer` is called at most once with the user's choice.
    /// `canApprove` is asked when the alert is built: false after the request's date (review
    /// finding 4), and the alert then offers only the decline and Not Now.
    func presentPrompt(_ request: PendingResetRequestDTO, canApprove: @escaping @MainActor () -> Bool,
                       isCurrent: @escaping @MainActor () -> Bool,
                       answer: @escaping @MainActor (SyncResetPromptChoice) -> Void)
    /// Schedules the code step that follows **Yes** (the alert's or the banner's): the
    /// verification code of the requesting Mac's key, to compare with the code that Mac shows.
    /// When it comes up and `isCurrent` is false, nothing is shown and `confirm(false)` is called.
    /// `confirm` is called exactly once: true only when the user said the codes are the same.
    func presentCodeConfirmation(_ request: PendingResetRequestDTO, code: String,
                                 isCurrent: @escaping @MainActor () -> Bool,
                                 confirm: @escaping @MainActor (Bool) -> Void)
    /// Schedules the message for an answer's outcome.
    func presentOutcome(_ outcome: SyncResetAnswerOutcome)
}

/// The operations this process has already prompted for. Process-wide: the alert is shown at most
/// once per request per launch, even when the key controller is rebuilt (sign-out and back in).
@MainActor
final class SyncResetPromptLedger {
    static let shared = SyncResetPromptLedger()
    private var prompted: Set<String> = []
    func hasPrompted(_ operationId: String) -> Bool { prompted.contains(operationId) }
    func markPrompted(_ operationId: String) { prompted.insert(operationId) }
}

/// Enrolled-Mac side of starting sync over (docs/sync.md, "Answering a request to start over on a
/// Mac that is set up for sync"). Asks the server for the account's pending reset request at the
/// five trigger points, prompts once per request per launch, and carries the user's answer to
/// `DeviceApprovalService`. Owned by `SyncKeyController`, so it shares the account and key lifetime.
///
/// Only a Mac holding the account key (`isEnrolled`) asks: a Mac without it cannot approve, and the
/// requesting Mac itself never holds it. Logs carry the operation id, the trigger and error codes,
/// never the requesting Mac's name.
@MainActor
final class SyncResetApprovalCenter {
    enum Trigger: String, Sendable {
        /// The SSE `account` event (`reset_requested` or `reset_resolved`).
        case accountEvent = "account_event"
        /// A silent unlock that landed in `.unlocked`.
        case unlock
        /// Settings → Sync opened or reloaded its device list.
        case settings
        /// A native poll tick while the SSE stream is unhealthy.
        case fallbackPoll = "fallback_poll"
        /// The SSE stream reached `ready` (it replays no events missed while disconnected).
        case streamReady = "stream_ready"
        /// The re-read after an answer.
        case answer

        /// Triggers that carry news from the server: the answer to a read already in flight may
        /// predate them, so they are followed by a read that starts after they arrived (second
        /// review, finding B). The account event and the stream's `ready` announce a request;
        /// the re-read after an answer must see the answer. Unlock (launch, wake), Settings
        /// (opened or polled every 3 s) and the fallback tick carry no news and share a read in
        /// flight.
        var needsALaterRead: Bool {
            switch self {
            case .accountEvent, .streamReady, .answer: return true
            case .unlock, .settings, .fallbackPoll: return false
            }
        }
    }

    private let approvals: DeviceApprovalService
    private let isEnrolled: @MainActor () -> Bool
    /// False where the sync server has no reset-request routes
    /// (`KeyEnvelopeAPIClient.resetRequestsAvailable`, the gate of the requesting side): no
    /// request to `/keys/v1/reset-requests/*` is made from any trigger, so no alert and no banner.
    private let requestsAvailable: Bool
    private let ledger: SyncResetPromptLedger
    /// The alert host; nil (tests, unwired construction) shows nothing and prompts no request.
    var presenter: SyncResetApprovalPresenting?

    /// The pending request as last read; nil when there is none, it is this Mac's own, or this
    /// Mac does not hold the account key.
    private(set) var pending: PendingResetRequestDTO?
    private var checkTask: Task<PendingResetRequestDTO?, Never>?
    /// The one read that follows the read in flight, shared by every trigger with news that
    /// arrives while that read runs.
    private var followUpTask: Task<PendingResetRequestDTO?, Never>?
    private var answering: Set<String> = []
    private(set) var isRetired = false
    /// The clock the request's date is compared with. The client has no server time for it; a
    /// wrong local clock is corrected by the server's refusal (`approvalClosed`).
    private let now: () -> Date
    /// Requests whose approval the server refused because their join row expired (it lives until
    /// the request's date) while the request itself was still pending: proof that the date has
    /// passed whatever the local clock says.
    private var approvalClosed: Set<String> = []

    init(approvals: DeviceApprovalService, isEnrolled: @escaping @MainActor () -> Bool,
         ledger: SyncResetPromptLedger? = nil,
         requestsAvailable: Bool = KeyEnvelopeAPIClient.resetRequestsAvailable,
         now: @escaping () -> Date = Date.init) {
        self.now = now
        self.approvals = approvals
        self.isEnrolled = isEnrolled
        self.requestsAvailable = requestsAvailable
        self.ledger = ledger ?? .shared
    }

    /// The account is gone (sign-out, account switch, self-removal): nothing more is asked or shown.
    func retire() {
        isRetired = true
        checkTask?.cancel()
        checkTask = nil
        followUpTask?.cancel()
        followUpTask = nil
        pending = nil
    }

    /// `GET /keys/v1/reset-requests/pending`, single-flight: a trigger that arrives while a check
    /// is in flight shares its answer, unless it needs a read sent after it (`fresh`, the re-read
    /// after an answer), which then waits for the running one and reads again. Prompts when the
    /// answer is a request this process has not prompted for. A failed read keeps the last known
    /// request and prompts nothing.
    ///
    /// A trigger with news (`Trigger.needsALaterRead`, or `fresh`) that arrives while a read is
    /// in flight is followed by one more read that starts after that read: the running read may
    /// have been answered before the news. Every such trigger arriving during one read shares
    /// that single follow-up.
    @discardableResult
    func check(_ trigger: Trigger, fresh: Bool = false) async -> PendingResetRequestDTO? {
        guard !isRetired, requestsAvailable else { return nil }
        guard isEnrolled() else { pending = nil; return nil }
        guard let running = checkTask else { return await startRead(trigger) }
        guard fresh || trigger.needsALaterRead else { return await running.value }
        if let followUp = followUpTask { return await followUp.value }
        let followUp = Task { @MainActor [weak self] () -> PendingResetRequestDTO? in
            _ = await running.value
            guard let self else { return nil }
            self.followUpTask = nil
            guard !self.isRetired, self.requestsAvailable, self.isEnrolled() else { return nil }
            // A read that started after the running one ended also started after the news.
            if let newer = self.checkTask { return await newer.value }
            return await self.startRead(trigger)
        }
        followUpTask = followUp
        return await followUp.value
    }

    private func startRead(_ trigger: Trigger) async -> PendingResetRequestDTO? {
        let task = Task { @MainActor [weak self] () -> PendingResetRequestDTO? in
            guard let self else { return nil }
            let result = await self.runCheck(trigger)
            // No suspension between the read's end and this write, so a later trigger never
            // joins a finished task.
            self.checkTask = nil
            return result
        }
        checkTask = task
        return await task.value
    }

    private func runCheck(_ trigger: Trigger) async -> PendingResetRequestDTO? {
        let found: PendingResetRequestDTO?
        do {
            found = try await approvals.pendingResetRequest()
        } catch {
            AppLogWarn("[phi-sync] reset request check failed trigger=\(trigger.rawValue): \(PhiSyncLog.describe(error))")
            return isRetired ? nil : pending
        }
        guard !isRetired, isEnrolled() else { pending = nil; return nil }
        // A request this device made is never answered by it (it cannot hold the key while it
        // asks, but the server is not trusted with that).
        let request = found.flatMap { $0.deviceKeyId == approvals.currentDeviceKeyId() ? nil : $0 }
        if request?.operationId != pending?.operationId {
            if let request {
                AppLogInfo("[phi-sync] reset request pending op=\(request.operationId) trigger=\(trigger.rawValue)")
            } else if let old = pending {
                AppLogInfo("[phi-sync] reset request op=\(old.operationId) no longer pending trigger=\(trigger.rawValue)")
            }
        }
        pending = request
        if let request { promptIfNeeded(request) }
        return request
    }

    private func promptIfNeeded(_ request: PendingResetRequestDTO) {
        let operationId = request.operationId
        guard let presenter, !ledger.hasPrompted(operationId), !answering.contains(operationId) else { return }
        ledger.markPrompted(operationId)
        AppLogInfo("[phi-sync] reset request prompt scheduled op=\(operationId)")
        presenter.presentPrompt(request, canApprove: { [weak self] in
            self?.canApprove(request) ?? false
        }, isCurrent: { [weak self] in
            guard let self, !self.isRetired, self.isEnrolled() else { return false }
            return self.pending?.operationId == operationId && !self.answering.contains(operationId)
        }, answer: { [weak self] choice in
            Task { @MainActor [weak self] in await self?.answer(choice, to: request) }
        })
    }

    /// Carries an answer from the alert or the Settings banner to the server, shows its outcome,
    /// and reads the pending request again. A second answer to the same request while one is in
    /// flight is dropped. Returns the outcome, nil for `.dismiss` or a dropped answer.
    @discardableResult
    func answer(_ choice: SyncResetPromptChoice, to request: PendingResetRequestDTO) async -> SyncResetAnswerOutcome? {
        let operationId = request.operationId
        guard choice != .dismiss else {
            AppLogInfo("[phi-sync] reset request prompt closed without an answer op=\(operationId)")
            return nil
        }
        guard !isRetired, requestsAvailable, !answering.contains(operationId) else { return nil }
        answering.insert(operationId)
        let outcome: SyncResetAnswerOutcome
        var joinRowRefused = false
        switch choice {
        case .approve:
            // After the date the join row has expired on the server (it lives until
            // `execute_after`) while the request stays pending for 7 more days: no approval can
            // succeed, so none is offered or attempted; decline stays (review finding 4).
            guard canApprove(request) else {
                answering.remove(operationId)
                AppLogInfo("[phi-sync] reset request approval refused after its date op=\(operationId)")
                let closed = SyncResetAnswerOutcome.failed(ResetApprovalStrings.requestExpiredError)
                presenter?.presentOutcome(closed)
                return closed
            }
            // The code step: nothing is sent unless the user confirms that the requesting Mac
            // shows the code of the key the approval seals to. Cancel decides nothing, like
            // Not Now: the request stays pending and the banner keeps offering it.
            guard await confirmCode(request), !isRetired else {
                answering.remove(operationId)
                AppLogInfo("[phi-sync] reset request code step closed without an answer op=\(operationId)")
                return nil
            }
            do {
                try await approvals.approveResetRequest(request)
                AppLogInfo("[phi-sync] reset request approved op=\(operationId)")
                outcome = .approved
            } catch {
                AppLogWarn("[phi-sync] reset request approval failed op=\(operationId): \(PhiSyncLog.describe(error))")
                outcome = .failed(Self.failureCopy(error))
                // The server refused the expired join row, or read it as expired first.
                joinRowRefused = (error as? JoinRequestError) == .notPending
                    || (error as? ResetApprovalCheckError) == .joinRowExpired
            }
        case .decline:
            do {
                try await approvals.declineResetRequest(request)
                AppLogInfo("[phi-sync] reset request declined op=\(operationId)")
                outcome = .declined
            } catch {
                AppLogWarn("[phi-sync] reset request decline failed op=\(operationId): \(PhiSyncLog.describe(error))")
                outcome = .failed(Self.failureCopy(error))
            }
        case .dismiss:
            answering.remove(operationId)
            return nil
        }
        answering.remove(operationId)
        guard !isRetired else { return outcome }
        // An answer that went through resolved the request; a failed one leaves it pending.
        if outcome == .approved || outcome == .declined, pending?.operationId == operationId { pending = nil }
        presenter?.presentOutcome(outcome)
        await check(.answer, fresh: true)
        // The join row was refused while the request is still pending: its date has passed on
        // the server, so this request is no longer offered for approval (review finding 4).
        if joinRowRefused, pending?.operationId == operationId {
            approvalClosed.insert(operationId)
            AppLogInfo("[phi-sync] reset request op=\(operationId) past its date on the server; approval closed")
        }
        return outcome
    }

    /// Whether this Mac may still let the requesting Mac join: before the request's date
    /// (`execute_after`, when its join row expires on the server) and not refused for that
    /// already. After it only the decline is offered (review finding 4).
    func canApprove(_ request: PendingResetRequestDTO) -> Bool {
        now() < request.executeAfter && !approvalClosed.contains(request.operationId)
    }

    /// The ordinary **Approve** of a pending join row (Settings → Sync's waiting list). The
    /// service classifies the row with a fresh read (`DeviceApprovalService.approve`): an ordinary
    /// row is approved there; a start-over request's join row comes back here and takes the
    /// same path as the alert's **Yes** and the banner's **Approve** (the code step, then the
    /// re-checks and the seal), so no entry point approves such a row without the code. A failed
    /// read throws and approves nothing.
    func approveJoin(_ item: PendingApproval) async throws {
        do {
            try await approvals.approve(item)
        } catch ResetApprovalCheckError.startOverRequest(let request) {
            guard !isRetired, requestsAvailable, isEnrolled(),
                  request.deviceKeyId != approvals.currentDeviceKeyId() else {
                throw ResetApprovalCheckError.mismatch
            }
            AppLogInfo("[phi-sync] reset request op=\(request.operationId) approved from the waiting list; taking the code step")
            pending = request
            await answer(.approve, to: request)
        }
    }

    /// The ordinary **Deny** of a pending join row, the twin of `approveJoin`: an ordinary row is
    /// denied by the service; a start-over request's join row comes back here and takes the
    /// request's own decline (as the alert's **No** and the banner's **Decline**: the request's
    /// deny route with this device's key id, then the compromise warning). A failed read throws
    /// and denies nothing.
    func denyJoin(_ item: PendingApproval) async throws {
        do {
            try await approvals.deny(item)
        } catch ResetApprovalCheckError.startOverRequest(let request) {
            guard !isRetired, requestsAvailable, isEnrolled(),
                  request.deviceKeyId != approvals.currentDeviceKeyId() else {
                throw ResetApprovalCheckError.mismatch
            }
            AppLogInfo("[phi-sync] reset request op=\(request.operationId) denied from the waiting list; taking its decline")
            pending = request
            await answer(.decline, to: request)
        }
    }

    /// Shows the code of `request.requestingPublicKey` and waits for the user's comparison.
    /// False without a presenter (unwired construction): nothing is approved without the step.
    private func confirmCode(_ request: PendingResetRequestDTO) async -> Bool {
        guard let presenter else { return false }
        let operationId = request.operationId
        let code = DeviceApprovalService.verificationCode(for: request)
        return await withCheckedContinuation { continuation in
            presenter.presentCodeConfirmation(request, code: code, isCurrent: { [weak self] in
                guard let self, !self.isRetired, self.requestsAvailable, self.isEnrolled() else { return false }
                return self.pending?.operationId == operationId
            }, confirm: { continuation.resume(returning: $0) })
        }
    }

    /// The Settings pane's approval error copy, by the same rules: no account key, a request that
    /// is no longer pending (answered elsewhere, withdrawn or expired), anything else (including a
    /// request or join row that no longer matches what the user was shown).
    nonisolated static func failureCopy(_ error: Error) -> String {
        switch error {
        case DeviceApprovalError.notUnlocked: return ResetApprovalStrings.lockedError
        case let error as JoinRequestError where error == .notPending || error == .notFound:
            return ResetApprovalStrings.requestExpiredError
        case ResetRequestError.notPending, ResetRequestError.notFound, ResetApprovalCheckError.noLongerPending,
             ResetApprovalCheckError.joinRowExpired:
            return ResetApprovalStrings.requestExpiredError
        default: return ResetApprovalStrings.requestFailedError
        }
    }
}
