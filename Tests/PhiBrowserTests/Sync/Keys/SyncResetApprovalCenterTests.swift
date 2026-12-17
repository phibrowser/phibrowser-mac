import AppKit
import CryptoKit
import XCTest
@testable import Phi

/// The enrolled Mac's side of starting sync over (docs/sync.md, "Answering a request to start over
/// on a Mac that is set up for sync"). The two-Mac flow against one fake server lives in the
/// hostless `build-scripts/test-sync-join.sh`; these cover the center's rules and the alert host.
@MainActor
final class SyncResetApprovalCenterTests: XCTestCase {
    typealias FakeAPI = AccountKeyManagerTests.FakeAPI
    typealias FakeDeviceKeyProvider = AccountKeyManagerTests.FakeDeviceKeyProvider

    final class RecordingPresenter: SyncResetApprovalPresenting {
        var choice: SyncResetPromptChoice = .dismiss
        var prompts: [PendingResetRequestDTO] = []
        var outcomes: [SyncResetAnswerOutcome] = []
        var approvable: [Bool] = []
        func presentPrompt(_ request: PendingResetRequestDTO, canApprove: @escaping @MainActor () -> Bool,
                           isCurrent: @escaping @MainActor () -> Bool,
                           answer: @escaping @MainActor (SyncResetPromptChoice) -> Void) {
            prompts.append(request)
            approvable.append(canApprove())
            if isCurrent() { answer(choice) }
        }
        func presentOutcome(_ outcome: SyncResetAnswerOutcome) { outcomes.append(outcome) }
        /// The code step: `sameCode` is the user's comparison; `beforeConfirm` runs first.
        var sameCode = true
        var codes: [String] = []
        var beforeConfirm: (() -> Void)?
        func presentCodeConfirmation(_ request: PendingResetRequestDTO, code: String,
                                     isCurrent: @escaping @MainActor () -> Bool,
                                     confirm: @escaping @MainActor (Bool) -> Void) {
            codes.append(code)
            beforeConfirm?()
            confirm(isCurrent() && sameCode)
        }
    }

    private var api: FakeAPI!
    private var provider: FakeDeviceKeyProvider!
    private var manager: AccountKeyManager!
    private var presenter: RecordingPresenter!

    override func setUp() async throws {
        api = FakeAPI()
        provider = FakeDeviceKeyProvider()
        manager = AccountKeyManager(api: api, deviceKeyProvider: provider)
        presenter = RecordingPresenter()
    }

    /// Before the test requests' date (`DeviceApprovalServiceTests.resetRequest` asks at a fixed
    /// time with `execute_after` 48 hours later).
    static let beforeTheDate = AccountKeyManagerTests.FakeAPI.fixedCreatedAt.addingTimeInterval(3600)

    private func makeCenter(enrolled: Bool = true, ledger: SyncResetPromptLedger? = nil,
                            available: Bool = true, now: Date = SyncResetApprovalCenterTests.beforeTheDate) async throws
        -> SyncResetApprovalCenter {
        let ledger = ledger ?? SyncResetPromptLedger()
        if enrolled { _ = try await manager.bootstrap() }
        let manager = self.manager!
        let center = SyncResetApprovalCenter(
            approvals: DeviceApprovalService(api: api, keyManager: manager, deviceKeyProvider: provider),
            isEnrolled: { manager.currentARK != nil }, ledger: ledger,
            requestsAvailable: available, now: { now })
        center.presenter = presenter
        return center
    }

    private func request(deviceKeyId: String = "requesting-mac") -> PendingResetRequestDTO {
        DeviceApprovalServiceTests.resetRequest(publicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
                                                deviceKeyId: deviceKeyId)
    }

    func testAMacWithoutTheAccountKeyNeverAsks() async throws {
        let center = try await makeCenter(enrolled: false)
        api.pendingResetResults = [.success(request())]
        let found = await center.check(.unlock)
        XCTAssertNil(found)
        XCTAssertEqual(api.pendingResetGets, 0)
        XCTAssertTrue(presenter.prompts.isEmpty)
    }

    /// A build whose sync server has no reset-request routes (`resetRequestsAvailable` false;
    /// no build today, the switch is kept) asks nothing from any trigger and answers nothing.
    func testABuildWithoutTheRoutesNeverAsksOrAnswers() async throws {
        let center = try await makeCenter(available: false)
        api.pendingResetResults = [.success(request())]
        for trigger: SyncResetApprovalCenter.Trigger in [.accountEvent, .unlock, .settings, .fallbackPoll, .streamReady, .answer] {
            let found = await center.check(trigger)
            XCTAssertNil(found)
        }
        let answered = await center.answer(.decline, to: request())
        XCTAssertNil(answered)
        XCTAssertEqual(api.pendingResetGets, 0, "no GET /reset-requests/pending")
        XCTAssertTrue(api.resetRequestDenies.isEmpty && api.approveCalls.isEmpty)
        XCTAssertTrue(presenter.prompts.isEmpty && presenter.outcomes.isEmpty)
        XCTAssertNil(center.pending, "no banner")
    }

    /// Review finding 3: the stream's `ready` asks once (no event replay after sleep); a failed
    /// read stays silent and shows nothing.
    func testStreamReadyFindsARequestMissedWhileAsleep() async throws {
        let center = try await makeCenter()
        api.pendingResetResults = [.failure(KeyAPIError.transport(URLError(.notConnectedToInternet)))]
        let failed = await center.check(.streamReady)
        XCTAssertNil(failed)
        XCTAssertTrue(presenter.prompts.isEmpty && presenter.outcomes.isEmpty, "a failed check stays silent")
        let missed = request()
        api.pendingResetResults = [.success(missed)]
        let found = await center.check(.streamReady)
        XCTAssertEqual(found, missed)
        XCTAssertEqual(presenter.prompts, [missed])
    }

    // MARK: Triggers with news during a read in flight (second review, finding B)

    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        var isWaiting: Bool { lock.lock(); defer { lock.unlock() }; return continuation != nil }
        func wait() async { await withCheckedContinuation { c in lock.lock(); continuation = c; lock.unlock() } }
        func release() { lock.lock(); let c = continuation; continuation = nil; lock.unlock(); c?.resume() }
    }

    /// The first read was answered "none" before the request existed; the event announcing it
    /// arrives while that read is in flight: one more read follows, which finds and prompts it.
    func testAnEventDuringARunningReadIsFollowedByALaterRead() async throws {
        let center = try await makeCenter()
        let req = request()
        let gate = Gate()
        api.beforePendingResetAnswerOnce = { await gate.wait() }
        api.pendingResetResults = [.success(nil), .success(req)]
        let first = Task { await center.check(.unlock) }
        while !gate.isWaiting { await Task.yield() }
        let event = Task { await center.check(.accountEvent) }
        for _ in 0..<50 { await Task.yield() }
        gate.release()
        let firstAnswer = await first.value
        let eventAnswer = await event.value
        XCTAssertNil(firstAnswer, "the first read's own answer")
        XCTAssertEqual(eventAnswer, req, "the event got a read that started after it")
        XCTAssertEqual(api.pendingResetGets, 2)
        XCTAssertEqual(presenter.prompts, [req])
    }

    /// Several triggers with news during one read share a single follow-up; triggers without
    /// news share the read in flight.
    func testEventsDuringOneReadShareOneFollowUpAndOtherTriggersShare() async throws {
        let center = try await makeCenter()
        let req = request()
        let gate = Gate()
        api.beforePendingResetAnswerOnce = { await gate.wait() }
        api.pendingResetResults = [.success(nil), .success(req)]
        let first = Task { await center.check(.unlock) }
        while !gate.isWaiting { await Task.yield() }
        let events = [Task { await center.check(.accountEvent) }, Task { await center.check(.streamReady) },
                      Task { await center.check(.accountEvent) }]
        let shared = [Task { await center.check(.settings) }, Task { await center.check(.fallbackPoll) }]
        for _ in 0..<50 { await Task.yield() }
        gate.release()
        _ = await first.value
        for event in events { let answer = await event.value; XCTAssertEqual(answer, req) }
        for other in shared { let answer = await other.value; XCTAssertNil(answer, "shared the read in flight") }
        XCTAssertEqual(api.pendingResetGets, 2, "three events during one read: one follow-up read")
        XCTAssertEqual(presenter.prompts, [req])
    }

    func testPromptsOncePerRequestPerLaunchAcrossControllers() async throws {
        let ledger = SyncResetPromptLedger()
        let center = try await makeCenter(ledger: ledger)
        let pending = request()
        api.pendingResetResults = [.success(pending), .success(pending)]
        await center.check(.unlock)
        await center.check(.settings)
        XCTAssertEqual(presenter.prompts, [pending])
        XCTAssertEqual(center.pending, pending, "Closing the alert leaves the request for the banner")
        // A rebuilt controller (sign-out and back in) shares the process-wide ledger.
        let rebuilt = SyncResetApprovalCenter(
            approvals: DeviceApprovalService(api: api, keyManager: manager, deviceKeyProvider: provider),
            isEnrolled: { true }, ledger: ledger, requestsAvailable: true)
        rebuilt.presenter = presenter
        api.pendingResetResults = [.success(pending)]
        await rebuilt.check(.accountEvent)
        XCTAssertEqual(presenter.prompts.count, 1)
    }

    func testAFailedReadKeepsTheLastKnownRequestAndPromptsNothingNew() async throws {
        let center = try await makeCenter()
        let pending = request()
        api.pendingResetResults = [.success(pending), .failure(KeyAPIError.transport(URLError(.notConnectedToInternet)))]
        await center.check(.unlock)
        let afterFailure = await center.check(.fallbackPoll)
        XCTAssertEqual(afterFailure, pending)
        XCTAssertEqual(presenter.prompts.count, 1)
        api.pendingResetResults = [.success(nil)]
        let resolved = await center.check(.accountEvent)
        XCTAssertNil(resolved)
        XCTAssertNil(center.pending)
    }

    func testOwnRequestIsNeverAnswered() async throws {
        let center = try await makeCenter()
        api.pendingResetResults = [.success(request(deviceKeyId: try provider.deviceKeyId()))]
        let found = await center.check(.unlock)
        XCTAssertNil(found)
        XCTAssertTrue(presenter.prompts.isEmpty)
    }

    func testYesApprovesTheJoinRowAndRereadsThePendingRequest() async throws {
        let center = try await makeCenter()
        let pending = request()
        presenter.choice = .approve
        DeviceApprovalServiceTests.serve(pending, on: api)
        api.pendingResetResults = [.success(pending), .success(pending)] // then 204
        await center.check(.unlock)
        try await waitFor { !self.presenter.outcomes.isEmpty }
        XCTAssertEqual(presenter.outcomes, [.approved])
        XCTAssertEqual(api.approveCalls.map(\.id), [pending.joinRequestId])
        XCTAssertNil(center.pending)
        XCTAssertEqual(api.pendingResetGets, 3, "Prompt read, re-read before sealing, fresh read after")
    }

    func testNoDeniesAndShowsTheCompromiseWarning() async throws {
        let center = try await makeCenter()
        presenter.choice = .decline
        api.pendingResetResults = [.success(request())]
        await center.check(.accountEvent)
        try await waitFor { !self.presenter.outcomes.isEmpty }
        XCTAssertEqual(presenter.outcomes, [.declined])
        XCTAssertEqual(api.resetRequestDenies.map(\.deviceKeyId), [try provider.deviceKeyId()])
        XCTAssertTrue(api.approveCalls.isEmpty)
        XCTAssertNotNil(manager.currentARK, "Local sync state is untouched")
    }

    func testFailuresUseThePanesErrorCopyAndKeepTheRequest() async throws {
        let center = try await makeCenter()
        let pending = request()
        api.pendingResetResults = [.success(pending)]
        await center.check(.settings)
        DeviceApprovalServiceTests.serve(pending, on: api)
        api.pendingResetResults = [.success(pending), .success(pending)]
        api.approveJoinError = JoinRequestError.notPending
        let expired = await center.answer(.approve, to: pending)
        XCTAssertEqual(expired, .failed(ResetApprovalStrings.requestExpiredError))
        XCTAssertEqual(center.pending, pending)
        api.pendingResetResults = [.success(pending)]
        api.resetRequestDenyError = KeyAPIError.transport(URLError(.timedOut))
        let offline = await center.answer(.decline, to: pending)
        XCTAssertEqual(offline, .failed(ResetApprovalStrings.requestFailedError))
        XCTAssertEqual(presenter.outcomes, [expired!, offline!])
        XCTAssertEqual(SyncResetApprovalCenter.failureCopy(DeviceApprovalError.notUnlocked), ResetApprovalStrings.lockedError)
        XCTAssertEqual(SyncResetApprovalCenter.failureCopy(ResetRequestError.notPending(status: "approved")),
                       ResetApprovalStrings.requestExpiredError)
        XCTAssertEqual(SyncResetApprovalCenter.failureCopy(ResetRequestError.notEnrolled), ResetApprovalStrings.requestFailedError)
    }

    /// A request whose key changed after the alert was shown is refused with the error copy and
    /// stays as the server reports it.
    func testYesOnAChangedRequestReleasesNothing() async throws {
        let center = try await makeCenter()
        let shown = request()
        let swapped = PendingResetRequestDTO(operationId: shown.operationId, deviceKeyId: shown.deviceKeyId,
            requestingPublicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
            requestingName: shown.requestingName, requestingPlatform: shown.requestingPlatform,
            createdAt: shown.createdAt, executeAfter: shown.executeAfter, joinRequestId: shown.joinRequestId)
        // The banner showed `shown` (the code step answers only for the request that is pending).
        api.pendingResetResults = [.success(shown)]
        await center.check(.settings)
        DeviceApprovalServiceTests.serve(shown, on: api, pending: .some(swapped))
        api.pendingResetResults = [.success(swapped), .success(swapped)]
        let outcome = await center.answer(.approve, to: shown)
        XCTAssertEqual(outcome, .failed(ResetApprovalStrings.requestFailedError))
        XCTAssertTrue(api.approveCalls.isEmpty)
        XCTAssertEqual(center.pending, swapped, "The pending state is what the server reports")
    }

    // MARK: The code step (ruled 2026-12-02: Yes compares the verification code)

    /// The requesting Mac's code for its own key equals the code the enrolled Mac shows, and the
    /// key that code fingerprints is the one the approval seals the account key to.
    func testTheCodeShownIsTheCodeOfTheKeyTheApprovalSealsTo() async throws {
        let requester = FakeDeviceKeyProvider()
        let requesterManager = AccountKeyManager(api: FakeAPI(), deviceKeyProvider: requester)
        let requesterKey = try requester.loadOrCreatePrivateKey()
        let requesterCode = try XCTUnwrap(requesterManager.startOverVerificationCode(
            journaledDeviceKeyID: try requester.deviceKeyId()))
        XCTAssertNil(requesterManager.startOverVerificationCode(journaledDeviceKeyID: "another-device-key"),
                     "no code for a request made under another device key")

        let center = try await makeCenter()
        let arkBytes = manager.currentARK!.withUnsafeBytes { Data($0) }
        let pending = DeviceApprovalServiceTests.resetRequest(publicKey: requesterKey.publicKey.rawRepresentation)
        XCTAssertEqual(DeviceApprovalService.verificationCode(for: pending), requesterCode)
        presenter.choice = .approve
        DeviceApprovalServiceTests.serve(pending, on: api)
        api.pendingResetResults = [.success(pending), .success(pending)]
        await center.check(.unlock)
        try await waitFor { !self.presenter.outcomes.isEmpty }
        XCTAssertEqual(presenter.codes, [requesterCode], "the step showed the requesting Mac's code")
        XCTAssertEqual(presenter.outcomes, [.approved])
        XCTAssertEqual(try PhiKeyCrypto.openWithPrivateKey(api.approveCalls[0].envelope, privateKey: requesterKey), arkBytes,
                       "sealed to the key whose code was shown")
    }

    /// Cancel in the code step decides nothing: nothing is sent, the request stays pending for the
    /// banner, and the banner's Approve takes the same step again.
    func testCancelInTheCodeStepDecidesNothingAndTheBannerAsksAgain() async throws {
        let center = try await makeCenter()
        let pending = request()
        presenter.choice = .approve
        presenter.sameCode = false
        api.pendingResetResults = [.success(pending)]
        await center.check(.unlock)
        try await waitFor { self.presenter.codes.count == 1 }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(api.approveCalls.isEmpty && api.resetRequestDenies.isEmpty, "nothing sent")
        XCTAssertEqual(api.pendingResetGets, 1, "no re-read: the approval never started")
        XCTAssertTrue(presenter.outcomes.isEmpty)
        XCTAssertEqual(center.pending, pending, "the banner keeps the request")

        // The banner's Approve: the same code step, then the approval.
        presenter.sameCode = true
        DeviceApprovalServiceTests.serve(pending, on: api)
        api.pendingResetResults = [.success(pending), .success(nil)]
        let outcome = await center.answer(.approve, to: pending)
        XCTAssertEqual(presenter.codes.count, 2, "the banner went through the code step")
        XCTAssertEqual(outcome, .approved)
        XCTAssertEqual(api.approveCalls.map(\.id), [pending.joinRequestId])
    }

    /// No presenter (unwired construction): Yes never approves without the code step.
    func testNoApprovalWithoutTheCodeStep() async throws {
        let center = try await makeCenter()
        center.presenter = nil
        let pending = request()
        DeviceApprovalServiceTests.serve(pending, on: api)
        let outcome = await center.answer(.approve, to: pending)
        XCTAssertNil(outcome)
        XCTAssertTrue(api.approveCalls.isEmpty)
    }

    /// A request that changed between the first alert and the confirmation is refused by the
    /// pre-approval checks after the user confirmed the code shown for the first key.
    func testARequestChangedDuringTheCodeStepIsRefused() async throws {
        let center = try await makeCenter()
        let shown = request()
        api.pendingResetResults = [.success(shown)]
        await center.check(.settings)
        let swapped = PendingResetRequestDTO(operationId: shown.operationId, deviceKeyId: shown.deviceKeyId,
            requestingPublicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
            requestingName: shown.requestingName, requestingPlatform: shown.requestingPlatform,
            createdAt: shown.createdAt, executeAfter: shown.executeAfter, joinRequestId: shown.joinRequestId)
        presenter.beforeConfirm = { [api] in
            DeviceApprovalServiceTests.serve(shown, on: api!, pending: .some(swapped))
            api!.pendingResetResults = [.success(swapped), .success(swapped)]
        }
        let outcome = await center.answer(.approve, to: shown)
        XCTAssertEqual(presenter.codes, [DeviceApprovalService.verificationCode(for: shown)])
        XCTAssertEqual(outcome, .failed(ResetApprovalStrings.requestFailedError))
        XCTAssertTrue(api.approveCalls.isEmpty)
    }

    // MARK: Waiting-list Approve (review finding 1)

    /// The ordinary Approve of a start-over request's join row takes the code step and the
    /// request's re-checks; an ordinary row is approved without a code step.
    func testTheWaitingListApproveOfAStartOverRowTakesTheCodeStep() async throws {
        let center = try await makeCenter()
        let requester = Curve25519.KeyAgreement.PrivateKey()
        let pending = DeviceApprovalServiceTests.resetRequest(publicKey: requester.publicKey.rawRepresentation)
        let row = PendingApproval(id: pending.joinRequestId, name: "New Mac", platform: "macos",
                                  verificationCode: DeviceApprovalService.verificationCode(for: pending),
                                  deadline: pending.executeAfter, requestingPublicKey: pending.requestingPublicKey)
        let service = DeviceApprovalService(api: api, keyManager: manager, deviceKeyProvider: provider,
                                            resetRequestsAvailable: true)
        let gated = SyncResetApprovalCenter(approvals: service, isEnrolled: { true },
                                            ledger: SyncResetPromptLedger(), requestsAvailable: true,
                                            now: { Self.beforeTheDate })
        gated.presenter = presenter
        _ = center
        DeviceApprovalServiceTests.serve(pending, on: api)
        api.pendingResetResults = [.success(pending), .success(pending), .success(nil)]
        try await gated.approveJoin(row)
        XCTAssertEqual(presenter.codes, [DeviceApprovalService.verificationCode(for: pending)], "the code step ran")
        XCTAssertEqual(presenter.outcomes, [.approved])
        XCTAssertEqual(api.approveCalls.map(\.id), [pending.joinRequestId])

        // Codes differ: Cancel sends nothing.
        presenter.sameCode = false
        api.pendingResetResults = [.success(pending), .success(pending)]
        try await gated.approveJoin(row)
        XCTAssertEqual(api.approveCalls.count, 1, "nothing sent after Cancel in the code step")

        // An ordinary row: approved directly, no code step.
        let codesBefore = presenter.codes.count
        api.pendingResetResults = [.success(nil)]
        try await gated.approveJoin(PendingApproval(id: "ordinary", name: "Air", platform: "macos",
            verificationCode: "X", deadline: Date().addingTimeInterval(900),
            requestingPublicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation))
        XCTAssertEqual(presenter.codes.count, codesBefore)
        XCTAssertEqual(api.approveCalls.last?.id, "ordinary")

        // The read fails: nothing approved, the error reaches the caller.
        api.pendingResetResults = [.failure(KeyAPIError.transport(URLError(.timedOut)))]
        do {
            try await gated.approveJoin(row)
            XCTFail("a failed read must approve nothing")
        } catch {}
        XCTAssertEqual(api.approveCalls.count, 2)
    }

    // MARK: After the request's date (review finding 4)

    /// Before the date the alert offers Yes; after it, no Yes, the code step is never reached,
    /// and the decline still goes through.
    func testAfterTheDateOnlyTheDeclineIsOffered() async throws {
        let pending = request()
        let before = try await makeCenter()
        XCTAssertTrue(before.canApprove(pending))
        api.pendingResetResults = [.success(pending)]
        await before.check(.unlock)
        XCTAssertEqual(presenter.approvable, [true])

        try await setUp()
        let after = try await makeCenter(now: pending.executeAfter.addingTimeInterval(1))
        XCTAssertFalse(after.canApprove(pending))
        api.pendingResetResults = [.success(pending)]
        await after.check(.unlock)
        XCTAssertEqual(presenter.approvable, [false], "the alert is built without Yes")
        let refused = await after.answer(.approve, to: pending)
        XCTAssertEqual(refused, .failed(ResetApprovalStrings.requestExpiredError))
        XCTAssertTrue(presenter.codes.isEmpty, "the code step is never reached")
        XCTAssertTrue(api.approveCalls.isEmpty)
        api.pendingResetResults = [.success(nil)]
        let declined = await after.answer(.decline, to: pending)
        XCTAssertEqual(declined, .declined)
        XCTAssertEqual(api.resetRequestDenies.count, 1)
    }

    /// The server refusing the join row while the request is still pending proves the date has
    /// passed even when the local clock says otherwise: Approve is not offered again.
    func testARefusedJoinRowClosesTheApprovalWhateverTheLocalClock() async throws {
        let center = try await makeCenter()
        let pending = request()
        api.pendingResetResults = [.success(pending)]
        await center.check(.settings) // the banner shows it
        DeviceApprovalServiceTests.serve(pending, on: api)
        api.pendingResetResults = [.success(pending), .success(pending)]
        api.approveJoinError = JoinRequestError.notPending
        XCTAssertTrue(center.canApprove(pending))
        let outcome = await center.answer(.approve, to: pending)
        XCTAssertEqual(outcome, .failed(ResetApprovalStrings.requestExpiredError))
        XCTAssertEqual(center.pending, pending, "still pending on the server")
        XCTAssertFalse(center.canApprove(pending), "no Approve offered again")
        let again = await center.answer(.approve, to: pending)
        XCTAssertEqual(presenter.codes.count, 1, "the second Approve reaches no code step")
        XCTAssertEqual(again, .failed(ResetApprovalStrings.requestExpiredError))
    }

    /// Second review, finding A: the waiting list's Deny of a start-over request's join row takes
    /// the request's own decline (this device as resolver, then the compromise warning); an
    /// ordinary row is denied the ordinary way; a failed read denies nothing.
    func testTheWaitingListDenyOfAStartOverRowTakesTheRequestsDecline() async throws {
        _ = try await makeCenter()
        let pending = request()
        let row = PendingApproval(id: pending.joinRequestId, name: "New Mac", platform: "macos",
                                  verificationCode: DeviceApprovalService.verificationCode(for: pending),
                                  deadline: pending.executeAfter, requestingPublicKey: pending.requestingPublicKey)
        let service = DeviceApprovalService(api: api, keyManager: manager, deviceKeyProvider: provider,
                                            resetRequestsAvailable: true)
        let gated = SyncResetApprovalCenter(approvals: service, isEnrolled: { true },
                                            ledger: SyncResetPromptLedger(), requestsAvailable: true,
                                            now: { Self.beforeTheDate })
        gated.presenter = presenter
        api.pendingResetResults = [.success(pending), .success(nil)]
        try await gated.denyJoin(row)
        XCTAssertEqual(api.resetRequestDenies.map(\.deviceKeyId), [try provider.deviceKeyId()])
        XCTAssertTrue(api.denyCalls.isEmpty, "not the join deny, which records no resolver")
        XCTAssertEqual(presenter.outcomes, [.declined], "the compromise warning follows")

        api.pendingResetResults = [.success(nil)]
        try await gated.denyJoin(PendingApproval(id: "ordinary", name: "Air", platform: "macos",
            verificationCode: "X", deadline: Date(), requestingPublicKey: Data(count: 32)))
        XCTAssertEqual(api.denyCalls, ["ordinary"])

        api.pendingResetResults = [.failure(KeyAPIError.transport(URLError(.timedOut)))]
        do { try await gated.denyJoin(row); XCTFail("a failed read must deny nothing") } catch {}
        XCTAssertEqual(api.resetRequestDenies.count, 1)
        XCTAssertEqual(api.denyCalls, ["ordinary"])
    }

    /// Second review, finding C: a Mac whose clock is behind reads the join row as `expired`
    /// before sealing. The approval for that request is closed, the copy is "That request
    /// already expired.", Approve is not offered again, and the decline still works.
    func testAnExpiredJoinRowClosesTheApprovalOnAMacWhoseClockIsBehind() async throws {
        let center = try await makeCenter()   // the local clock says: before the date
        let pending = request()
        api.pendingResetResults = [.success(pending)]
        await center.check(.settings)
        DeviceApprovalServiceTests.serve(pending, on: api, joinStatus: "expired")
        api.pendingResetResults = [.success(pending), .success(pending)]
        XCTAssertTrue(center.canApprove(pending))
        let outcome = await center.answer(.approve, to: pending)
        XCTAssertEqual(outcome, .failed(ResetApprovalStrings.requestExpiredError))
        XCTAssertTrue(api.approveCalls.isEmpty, "nothing sealed")
        XCTAssertFalse(center.canApprove(pending), "the approval for this request is closed")
        api.pendingResetResults = [.success(nil)]
        let declined = await center.answer(.decline, to: pending)
        XCTAssertEqual(declined, .declined)
    }

    func testRetiredCenterAsksAndAnswersNothing() async throws {
        let center = try await makeCenter()
        center.retire()
        api.pendingResetResults = [.success(request())]
        let found = await center.check(.unlock)
        let answered = await center.answer(.approve, to: request())
        XCTAssertNil(found)
        XCTAssertNil(answered)
        XCTAssertEqual(api.pendingResetGets, 0)
        XCTAssertTrue(api.approveCalls.isEmpty)
    }

    private func waitFor(_ condition: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition())
    }
}

/// The alert host: scheduled on the run loop (never entered on the caller's stack), the three
/// choices, Return not bound to **Yes**, and the outcome alerts.
@MainActor
final class SyncResetApprovalAlertPresenterTests: XCTestCase {
    private let pending = DeviceApprovalServiceTests.resetRequest(publicKey: Data(count: 32))

    func testPromptIsScheduledAndSkippedOnceTheRequestIsGone() {
        var scheduled: [() -> Void] = []
        let presenter = SyncResetApprovalAlertPresenter(scheduler: { scheduled.append($0) }, openAccountPage: {})
        var answers: [SyncResetPromptChoice] = []
        presenter.presentPrompt(pending, canApprove: { true }, isCurrent: { false }, answer: { answers.append($0) })
        XCTAssertEqual(scheduled.count, 1, "The modal session is scheduled, not entered on the caller's stack")
        scheduled[0]()
        XCTAssertTrue(answers.isEmpty, "A request answered meanwhile shows nothing and decides nothing")
    }

    func testPromptAlertCarriesTheRequestAndKeepsReturnOffYes() {
        let alert = SyncResetApprovalAlertPresenter.promptAlert(for: pending)
        XCTAssertEqual(alert.messageText, ResetApprovalStrings.promptTitle)
        XCTAssertEqual(alert.informativeText, ResetApprovalStrings.promptMessage(name: "New Mac", platform: "macOS",
            requestedAt: pending.createdAt, deletesAt: pending.executeAfter))
        XCTAssertEqual(alert.buttons.map(\.title),
                       [ResetApprovalStrings.promptApprove, ResetApprovalStrings.promptDecline, ResetApprovalStrings.promptNotNow])
        XCTAssertEqual(alert.buttons[0].keyEquivalent, "", "Return must not hand over the account key")
        XCTAssertFalse(alert.buttons.contains { $0.keyEquivalent == "\r" }, "No default button: Return decides nothing")
        XCTAssertTrue(alert.informativeText.contains("Choose Yes only if you asked for this on that Mac"))
        XCTAssertEqual(alert.buttons[2].keyEquivalent, "\u{1b}", "Escape closes without deciding")
        XCTAssertEqual(SyncResetApprovalAlertPresenter.choice(for: .alertFirstButtonReturn), .approve)
        XCTAssertEqual(SyncResetApprovalAlertPresenter.choice(for: .alertSecondButtonReturn), .decline)
        XCTAssertEqual(SyncResetApprovalAlertPresenter.choice(for: .alertThirdButtonReturn), .dismiss)
        XCTAssertEqual(SyncResetApprovalAlertPresenter.choice(for: .abort), .dismiss)
    }

    func testCodeStepIsScheduledShowsOnlyTheCodeAndKeepsReturnOffTheConfirmation() {
        var scheduled: [() -> Void] = []
        let presenter = SyncResetApprovalAlertPresenter(scheduler: { scheduled.append($0) }, openAccountPage: {})
        var confirms: [Bool] = []
        presenter.presentCodeConfirmation(pending, code: "K7QP-3M2A", isCurrent: { false }, confirm: { confirms.append($0) })
        XCTAssertEqual(scheduled.count, 1, "the modal session is scheduled, not entered on the caller's stack")
        XCTAssertTrue(confirms.isEmpty)
        scheduled[0]()
        XCTAssertEqual(confirms, [false], "a request that went away meanwhile confirms nothing")

        let alert = SyncResetApprovalAlertPresenter.codeAlert(for: pending, code: "K7QP-3M2A")
        XCTAssertEqual(alert.messageText, ResetApprovalStrings.codeTitle)
        XCTAssertEqual(alert.informativeText, ResetApprovalStrings.codeMessage(name: "New Mac"))
        XCTAssertEqual((alert.accessoryView as? NSTextField)?.stringValue, "K7QP-3M2A")
        XCTAssertEqual(alert.buttons.map(\.title), [ResetApprovalStrings.codeConfirm, ResetApprovalStrings.codeCancel])
        XCTAssertEqual(alert.buttons[0].keyEquivalent, "", "Return must not confirm")
        XCTAssertEqual(alert.buttons[1].keyEquivalent, "\u{1b}", "Escape cancels")
    }

    func testThePromptAfterTheDateHasNoYes() {
        let alert = SyncResetApprovalAlertPresenter.promptAlert(for: pending, canApprove: false)
        XCTAssertEqual(alert.informativeText, ResetApprovalStrings.promptMessageAfterDate(name: "New Mac"))
        XCTAssertEqual(alert.buttons.map(\.title), [ResetApprovalStrings.promptDecline, ResetApprovalStrings.promptNotNow])
        XCTAssertFalse(alert.buttons.contains { $0.keyEquivalent == "\r" }, "Return presses nothing")
        XCTAssertEqual(alert.buttons[1].keyEquivalent, "\u{1b}")
        XCTAssertEqual(SyncResetApprovalAlertPresenter.choice(for: .alertFirstButtonReturn, canApprove: false), .decline)
        XCTAssertEqual(SyncResetApprovalAlertPresenter.choice(for: .alertSecondButtonReturn, canApprove: false), .dismiss)
    }

    func testOutcomeAlerts() {
        let approved = SyncResetApprovalAlertPresenter.outcomeAlert(for: .approved)
        XCTAssertEqual(approved.messageText, "That Mac can now set up sync. Nothing was deleted.")
        let declined = SyncResetApprovalAlertPresenter.outcomeAlert(for: .declined)
        XCTAssertEqual(declined.messageText, "Someone may have access to your account.")
        XCTAssertEqual(declined.informativeText, "Change your password and review your signed-in devices.")
        XCTAssertEqual(declined.buttons.map(\.title), [ResetApprovalStrings.openAccountPage, ResetApprovalStrings.close])
        let failed = SyncResetApprovalAlertPresenter.outcomeAlert(for: .failed(ResetApprovalStrings.requestFailedError))
        XCTAssertEqual(failed.messageText, ResetApprovalStrings.requestFailedError)
    }

    func testAccountPageIsOnTheAccountHost() {
        let host = SyncHelpLinks.accountPageURL.host
        XCTAssertTrue(host == "account.phibrowser.com" || host == "account.stag.phibrowser.com", "\(host ?? "nil")")
        XCTAssertEqual(SyncHelpLinks.accountPageURL.scheme, "https")
    }
}
