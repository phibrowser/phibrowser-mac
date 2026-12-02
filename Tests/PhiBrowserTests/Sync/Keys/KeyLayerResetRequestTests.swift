import CryptoKit
import XCTest
@testable import Phi

/// PHI-2002 C1: starting sync over from a Mac that is not set up for sync (docs/sync.md,
/// "Starting over from a Mac that is not set up for sync"). The setup model against an in-memory
/// key API, journal and sign-in; no network, Auth0 or account defaults.
@MainActor
final class KeyLayerResetRequestTests: XCTestCase {
    typealias FakeAPI = AccountKeyManagerTests.FakeAPI

    /// The account-defaults journal, in memory.
    final class MemoryJournal {
        var data: Data?
        var failWrites = false
        lazy var store = SyncResetRequestJournalStore(
            readData: { [unowned self] in self.data },
            writeData: { [unowned self] value in
                guard !self.failWrites else { return false }
                self.data = value
                return true
            })
    }

    /// Scripted fresh sign-ins, consumed in order; every call is counted.
    final class SignIns {
        var results: [InteractiveReauthenticationResult]
        var calls = 0
        var cancels = 0
        init(_ results: [InteractiveReauthenticationResult]) { self.results = results }
        func next() -> InteractiveReauthenticationResult {
            calls += 1
            return results.isEmpty ? .signedIn : results.removeFirst()
        }
    }

    struct Fixture {
        let api: FakeAPI
        let provider: AccountKeyManagerTests.FakeDeviceKeyProvider
        let manager: AccountKeyManager
        let journal: MemoryJournal
        let signIns: SignIns
        let model: KeyLayerViewModel
    }

    private func pending(_ operation: UUID, executeAfter: Date = Date().addingTimeInterval(48 * 3600),
                         status: String = "pending") -> ResetRequestDTO {
        ResetRequestDTO(operationId: operation.uuidString.lowercased(), status: status,
                        createdAt: Date(), executeAfter: executeAfter, joinRequestId: "reset-join")
    }

    /// An account that exists on the server while this Mac holds no envelope (`.needsJoin`).
    private func makeFixture(signIns: [InteractiveReauthenticationResult] = [],
                             journal: MemoryJournal = MemoryJournal(),
                             accountExists: Bool = true,
                             api: FakeAPI = FakeAPI(),
                             provider: AccountKeyManagerTests.FakeDeviceKeyProvider = .init()) async throws -> Fixture {
        if accountExists, api.account == nil {
            _ = try await api.putAccount(salt: Data(count: 16), kdfVersion: "v1",
                                         kdfParams: Data("{}".utf8), recoveryEnvelope: Data([1]))
        }
        let manager = AccountKeyManager(api: api, deviceKeyProvider: provider,
                                        pendingRegistrations: AccountKeyManagerTests.MemoryPendingRegistrations())
        let log = SignIns(signIns)
        let model = KeyLayerViewModel(manager: manager, beginEnrollment: {},
                                      recoveryConfirmationRequired: { false },
                                      setRecoveryConfirmationRequired: { _ in },
                                      resetJournal: journal.store,
                                      reauthenticate: { log.next() },
                                      cancelReauthentication: { log.cancels += 1 })
        return Fixture(api: api, provider: provider, manager: manager, journal: journal, signIns: log, model: model)
    }

    /// From the join-method page through the explanation's Continue.
    private func requestStartOver(_ f: Fixture) async {
        await f.model.beginSetup()
        XCTAssertEqual(f.model.phase, .chooseJoinMethod)
        f.model.showStartOver()
        XCTAssertEqual(f.model.phase, .resetExplanation)
        await f.model.continueStartOver()
    }

    // MARK: Journal

    func testJournalRoundTripConfirmationAndClear() throws {
        let memory = MemoryJournal()
        let store = memory.store
        XCTAssertNil(store.load())
        XCTAssertTrue(store.clear(), "clearing an absent journal is a no-op success")
        let operation = UUID()
        let created = Date(timeIntervalSince1970: 1_800_000_000.123)
        let journal = SyncResetRequestJournal(operationId: operation, deviceKeyID: "dev-1", createdAt: created)
        try store.save(journal)
        XCTAssertEqual(store.load(), journal)
        XCTAssertNil(store.load()?.executeAfter)
        let after = created.addingTimeInterval(48 * 3600)
        try store.save(journal.confirmed(executeAfter: after, joinRequestId: "jr-1"))
        let loaded = try XCTUnwrap(store.load())
        XCTAssertEqual(loaded.operationId, operation)
        XCTAssertEqual(loaded.deviceKeyID, "dev-1")
        XCTAssertEqual(loaded.joinRequestId, "jr-1")
        XCTAssertEqual(loaded.executeAfter!.timeIntervalSince1970, after.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(loaded.createdAt.timeIntervalSince1970, created.timeIntervalSince1970, accuracy: 0.001)

        // An answer about another operation leaves this one journaled.
        XCTAssertTrue(store.clear(operation: UUID()))
        XCTAssertEqual(store.load()?.operationId, operation)
        XCTAssertFalse(store.restore(SyncResetRequestJournal(operationId: UUID(), deviceKeyID: "dev-2", createdAt: created)))
        XCTAssertEqual(store.load()?.operationId, operation)
        XCTAssertTrue(store.clear(operation: operation))
        XCTAssertNil(memory.data)
        try store.save(journal)

        memory.data = Data("not json".utf8)
        XCTAssertNil(store.load(), "a malformed journal reads as none")
        memory.data = Data(#"{"v":2,"operationId":"\#(operation.uuidString)","deviceKeyID":"d","createdAtMs":1}"#.utf8)
        XCTAssertNil(store.load(), "an unknown version reads as none")
        XCTAssertTrue(store.clear())
        XCTAssertNil(memory.data)
        memory.failWrites = true
        XCTAssertThrowsError(try store.save(journal))
    }

    // MARK: Entry

    func testThirdChoiceAppearsOnlyWhenTheAccountExistsWithoutAnEnvelope() async throws {
        let f = try await makeFixture()
        XCTAssertFalse(f.model.canStartOver, "nothing is known before the account probe")
        await f.model.beginSetup()
        XCTAssertEqual(f.model.phase, .chooseJoinMethod)
        XCTAssertTrue(f.model.canStartOver)

        let empty = try await makeFixture(accountExists: false)
        await empty.model.beginSetup()
        XCTAssertEqual(empty.model.phase, .introduction)
        XCTAssertFalse(empty.model.canStartOver, "an empty account has nothing to start over from")
        empty.model.showStartOver()
        XCTAssertEqual(empty.model.phase, .introduction)

        let unwired = KeyLayerViewModel(manager: f.manager, beginEnrollment: {},
                                        recoveryConfirmationRequired: { false })
        await unwired.beginSetup()
        XCTAssertFalse(unwired.canStartOver, "without a journal store the choice is hidden")
    }

    func testCancelledSignInReturnsToTheExplanationAndSendsNothing() async throws {
        let f = try await makeFixture(signIns: [.cancelled])
        await requestStartOver(f)
        XCTAssertEqual(f.model.phase, .resetExplanation)
        XCTAssertNil(f.model.inputError)
        XCTAssertTrue(f.api.resetRequestPuts.isEmpty)
        XCTAssertNil(f.journal.data)

        let wrong = try await makeFixture(signIns: [.wrongAccount])
        await requestStartOver(wrong)
        XCTAssertEqual(wrong.model.phase, .resetExplanation)
        XCTAssertEqual(wrong.model.inputError, ResetRequestStrings.signInWrongAccount)
        XCTAssertTrue(wrong.api.resetRequestPuts.isEmpty)
    }

    // MARK: Request answers

    func testPendingAnswerJournalsFirstWithdrawsTicketsAndWaits() async throws {
        let f = try await makeFixture()
        let ownKey = try f.provider.loadOrCreatePrivateKey().publicKey.rawRepresentation
        f.api.pendingSummaries = [
            JoinRequestSummaryDTO(requestId: "own-ticket", requestingPublicKey: ownKey, name: "Mac",
                                  platform: "macos", status: "pending", createdAt: Date()),
            JoinRequestSummaryDTO(requestId: "other-ticket", requestingPublicKey: Data([7]), name: "Mac",
                                  platform: "macos", status: "pending", createdAt: Date())]
        var journalAtPut: SyncResetRequestJournal?
        f.api.beforeResetRequestPut = { journalAtPut = f.journal.store.load() }

        await requestStartOver(f)

        XCTAssertEqual(f.signIns.calls, 1)
        XCTAssertEqual(f.api.denyCalls, ["own-ticket"], "only this device's ticket is withdrawn, before the request")
        let put = try XCTUnwrap(f.api.resetRequestPuts.first)
        let atPut = try XCTUnwrap(journalAtPut, "the journal is written before the PUT")
        XCTAssertEqual(atPut.operationId, put.operationId)
        XCTAssertEqual(put.deviceKeyId, try f.provider.deviceKeyId())
        XCTAssertEqual(put.publicKey, ownKey)
        guard case .waitingForReset(let executeAfter) = f.model.phase else {
            return XCTFail("expected the waiting page, got \(f.model.phase)")
        }
        let saved = try XCTUnwrap(f.journal.store.load())
        XCTAssertEqual(saved.operationId, put.operationId)
        XCTAssertEqual(saved.joinRequestId, "reset-join")
        XCTAssertEqual(saved.executeAfter!.timeIntervalSince1970, executeAfter.timeIntervalSince1970, accuracy: 0.001)
        f.model.stopPolling()
    }

    func testDevicesActiveAndRequestExistsClearTheJournal() async throws {
        let lastActive = Date(timeIntervalSince1970: 1_800_000_000)
        let f = try await makeFixture()
        f.api.resetRequestPutResults = [.failure(ResetRequestError.devicesActive(lastActiveAt: lastActive, deviceName: "Old"))]
        await requestStartOver(f)
        XCTAssertEqual(f.model.phase, .resetRefused(.devicesActive(lastActiveAt: lastActive)))
        XCTAssertNil(f.journal.data)
        f.model.leaveStartOver()
        XCTAssertEqual(f.model.phase, .chooseJoinMethod)

        let other = try await makeFixture()
        let executeAfter = Date().addingTimeInterval(3600)
        other.api.resetRequestPutResults = [.failure(ResetRequestError.requestExists(executeAfter: executeAfter))]
        await requestStartOver(other)
        XCTAssertEqual(other.model.phase, .resetRefused(.requestExists(executeAfter: executeAfter)))
        XCTAssertNil(other.journal.data)
    }

    func testStaleAuthenticationSignsInOnceMoreThenShowsTheFixedError() async throws {
        let f = try await makeFixture()
        f.api.resetRequestPutResults = [.failure(ResetRequestError.staleAuthentication)]
        await requestStartOver(f)
        XCTAssertEqual(f.signIns.calls, 2, "a stale sign-in reruns the fresh sign-in once")
        XCTAssertEqual(f.api.resetRequestPuts.count, 2)
        guard case .waitingForReset = f.model.phase else { return XCTFail("the second attempt succeeds") }
        f.model.stopPolling()

        let twice = try await makeFixture()
        twice.api.resetRequestPutResults = [.failure(ResetRequestError.staleAuthentication),
                                            .failure(ResetRequestError.staleAuthentication)]
        await requestStartOver(twice)
        XCTAssertEqual(twice.signIns.calls, 2, "only once more")
        XCTAssertEqual(twice.model.phase, .resetError(ResetRequestStrings.staleSignIn))
        XCTAssertNil(twice.journal.data, "nothing was created, so nothing stays journaled")
    }

    func testAccountNotFoundRoutesToFirstDeviceSetup() async throws {
        let f = try await makeFixture()
        f.api.resetRequestPutResults = [.failure(ResetRequestError.accountNotFound)]
        await requestStartOver(f)
        XCTAssertEqual(f.model.phase, .introduction)
        XCTAssertNil(f.journal.data)
        XCTAssertFalse(f.model.canStartOver)
    }

    func testTransportFailureKeepsTheJournalAndRetryReplaysTheOperation() async throws {
        let f = try await makeFixture()
        f.api.resetRequestPutResults = [.failure(KeyAPIError.transport(URLError(.notConnectedToInternet)))]
        await requestStartOver(f)
        XCTAssertEqual(f.model.phase, .resetError(ResetRequestStrings.requestFailed))
        let kept = try XCTUnwrap(f.journal.store.load())
        XCTAssertNil(kept.executeAfter)

        // The lost PUT may have created the request: its join row is now this key's pending ticket.
        let ownKey = try f.provider.loadOrCreatePrivateKey().publicKey.rawRepresentation
        f.api.pendingSummaries = [JoinRequestSummaryDTO(requestId: "reset-join", requestingPublicKey: ownKey, name: "Mac",
                                                        platform: "macos", status: "pending", createdAt: Date())]
        await f.model.retryReset()
        XCTAssertEqual(f.api.resetRequestGets, [kept.operationId], "Retry first asks whether the operation exists")
        XCTAssertEqual(f.signIns.calls, 1, "a replay needs no second sign-in while it is fresh")
        XCTAssertEqual(f.api.denyCalls, [], "a replay withdraws nothing: the request's own join row must survive")
        XCTAssertEqual(f.api.resetRequestPuts.map(\.operationId), [kept.operationId, kept.operationId])
        guard case .waitingForReset = f.model.phase else { return XCTFail("Retry reaches the waiting page") }
        f.model.stopPolling()
    }

    /// Codex review of PR #378, findings 2 and 3: the first `PUT` created the request and its
    /// answer was lost. A replayed `PUT` would be refused once the sign-in is older than the
    /// server's window (`stale_authentication`, checked before the operation is looked up) or
    /// the Mac was renamed (`reset_request_conflict`), and the client used to drop the journal
    /// of a request that was still pending. Retry reads the status under the same operation.
    func testRetryAfterALostAnswerReadsTheExistingRequestInsteadOfSendingAgain() async throws {
        let f = try await makeFixture()
        f.api.resetRequestPutResults = [.failure(KeyAPIError.transport(URLError(.networkConnectionLost))),
                                        .failure(ResetRequestError.staleAuthentication)]
        await requestStartOver(f)
        let kept = try XCTUnwrap(f.journal.store.load())
        let executeAfter = Date().addingTimeInterval(3600)
        f.api.resetRequestGetResults = [.success(pending(kept.operationId, executeAfter: executeAfter))]
        await f.model.retryReset()
        XCTAssertEqual(f.api.resetRequestPuts.count, 1, "an existing request is not sent again")
        XCTAssertEqual(f.signIns.calls, 1, "and needs no second sign-in")
        XCTAssertEqual(f.model.phase, .waitingForReset(executeAfter: executeAfter))
        let confirmed = try XCTUnwrap(f.journal.store.load())
        XCTAssertEqual(confirmed.operationId, kept.operationId, "the original operation stays journaled")
        XCTAssertEqual(confirmed.joinRequestId, "reset-join")
        f.model.stopPolling()

        // The same through the explanation page (Back, Start over, Continue, a new sign-in).
        let g = try await makeFixture()
        g.api.resetRequestPutResults = [.failure(KeyAPIError.transport(URLError(.networkConnectionLost)))]
        await requestStartOver(g)
        let original = try XCTUnwrap(g.journal.store.load())
        g.model.leaveStartOver()
        g.model.showStartOver()
        g.api.resetRequestGetResults = [.success(pending(original.operationId, executeAfter: executeAfter))]
        await g.model.continueStartOver()
        XCTAssertEqual(g.api.resetRequestPuts.count, 1)
        XCTAssertEqual(g.api.denyCalls, [], "the request's own join row is not withdrawn")
        XCTAssertEqual(g.model.phase, .waitingForReset(executeAfter: executeAfter))
        XCTAssertEqual(g.journal.store.load()?.operationId, original.operationId)
        g.model.stopPolling()
    }

    func testRetryKeepsTheJournalWhileTheExistingRequestCannotBeRead() async throws {
        let f = try await makeFixture()
        f.api.resetRequestPutResults = [.failure(KeyAPIError.transport(URLError(.networkConnectionLost)))]
        await requestStartOver(f)
        let kept = try XCTUnwrap(f.journal.store.load())

        // Offline: nothing is sent, the journal stays.
        f.api.resetRequestGetResults = [.failure(KeyAPIError.transport(URLError(.notConnectedToInternet)))]
        await f.model.retryReset()
        XCTAssertEqual(f.api.resetRequestPuts.count, 1)
        XCTAssertEqual(f.model.phase, .resetError(ResetRequestStrings.requestFailed))
        XCTAssertEqual(f.journal.store.load(), kept)

        // The operation appears between the question and the replay, under this Mac's old
        // name: the conflict says it exists, so the journal stays and the next Retry reads it.
        f.api.resetRequestPutResults = [.failure(ResetRequestError.conflict)]
        await f.model.retryReset()
        XCTAssertEqual(f.api.resetRequestPuts.count, 2)
        XCTAssertEqual(f.model.phase, .resetError(ResetRequestStrings.requestFailed))
        XCTAssertEqual(f.journal.store.load(), kept, "a conflict keeps the journal")
        let executeAfter = Date().addingTimeInterval(3600)
        f.api.resetRequestGetResults = [.success(pending(kept.operationId, executeAfter: executeAfter))]
        await f.model.retryReset()
        XCTAssertEqual(f.api.resetRequestPuts.count, 2)
        XCTAssertEqual(f.model.phase, .waitingForReset(executeAfter: executeAfter))
        f.model.stopPolling()
    }

    /// Codex review of `b150ee1e`, finding 2: the question before a repeated `PUT` answers
    /// 404 while the first `PUT` is still on its way, and the repeated `PUT` is refused for a
    /// stale sign-in. The first one may still create the request, so the operation stays
    /// journaled through the second sign-in, which asks about it again, and when that sign-in
    /// is abandoned.
    func testAStaleSignInKeepsAnOperationJournaledByAnEarlierAttempt() async throws {
        let executeAfter = Date().addingTimeInterval(3600)
        let f = try await makeFixture(signIns: [.signedIn, .cancelled])
        f.api.resetRequestPutResults = [.failure(KeyAPIError.transport(URLError(.networkConnectionLost))),
                                        .failure(ResetRequestError.staleAuthentication)]
        await requestStartOver(f)
        let kept = try XCTUnwrap(f.journal.store.load())
        await f.model.retryReset()  // GET 404, PUT stale, the second sign-in is cancelled
        XCTAssertEqual(f.api.resetRequestGets, [kept.operationId])
        XCTAssertEqual(f.api.resetRequestPuts.count, 2)
        XCTAssertEqual(f.signIns.calls, 2)
        XCTAssertEqual(f.model.phase, .resetExplanation)
        XCTAssertEqual(f.journal.store.load(), kept, "the first PUT may still create the request")

        // Continue: after the sign-in the same operation is asked about, and it is there.
        f.api.resetRequestGetResults = [.success(pending(kept.operationId, executeAfter: executeAfter))]
        await f.model.continueStartOver()
        XCTAssertEqual(f.api.resetRequestGets, [kept.operationId, kept.operationId])
        XCTAssertEqual(f.api.resetRequestPuts.count, 2, "an existing request is not sent again")
        XCTAssertEqual(f.model.phase, .waitingForReset(executeAfter: executeAfter))
        XCTAssertEqual(f.journal.store.load()?.operationId, kept.operationId)
        f.model.stopPolling()

        // The second sign-in completes: it reads the request the first PUT created meanwhile.
        let g = try await makeFixture()
        g.api.resetRequestPutResults = [.failure(KeyAPIError.transport(URLError(.networkConnectionLost))),
                                        .failure(ResetRequestError.staleAuthentication)]
        await requestStartOver(g)
        let original = try XCTUnwrap(g.journal.store.load())
        g.api.resetRequestGetResults = [.failure(ResetRequestError.notFound),
                                        .success(pending(original.operationId, executeAfter: executeAfter))]
        await g.model.retryReset()
        XCTAssertEqual(g.signIns.calls, 2)
        XCTAssertEqual(g.api.resetRequestPuts.count, 2)
        XCTAssertEqual(g.model.phase, .waitingForReset(executeAfter: executeAfter))
        XCTAssertEqual(g.journal.store.load()?.operationId, original.operationId)
        g.model.stopPolling()

        // Still unknown to the server after the second sign-in: sent again under the same
        // operation; a second stale refusal shows the fixed copy and keeps the journal.
        let h = try await makeFixture()
        h.api.resetRequestPutResults = [.failure(KeyAPIError.transport(URLError(.networkConnectionLost))),
                                        .failure(ResetRequestError.staleAuthentication),
                                        .failure(ResetRequestError.staleAuthentication)]
        await requestStartOver(h)
        let first = try XCTUnwrap(h.journal.store.load())
        await h.model.retryReset()
        XCTAssertEqual(h.api.resetRequestPuts.map(\.operationId), [first.operationId, first.operationId, first.operationId])
        XCTAssertEqual(h.model.phase, .resetError(ResetRequestStrings.staleSignIn))
        XCTAssertEqual(h.journal.store.load(), first)
    }

    func testDefinitiveRefusalDropsTheJournal() async throws {
        let f = try await makeFixture()
        f.api.resetRequestPutResults = [.failure(ResetRequestError.deviceKnown)]
        await requestStartOver(f)
        XCTAssertEqual(f.model.phase, .resetError(ResetRequestStrings.requestFailed))
        XCTAssertNil(f.journal.data)
        await f.model.retryReset()
        XCTAssertEqual(f.model.phase, .resetExplanation, "with nothing journaled, Retry starts from the explanation")
    }

    // MARK: Poll answers

    /// A journaled request, confirmed by the server, as a reopened window finds it.
    private func journaled(executeAfter: Date = Date().addingTimeInterval(48 * 3600))
        async throws -> (Fixture, UUID) {
        let journal = MemoryJournal()
        let operation = UUID()
        let provider = AccountKeyManagerTests.FakeDeviceKeyProvider()
        try journal.store.save(SyncResetRequestJournal(operationId: operation, deviceKeyID: try provider.deviceKeyId(),
                                                       createdAt: Date()).confirmed(executeAfter: executeAfter,
                                                                                    joinRequestId: "reset-join"))
        return (try await makeFixture(journal: journal, provider: provider), operation)
    }

    func testReopenedWindowLandsOnTheWaitingPage() async throws {
        let executeAfter = Date().addingTimeInterval(3600)
        let (f, operation) = try await journaled(executeAfter: executeAfter)
        f.api.resetRequestGetResults = [.success(pending(operation, executeAfter: executeAfter))]
        await f.model.beginSetup()
        XCTAssertEqual(f.api.resetRequestGets, [operation], "each (re)open asks the server")
        guard case .waitingForReset(let shown) = f.model.phase else {
            return XCTFail("expected the waiting page, got \(f.model.phase)")
        }
        XCTAssertEqual(shown.timeIntervalSince1970, executeAfter.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertTrue(f.model.canStartOver)

        // Offline on reopen: still the waiting page from the journal, with the error.
        let (offline, _) = try await journaled(executeAfter: executeAfter)
        offline.api.resetRequestGetResults = [.failure(KeyAPIError.transport(URLError(.notConnectedToInternet)))]
        await offline.model.beginSetup()
        guard case .waitingForReset = offline.model.phase else { return XCTFail("the journal's date is shown") }
        XCTAssertEqual(offline.model.inputError, KeyLayerStrings.connectionFailed)
        XCTAssertNotNil(offline.journal.data, "a transport error keeps the journal")
        f.model.stopPolling()
        offline.model.stopPolling()
    }

    func testApprovedContinuesThroughTheApprovedJoin() async throws {
        let (f, operation) = try await journaled()
        let ark = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let envelope = try PhiKeyCrypto.sealToPublicKey(ark, recipient: try f.provider.loadOrCreatePrivateKey().publicKey)
        f.api.joinRequests["reset-join"] = JoinRequestDTO(requestId: "reset-join", requestingPublicKey: Data(),
            name: "Mac", platform: "macos", status: "approved", grantedArkEnvelope: envelope,
            createdAt: Date(), resolvedByDeviceKeyId: "dev-old")
        f.api.resetRequestGetResults = [.success(pending(operation, status: "approved"))]
        var verified = 0
        f.model.onVerified = { verified += 1 }
        await f.model.beginSetup()
        XCTAssertEqual(f.model.phase, .readyToPair)
        XCTAssertEqual(verified, 1)
        XCTAssertNotNil(f.manager.currentARK)
        XCTAssertEqual(f.api.postDeviceCalls, 1, "this Mac registers as an ordinary approved join")
        XCTAssertNil(f.journal.data)
        XCTAssertTrue(f.api.resetRequestExecutes.isEmpty, "nothing is deleted")
    }

    func testDeniedBlockedExpiredAndCancelledEndTheRequest() async throws {
        let cases: [(String, KeyLayerPhase)] = [
            ("denied", .resetRefused(.denied)),
            ("blocked", .resetRefused(.devicesActive(lastActiveAt: nil))),
            ("expired", .resetRefused(.expired)),
            ("cancelled", .chooseJoinMethod)]
        for (status, phase) in cases {
            let (f, operation) = try await journaled()
            f.api.resetRequestGetResults = [.success(pending(operation, status: status))]
            await f.model.beginSetup()
            XCTAssertEqual(f.model.phase, phase, status)
            XCTAssertNil(f.journal.data, "\(status) clears the journal")
        }
        let (expired, operation) = try await journaled()
        expired.api.resetRequestGetResults = [.success(pending(operation, status: "expired"))]
        await expired.model.beginSetup()
        expired.model.startOverAgain()
        XCTAssertEqual(expired.model.phase, .resetExplanation, "an expired request offers to start over again")
    }

    func testRequestGoneOnTheServerRerunsTheAccountProbe() async throws {
        let (f, _) = try await journaled()
        f.api.resetRequestGetResults = []  // 404 reset_request_not_found
        await f.model.beginSetup()
        XCTAssertEqual(f.model.phase, .chooseJoinMethod, "the account still exists: back to the join choice")
        XCTAssertNil(f.journal.data)
    }

    // MARK: Execution

    /// Codex review of PR #378, finding 1: a window opened by the ordinary setup entry on a
    /// request past its date deleted the account's sync data at once. It asks first.
    func testReopenPastTheDateAsksBeforeExecuting() async throws {
        let past = Date().addingTimeInterval(-60)
        let (f, operation) = try await journaled(executeAfter: past)
        f.api.resetRequestGetResults = [.success(pending(operation, executeAfter: past))]
        await f.model.beginSetup()
        XCTAssertEqual(f.model.phase, .resetReady)
        XCTAssertTrue(f.api.resetRequestExecutes.isEmpty, "nothing is deleted without Continue")
        XCTAssertNotNil(f.journal.data)

        // Continue offline: back on the ready page with the error, still nothing executed.
        f.api.resetRequestGetResults = [.failure(KeyAPIError.transport(URLError(.notConnectedToInternet)))]
        await f.model.continueReadyStartOver()
        XCTAssertEqual(f.model.phase, .resetReady)
        XCTAssertEqual(f.model.inputError, KeyLayerStrings.connectionFailed)
        XCTAssertTrue(f.api.resetRequestExecutes.isEmpty)

        f.api.resetRequestGetResults = [.success(pending(operation, executeAfter: past))]
        await f.model.continueReadyStartOver()
        XCTAssertEqual(f.api.resetRequestExecutes.map(\.operationId), [operation])
        XCTAssertNil(f.journal.data)
        XCTAssertEqual(f.model.phase, .introduction)

        // Cancel request on the ready page withdraws it: the user joins another way.
        let (g, op2) = try await journaled(executeAfter: past)
        g.api.resetRequestGetResults = [.success(pending(op2, executeAfter: past))]
        await g.model.beginSetup()
        XCTAssertEqual(g.model.phase, .resetReady)
        await g.model.cancelResetRequest()
        XCTAssertEqual(g.api.resetRequestCancels.map(\.operationId), [op2])
        XCTAssertTrue(g.api.resetRequestExecutes.isEmpty)
        XCTAssertNil(g.journal.data)
        XCTAssertEqual(g.model.phase, .chooseJoinMethod)
    }

    /// The same for a request whose creation was never confirmed (the Settings row cannot be
    /// ready without a date, so only the ordinary entry reaches it) and for Try again.
    func testAnUnconfirmedRequestFoundPastItsDateAsksBeforeExecuting() async throws {
        let past = Date().addingTimeInterval(-60)
        let journal = MemoryJournal()
        let operation = UUID()
        let provider = AccountKeyManagerTests.FakeDeviceKeyProvider()
        try journal.store.save(SyncResetRequestJournal(operationId: operation, deviceKeyID: try provider.deviceKeyId(),
                                                       createdAt: Date()))
        let f = try await makeFixture(journal: journal, provider: provider)
        f.api.resetRequestGetResults = [.success(pending(operation, executeAfter: past))]
        await f.model.beginSetup()
        XCTAssertEqual(f.model.phase, .resetReady)
        XCTAssertTrue(f.api.resetRequestExecutes.isEmpty)
        XCTAssertNotNil(f.journal.store.load()?.executeAfter, "the answer is journaled")

        let g = try await makeFixture()
        g.api.resetRequestPutResults = [.failure(KeyAPIError.transport(URLError(.networkConnectionLost)))]
        await requestStartOver(g)
        let kept = try XCTUnwrap(g.journal.store.load())
        g.api.resetRequestGetResults = [.success(pending(kept.operationId, executeAfter: past))]
        await g.model.retryReset()
        XCTAssertEqual(g.model.phase, .resetReady)
        XCTAssertTrue(g.api.resetRequestExecutes.isEmpty)
    }

    /// The window that made the request and stays open on its waiting page executes at the
    /// date. A window that only found the request (reopened, the ordinary setup entry) asks,
    /// however long its waiting page stays open: Codex review of `cb4d613c`, finding 2.
    func testOnlyTheWindowThatMadeTheRequestExecutesAtTheDate() async throws {
        let ahead = Date().addingTimeInterval(3600)
        let past = Date().addingTimeInterval(-1)
        let f = try await makeFixture()
        f.api.resetRequestPutResults = [.success(pending(UUID(), executeAfter: ahead))]
        await requestStartOver(f)
        XCTAssertEqual(f.model.phase, .waitingForReset(executeAfter: ahead))
        let operation = try XCTUnwrap(f.journal.store.load()).operationId
        f.api.resetRequestGetResults = [.success(pending(operation, executeAfter: past))]
        await f.model.pollResetOnce()
        XCTAssertEqual(f.api.resetRequestExecutes.map(\.operationId), [operation])
        XCTAssertEqual(f.model.phase, .introduction)

        let (g, found) = try await journaled(executeAfter: ahead)
        g.api.resetRequestGetResults = [.success(pending(found, executeAfter: ahead)),
                                        .success(pending(found, executeAfter: past)),
                                        .success(pending(found, executeAfter: past))]
        await g.model.beginSetup()
        XCTAssertEqual(g.model.phase, .waitingForReset(executeAfter: ahead))
        await g.model.pollResetOnce()
        XCTAssertEqual(g.model.phase, .resetReady)
        XCTAssertTrue(g.api.resetRequestExecutes.isEmpty, "a found request is not executed without Continue")
        await g.model.continueReadyStartOver()
        XCTAssertEqual(g.api.resetRequestExecutes.map(\.operationId), [found])
    }

    /// Continue on the Settings row **Ready to start over** opens the window confirmed.
    func testPendingPastTheDateExecutesAndRoutesToFirstDeviceSetup() async throws {
        let past = Date().addingTimeInterval(-60)
        let (f, operation) = try await journaled(executeAfter: past)
        f.api.resetRequestGetResults = [.success(pending(operation, executeAfter: past))]
        await f.model.beginSetup(startOverConfirmed: true)
        XCTAssertEqual(f.api.resetRequestExecutes.map(\.operationId), [operation])
        XCTAssertEqual(f.api.resetRequestExecutes.first?.deviceKeyId, try f.provider.deviceKeyId())
        XCTAssertNil(f.journal.data)
        XCTAssertEqual(f.model.phase, .introduction, "the emptied account sends setup to first-device bootstrap")
    }

    func testExecuteNotFoundCountsAsDone() async throws {
        let past = Date().addingTimeInterval(-60)
        let (f, operation) = try await journaled(executeAfter: past)
        f.api.resetRequestGetResults = [.success(pending(operation, executeAfter: past))]
        f.api.resetRequestExecuteErrors = [ResetRequestError.notFound]
        f.api.account = nil  // the row went with the account
        f.api.initialized = false
        await f.model.beginSetup(startOverConfirmed: true)
        XCTAssertNil(f.journal.data)
        XCTAssertEqual(f.model.phase, .introduction)
    }

    func testExecuteTooEarlyKeepsWaitingWithTheServersDate() async throws {
        let past = Date().addingTimeInterval(-60)
        let serverDate = Date().addingTimeInterval(600)
        let (f, operation) = try await journaled(executeAfter: past)
        f.api.resetRequestGetResults = [.success(pending(operation, executeAfter: past))]
        f.api.resetRequestExecuteErrors = [ResetRequestError.tooEarly(executeAfter: serverDate)]
        await f.model.beginSetup(startOverConfirmed: true)
        XCTAssertEqual(f.model.phase, .waitingForReset(executeAfter: serverDate))
        XCTAssertNotNil(f.journal.data, "still pending")
        XCTAssertEqual(f.journal.store.load()!.executeAfter!.timeIntervalSince1970,
                       serverDate.timeIntervalSince1970, accuracy: 0.001)
        f.model.stopPolling()
    }

    func testExecuteDevicesActiveAndOtherFailures() async throws {
        let past = Date().addingTimeInterval(-60)
        let lastActive = Date(timeIntervalSince1970: 1_800_000_000)
        let (f, operation) = try await journaled(executeAfter: past)
        f.api.resetRequestGetResults = [.success(pending(operation, executeAfter: past))]
        f.api.resetRequestExecuteErrors = [ResetRequestError.devicesActive(lastActiveAt: lastActive, deviceName: nil)]
        await f.model.beginSetup(startOverConfirmed: true)
        XCTAssertEqual(f.model.phase, .resetRefused(.devicesActive(lastActiveAt: lastActive)))
        XCTAssertNil(f.journal.data)

        let (g, op2) = try await journaled(executeAfter: past)
        g.api.resetRequestGetResults = [.success(pending(op2, executeAfter: past)), .success(pending(op2, executeAfter: past))]
        g.api.resetRequestExecuteErrors = [KeyAPIError.http(500, "")]
        await g.model.beginSetup(startOverConfirmed: true)
        XCTAssertEqual(g.model.phase, .resetError(ResetRequestStrings.executeFailed))
        XCTAssertNotNil(g.journal.data, "an unknown outcome keeps the journal")
        await g.model.retryReset()
        XCTAssertEqual(g.api.resetRequestExecutes.count, 2, "Retry asks again and executes")
        XCTAssertEqual(g.model.phase, .introduction)
        XCTAssertNil(g.journal.data)
    }

    // MARK: Cancel

    func testCancelRequestWithdrawsAndClearsOrKeepsOnTransportFailure() async throws {
        let (f, operation) = try await journaled()
        f.api.resetRequestGetResults = [.success(pending(operation))]
        await f.model.beginSetup()
        f.api.resetRequestCancelError = KeyAPIError.transport(URLError(.notConnectedToInternet))
        await f.model.cancelResetRequest()
        guard case .waitingForReset = f.model.phase else { return XCTFail("a failed cancel stays on the waiting page") }
        XCTAssertEqual(f.model.inputError, ResetRequestStrings.cancelFailed)
        XCTAssertNotNil(f.journal.data)

        f.api.resetRequestCancelError = nil
        await f.model.cancelResetRequest()
        XCTAssertEqual(f.model.phase, .chooseJoinMethod)
        XCTAssertNil(f.journal.data)
        XCTAssertEqual(f.api.resetRequestCancels.map(\.operationId), [operation, operation])

        // Already resolved on the server: nothing left to withdraw, which counts as done.
        let (g, op2) = try await journaled()
        g.api.resetRequestGetResults = [.success(pending(op2))]
        await g.model.beginSetup()
        g.api.resetRequestCancelError = ResetRequestError.notPending(status: "denied")
        await g.model.cancelResetRequest()
        XCTAssertEqual(g.model.phase, .chooseJoinMethod)
        XCTAssertNil(g.journal.data)
    }

    /// Codex review of `b150ee1e`, finding 1: Cancel request failed offline on the waiting
    /// page, the poll went on with the window's agreement, and the request was executed when
    /// the network came back after the date. A pressed Cancel request takes the agreement
    /// back: the request is executed only by Continue on the ready page.
    func testAFailedCancelTakesBackTheAgreementToExecute() async throws {
        let ahead = Date().addingTimeInterval(3600)
        let past = Date().addingTimeInterval(-1)
        let f = try await makeFixture()
        f.api.resetRequestPutResults = [.success(pending(UUID(), executeAfter: ahead))]
        await requestStartOver(f)  // this window made the request: it would execute at the date
        XCTAssertEqual(f.model.phase, .waitingForReset(executeAfter: ahead))
        let operation = try XCTUnwrap(f.journal.store.load()).operationId
        f.api.resetRequestCancelError = KeyAPIError.transport(URLError(.notConnectedToInternet))
        await f.model.cancelResetRequest()
        XCTAssertEqual(f.model.phase, .waitingForReset(executeAfter: ahead))
        XCTAssertEqual(f.model.inputError, ResetRequestStrings.cancelFailed)

        // Back online before the date: the waiting page does not agree again.
        f.api.resetRequestGetResults = [.success(pending(operation, executeAfter: ahead)),
                                        .success(pending(operation, executeAfter: past))]
        await f.model.pollResetOnce()
        XCTAssertEqual(f.model.phase, .waitingForReset(executeAfter: ahead))
        await f.model.pollResetOnce()
        XCTAssertEqual(f.model.phase, .resetReady, "past the date the window asks")
        XCTAssertTrue(f.api.resetRequestExecutes.isEmpty, "a request the user tried to cancel is not executed")
        XCTAssertNotNil(f.journal.data)

        // Cancel request works again from the ready page.
        f.api.resetRequestCancelError = nil
        await f.model.cancelResetRequest()
        XCTAssertEqual(f.model.phase, .chooseJoinMethod)
        XCTAssertTrue(f.api.resetRequestExecutes.isEmpty)
        XCTAssertNil(f.journal.data)

        // A new request made in the same window is its own: it executes at its date.
        f.model.showStartOver()
        f.api.resetRequestPutResults = [.success(pending(UUID(), executeAfter: ahead))]
        await f.model.continueStartOver()
        let second = try XCTUnwrap(f.journal.store.load()).operationId
        XCTAssertNotEqual(second, operation)
        f.api.resetRequestGetResults = [.success(pending(second, executeAfter: past))]
        await f.model.pollResetOnce()
        XCTAssertEqual(f.api.resetRequestExecutes.map(\.operationId), [second])

        // Continue on the ready page is the explicit confirmation that executes it.
        let g = try await makeFixture()
        g.api.resetRequestPutResults = [.success(pending(UUID(), executeAfter: ahead))]
        await requestStartOver(g)
        let op2 = try XCTUnwrap(g.journal.store.load()).operationId
        g.api.resetRequestCancelError = KeyAPIError.transport(URLError(.notConnectedToInternet))
        await g.model.cancelResetRequest()
        g.api.resetRequestGetResults = [.success(pending(op2, executeAfter: past)),
                                        .success(pending(op2, executeAfter: past))]
        await g.model.pollResetOnce()
        XCTAssertEqual(g.model.phase, .resetReady)
        await g.model.continueReadyStartOver()
        XCTAssertEqual(g.api.resetRequestExecutes.map(\.operationId), [op2])
        XCTAssertEqual(g.model.phase, .introduction)

        // The same in a window opened by Continue on the Settings row, held on the waiting
        // page by a failed status read.
        let (h, op3) = try await journaled(executeAfter: past)
        h.api.resetRequestGetResults = [.failure(KeyAPIError.transport(URLError(.notConnectedToInternet)))]
        await h.model.beginSetup(startOverConfirmed: true)
        guard case .waitingForReset = h.model.phase else { return XCTFail("the journal's date stays on the waiting page") }
        h.api.resetRequestCancelError = KeyAPIError.transport(URLError(.notConnectedToInternet))
        await h.model.cancelResetRequest()
        h.api.resetRequestGetResults = [.success(pending(op3, executeAfter: past))]
        await h.model.pollResetOnce()
        XCTAssertEqual(h.model.phase, .resetReady)
        XCTAssertTrue(h.api.resetRequestExecutes.isEmpty)
    }

    /// Codex reviews of `6b05d803` and `cb4d613c`: after the failed cancel the user closed the
    /// window and opened setup again before the date. The new window showed the waiting page
    /// with the date ahead, took that as agreement and executed at the date. A window never
    /// executes a request it did not make, so nothing has to be remembered for it to ask, and
    /// a journal that cannot be written changes nothing.
    func testAFailedCancelIsNotExecutedByALaterWindow() async throws {
        let ahead = Date().addingTimeInterval(3600)
        let past = Date().addingTimeInterval(-1)
        let f = try await makeFixture()
        f.api.resetRequestPutResults = [.success(pending(UUID(), executeAfter: ahead))]
        await requestStartOver(f)
        let operation = try XCTUnwrap(f.journal.store.load()).operationId
        f.journal.failWrites = true  // nothing can be persisted about the cancel
        f.api.resetRequestCancelError = KeyAPIError.transport(URLError(.notConnectedToInternet))
        await f.model.cancelResetRequest()
        XCTAssertNotNil(f.journal.data)
        f.model.cancelFlow()  // Close

        // Back online, the ordinary setup entry before the date, the window left open.
        let g = try await makeFixture(journal: f.journal, api: f.api, provider: f.provider)
        g.api.resetRequestGetResults = [.success(pending(operation, executeAfter: ahead)),
                                        .success(pending(operation, executeAfter: past))]
        await g.model.beginSetup()
        XCTAssertEqual(g.model.phase, .waitingForReset(executeAfter: ahead))
        await g.model.pollResetOnce()
        XCTAssertEqual(g.model.phase, .resetReady)
        XCTAssertTrue(g.api.resetRequestExecutes.isEmpty, "a request the user tried to cancel is not executed")
        g.model.cancelFlow()

        // The same for a window opened after the date, and Continue there executes.
        f.journal.failWrites = false
        let h = try await makeFixture(journal: f.journal, api: f.api, provider: f.provider)
        h.api.resetRequestGetResults = [.success(pending(operation, executeAfter: past)),
                                        .success(pending(operation, executeAfter: past))]
        await h.model.beginSetup()
        XCTAssertEqual(h.model.phase, .resetReady)
        XCTAssertTrue(h.api.resetRequestExecutes.isEmpty)
        await h.model.continueReadyStartOver()
        XCTAssertEqual(h.api.resetRequestExecutes.map(\.operationId), [operation])
        XCTAssertNil(h.journal.data)
    }

    /// A cancel from Settings → Sync that fails offline: setup opened afterwards asks too.
    func testAFailedCancelFromSettingsIsNotExecutedBySetup() async throws {
        let ahead = Date().addingTimeInterval(3600)
        let past = Date().addingTimeInterval(-1)
        let (f, operation) = try await journaled(executeAfter: ahead)
        let controller = SyncKeyController(
            manager: f.manager,
            approvals: DeviceApprovalService(api: f.api, keyManager: f.manager, deviceKeyProvider: f.provider),
            profileKeys: ProfileKeyManager(api: f.api, keyManager: f.manager,
                                           mappingStore: ProfileKeyManagerTests.MemoryMappingStore()),
            localProfilesProvider: { [] }, notifyChromium: {},
            resetRequestJournal: f.journal.store)
        f.api.resetRequestCancelError = KeyAPIError.transport(URLError(.notConnectedToInternet))
        do {
            try await controller.cancelResetRequest()
            XCTFail("an offline cancel throws")
        } catch {}
        XCTAssertEqual(f.journal.store.load()?.operationId, operation)

        f.api.resetRequestGetResults = [.success(pending(operation, executeAfter: ahead)),
                                        .success(pending(operation, executeAfter: past))]
        await f.model.beginSetup()
        XCTAssertEqual(f.model.phase, .waitingForReset(executeAfter: ahead))
        await f.model.pollResetOnce()
        XCTAssertEqual(f.model.phase, .resetReady)
        XCTAssertTrue(f.api.resetRequestExecutes.isEmpty)

        f.api.resetRequestCancelError = nil
        try await controller.cancelResetRequest()
        XCTAssertNil(f.journal.data, "an online cancel drops the journal")
    }

    /// Codex review of `cb4d613c`, finding 1: window A asked about the old request and was
    /// closed; window B got 404 and made a new request; then A's 404 arrived and cleared the
    /// journal of B's request, which stayed pending on the server with no way to see or cancel
    /// it. An answer clears the journal only while it holds the operation the answer is about.
    func testALateAnswerFromAClosedWindowLeavesANewRequestJournaled() async throws {
        let (a, old) = try await journaled()
        let (held, release) = AsyncStream<Void>.makeStream()
        a.api.beforeResetRequestGetOnce = { for await _ in held { break } }
        let windowA = Task { @MainActor in await a.model.beginSetup() }
        for _ in 0..<400 where a.api.resetRequestGets.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(a.api.resetRequestGets, [old], "A's status read is in flight")
        a.model.cancelFlow()  // Close

        let b = try await makeFixture(journal: a.journal, api: a.api, provider: a.provider)
        await b.model.beginSetup()  // 404: the old request is gone
        XCTAssertEqual(b.model.phase, .chooseJoinMethod)
        XCTAssertNil(b.journal.data)
        b.model.showStartOver()
        await b.model.continueStartOver()
        guard case .waitingForReset = b.model.phase else { return XCTFail("B's request waits") }
        let new = try XCTUnwrap(b.journal.store.load())
        XCTAssertNotEqual(new.operationId, old)

        release.finish()  // A's 404 arrives now
        await windowA.value
        XCTAssertEqual(b.journal.store.load(), new, "the new request stays journaled")
        guard case .waitingForReset = b.model.phase else { return XCTFail("B is untouched") }
        b.model.stopPolling()
    }

    /// The mirror case: the window is closed while its `PUT` is on the way, a new window asks
    /// about the operation before the server has created it, gets 404 and drops the journal,
    /// and then the `PUT` answers pending. The request exists, so it is journaled again.
    func testAPendingAnswerAfterTheWindowClosedIsJournaled() async throws {
        let a = try await makeFixture()
        let (held, release) = AsyncStream<Void>.makeStream()
        a.api.beforeResetRequestPutAnswerOnce = { for await _ in held { break } }
        let windowA = Task { @MainActor in await self.requestStartOver(a) }
        for _ in 0..<400 where a.api.resetRequestPuts.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let operation = try XCTUnwrap(a.journal.store.load()).operationId
        a.model.cancelFlow()  // Close

        let b = try await makeFixture(journal: a.journal, api: a.api, provider: a.provider)
        await b.model.beginSetup()  // 404: not created yet
        XCTAssertEqual(b.model.phase, .chooseJoinMethod)
        XCTAssertNil(b.journal.data)

        release.finish()  // the PUT is answered: pending
        await windowA.value
        let restored = try XCTUnwrap(a.journal.store.load())
        XCTAssertEqual(restored.operationId, operation)
        XCTAssertNotNil(restored.executeAfter)
        XCTAssertEqual(b.model.phase, .chooseJoinMethod, "the open window is not moved")
    }

    func testClosingTheWindowKeepsTheRequest() async throws {
        let (f, operation) = try await journaled()
        f.api.resetRequestGetResults = [.success(pending(operation))]
        await f.model.beginSetup()
        f.model.cancelFlow()
        XCTAssertNotNil(f.journal.data, "Close keeps the request")
        XCTAssertTrue(f.api.resetRequestCancels.isEmpty)
    }

    func testClosingDuringSignInCancelsTheSignIn() async throws {
        let f = try await makeFixture()
        // A sign-in that waits in the browser until it is cancelled.
        let model = KeyLayerViewModel(manager: f.manager, beginEnrollment: {},
                                      recoveryConfirmationRequired: { false },
                                      resetJournal: f.journal.store,
                                      reauthenticate: {
                                          try? await Task.sleep(for: .seconds(30))
                                          return .cancelled
                                      },
                                      cancelReauthentication: { f.signIns.cancels += 1 })
        await model.beginSetup()
        model.showStartOver()
        let signIn = Task { await model.continueStartOver() }
        for _ in 0..<200 where model.phase != .resetSigningIn { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.phase, .resetSigningIn)
        model.cancelStartOverSignIn()
        XCTAssertEqual(model.phase, .resetExplanation)
        XCTAssertEqual(f.signIns.cancels, 1)
        signIn.cancel()
        await signIn.value
        XCTAssertEqual(model.phase, .resetExplanation, "the abandoned sign-in result is ignored")
        XCTAssertTrue(f.api.resetRequestPuts.isEmpty)
    }

    // MARK: Leftovers

    func testAnEnrolledMacDropsALeftoverJournal() async throws {
        let api = FakeAPI()
        let provider = AccountKeyManagerTests.FakeDeviceKeyProvider()
        let owner = AccountKeyManager(api: api, deviceKeyProvider: provider)
        _ = try await owner.bootstrap()
        let journal = MemoryJournal()
        try journal.store.save(SyncResetRequestJournal(operationId: UUID(), deviceKeyID: try provider.deviceKeyId(),
                                                       createdAt: Date()))
        let f = try await makeFixture(journal: journal, api: api, provider: provider)
        await f.model.beginSetup()
        XCTAssertNil(journal.data, "an unlocked Mac has no request to wait for")
        for _ in 0..<200 where api.resetRequestCancels.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(api.resetRequestCancels.count, 1, "the leftover is withdrawn best effort")
    }
}
