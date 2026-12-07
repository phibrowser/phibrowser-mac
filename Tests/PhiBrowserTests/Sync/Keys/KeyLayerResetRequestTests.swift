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
                             store: SyncResetRequestJournalStore? = nil,
                             startOverOffered: Bool = true,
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
                                      resetJournal: store ?? journal.store,
                                      startOverOffered: startOverOffered,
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

    /// The waiting page shows the verification code of this Mac's own key, the code the Mac set
    /// up for sync shows before it lets this one join; pages that are not pending show none.
    func testThePendingPagesShowThisMacsVerificationCode() async throws {
        let f = try await makeFixture()
        await requestStartOver(f)
        guard case .waitingForReset = f.model.phase else { return XCTFail("the waiting page") }
        let own = try f.provider.loadOrCreatePrivateKey().publicKey.rawRepresentation
        XCTAssertEqual(f.model.startOverCode, PhiKeyCrypto.verificationCode(forPublicKey: own))
        XCTAssertEqual(f.api.resetRequestPuts.last?.publicKey, own, "the code is of the key the request sent")
        await f.model.cancelResetRequest()
        XCTAssertEqual(f.model.phase, .chooseJoinMethod)
        XCTAssertNil(f.model.startOverCode)
    }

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
        XCTAssertTrue(store.restore(journal), "an empty store takes the request back")
        XCTAssertEqual(store.load(), journal)

        memory.data = Data("not json".utf8)
        XCTAssertNil(store.load(), "a malformed journal reads as none")
        memory.data = Data(#"{"v":2,"operationId":"\#(operation.uuidString)","deviceKeyID":"d","createdAtMs":1}"#.utf8)
        XCTAssertNil(store.load(), "an unknown version reads as none")
        XCTAssertTrue(store.clear())
        XCTAssertNil(memory.data)
        memory.failWrites = true
        XCTAssertThrowsError(try store.save(journal))
        memory.failWrites = false

        // A store whose session has signed out writes nothing, whatever is asked of it.
        try store.save(journal)
        var signedIn = true
        let session = SyncResetRequestJournalStore(readData: { memory.data },
                                                   writeData: { memory.data = $0; return true },
                                                   mayWrite: { signedIn })
        signedIn = false
        let before = memory.data
        XCTAssertThrowsError(try session.save(journal.confirmed(executeAfter: after, joinRequestId: "jr-2")))
        XCTAssertFalse(session.restore(journal.confirmed(executeAfter: after, joinRequestId: "jr-2")))
        XCTAssertFalse(session.clear(operation: operation))
        XCTAssertFalse(session.clear())
        XCTAssertEqual(memory.data, before)
        XCTAssertEqual(session.load(), journal, "reading stays possible")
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

    /// Where the sync server has no reset-request routes (production, until they are rolled
    /// out) the choice is not offered and nothing can start a request.
    func testThirdChoiceIsHiddenWhereTheServerHasNoResetRequests() async throws {
        let f = try await makeFixture(startOverOffered: false)
        await f.model.beginSetup()
        XCTAssertEqual(f.model.phase, .chooseJoinMethod)
        XCTAssertFalse(f.model.canStartOver)
        f.model.showStartOver()
        XCTAssertEqual(f.model.phase, .chooseJoinMethod)
        await f.model.continueStartOver()
        XCTAssertEqual(f.signIns.calls, 0)
        XCTAssertTrue(f.api.resetRequestPuts.isEmpty)
        XCTAssertNil(f.journal.data)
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

    /// A refused `PUT` created nothing, but an operation an earlier attempt sent may still be
    /// created by that attempt: its journal stays through every refusal, and the status read
    /// of the next window drops it once the server answers that it does not exist.
    func testARefusedRepeatKeepsAnOperationSentBefore() async throws {
        let lastActive = Date(timeIntervalSince1970: 1_800_000_000)
        let refusals: [(Error, KeyLayerPhase)] = [
            (ResetRequestError.devicesActive(lastActiveAt: lastActive, deviceName: nil),
             .resetRefused(.devicesActive(lastActiveAt: lastActive))),
            (ResetRequestError.requestExists(executeAfter: lastActive), .resetRefused(.requestExists(executeAfter: lastActive))),
            (ResetRequestError.deviceKnown, .resetError(ResetRequestStrings.requestFailed))]
        for (refusal, phase) in refusals {
            let f = try await makeFixture()
            f.api.resetRequestPutResults = [.failure(KeyAPIError.transport(URLError(.networkConnectionLost))),
                                            .failure(refusal)]
            await requestStartOver(f)
            let kept = try XCTUnwrap(f.journal.store.load())
            await f.model.retryReset()  // GET 404, then the same operation again: refused
            XCTAssertEqual(f.api.resetRequestPuts.map(\.operationId), [kept.operationId, kept.operationId])
            XCTAssertEqual(f.model.phase, phase)
            XCTAssertEqual(f.journal.store.load(), kept, "the first PUT may still create the request")
            f.model.cancelFlow()

            // The next window asks: the server does not have it, so the journal goes.
            let g = try await makeFixture(journal: f.journal, api: f.api, provider: f.provider)
            await g.model.beginSetup()
            XCTAssertEqual(g.model.phase, .chooseJoinMethod)
            XCTAssertNil(g.journal.data)
        }

        // An empty account holds no request either: that refusal drops the journal.
        let empty = try await makeFixture()
        empty.api.resetRequestPutResults = [.failure(KeyAPIError.transport(URLError(.networkConnectionLost))),
                                            .failure(ResetRequestError.accountNotFound)]
        await requestStartOver(empty)
        await empty.model.retryReset()
        XCTAssertEqual(empty.model.phase, .introduction)
        XCTAssertNil(empty.journal.data)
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

    // MARK: Cancel request after another Mac answered (review finding 2)

    /// `AccountKeyManager.cancelSyncReset`: what each answer means for the journal.
    func testCancelReportsARequestAnotherMacAlreadyAnswered() async throws {
        let operation = UUID()
        let cases: [(Error?, [Result<ResetRequestDTO, Error>], SyncResetCancelOutcome?)] = [
            (nil, [], .withdrawn),
            (ResetRequestError.notFound, [], .withdrawn),
            (ResetRequestError.notRequester, [], .withdrawn),
            (ResetRequestError.notPending(status: "cancelled"), [], .withdrawn),
            (ResetRequestError.notPending(status: "executed"), [], .withdrawn),
            (ResetRequestError.notPending(status: "approved"), [], .ended(status: "approved")),
            (ResetRequestError.notPending(status: "denied"), [], .ended(status: "denied")),
            (ResetRequestError.notPending(status: "blocked"), [], .ended(status: "blocked")),
            (ResetRequestError.notPending(status: "expired"), [], .ended(status: "expired")),
            // A 409 without a status: one status read decides.
            (ResetRequestError.notPending(status: nil), [.success(pending(operation, status: "approved"))], .ended(status: "approved")),
            (ResetRequestError.notPending(status: nil), [.failure(ResetRequestError.notFound)], .withdrawn),
            (ResetRequestError.notPending(status: nil), [.failure(KeyAPIError.transport(URLError(.timedOut)))], nil),
        ]
        for (cancelError, reads, expected) in cases {
            let f = try await makeFixture()
            f.api.resetRequestCancelError = cancelError
            f.api.resetRequestGetResults = reads
            do {
                let outcome = try await f.manager.cancelSyncReset(operationId: operation, deviceKeyId: "dev")
                XCTAssertEqual(outcome, expected, "\(String(describing: cancelError))")
            } catch {
                XCTAssertNil(expected, "a failed status read throws: the caller keeps the journal")
            }
        }
    }

    /// Setup's Cancel request on a request the other Mac approved meanwhile: the approved join
    /// goes on and nothing is cancelled; on a declined one, the declined page.
    func testCancelOnTheWaitingPageFollowsTheOtherMacsAnswer() async throws {
        let (f, operation) = try await journaled()
        f.api.resetRequestGetResults = [.success(pending(operation))]
        await f.model.beginSetup()
        guard case .waitingForReset = f.model.phase else { return XCTFail("the waiting page") }
        let ark = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let envelope = try PhiKeyCrypto.sealToPublicKey(ark, recipient: try f.provider.loadOrCreatePrivateKey().publicKey)
        f.api.joinRequests["reset-join"] = JoinRequestDTO(requestId: "reset-join", requestingPublicKey: Data(),
            name: "Mac", platform: "macos", status: "approved", grantedArkEnvelope: envelope,
            createdAt: Date(), resolvedByDeviceKeyId: "dev-old")
        f.api.resetRequestCancelError = ResetRequestError.notPending(status: "approved")
        await f.model.cancelResetRequest()
        XCTAssertEqual(f.model.phase, .readyToPair, "the approved join continues")
        XCTAssertNotNil(f.manager.currentARK)
        f.model.stopPolling()

        let (g, other) = try await journaled()
        g.api.resetRequestGetResults = [.success(pending(other))]
        await g.model.beginSetup()
        g.api.resetRequestCancelError = ResetRequestError.notPending(status: "denied")
        await g.model.cancelResetRequest()
        XCTAssertEqual(g.model.phase, .resetRefused(.denied))
        g.model.stopPolling()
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

    /// Executing deletes the account's sync data, so it needs **Continue** pressed past the
    /// date. A waiting page left open across the date shows the ready page, in the window that
    /// made the request as in one that only found it: Codex reviews of `cb4d613c` (finding 2)
    /// and `25c13998` (finding 2).
    func testNothingIsExecutedAtTheDateWithoutContinue() async throws {
        let ahead = Date().addingTimeInterval(3600)
        let past = Date().addingTimeInterval(-1)
        let f = try await makeFixture()
        f.api.resetRequestPutResults = [.success(pending(UUID(), executeAfter: ahead))]
        await requestStartOver(f)
        XCTAssertEqual(f.model.phase, .waitingForReset(executeAfter: ahead))
        let operation = try XCTUnwrap(f.journal.store.load()).operationId
        f.api.resetRequestGetResults = [.success(pending(operation, executeAfter: past)),
                                        .success(pending(operation, executeAfter: past)),
                                        .success(pending(operation, executeAfter: past))]
        await f.model.pollResetOnce()
        XCTAssertEqual(f.model.phase, .resetReady, "the window that made the request asks too")
        await f.model.pollResetOnce()
        XCTAssertEqual(f.model.phase, .resetReady)
        XCTAssertTrue(f.api.resetRequestExecutes.isEmpty, "nothing is deleted without Continue")
        await f.model.continueReadyStartOver()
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

    /// Continue is one press for one status read: a read that fails, or an execute the server
    /// refuses as too early, leaves nothing behind that executes later.
    func testAContinueThatDidNotExecuteIsNotRemembered() async throws {
        let past = Date().addingTimeInterval(-60)
        // Continue on the Settings row, offline: the ready page with the error.
        let (f, operation) = try await journaled(executeAfter: past)
        f.api.resetRequestGetResults = [.failure(KeyAPIError.transport(URLError(.notConnectedToInternet)))]
        await f.model.beginSetup(startOverConfirmed: true)
        XCTAssertEqual(f.model.phase, .resetReady)
        XCTAssertEqual(f.model.inputError, KeyLayerStrings.connectionFailed)
        f.api.resetRequestGetResults = [.success(pending(operation, executeAfter: past))]
        await f.model.pollResetOnce()
        XCTAssertEqual(f.model.phase, .resetReady, "back online, the window still asks")
        XCTAssertTrue(f.api.resetRequestExecutes.isEmpty)

        // The server's clock says too early: at its date the window asks again.
        let serverDate = Date().addingTimeInterval(600)
        let (g, op2) = try await journaled(executeAfter: past)
        g.api.resetRequestGetResults = [.success(pending(op2, executeAfter: past))]
        g.api.resetRequestExecuteErrors = [ResetRequestError.tooEarly(executeAfter: serverDate)]
        await g.model.beginSetup(startOverConfirmed: true)
        XCTAssertEqual(g.model.phase, .waitingForReset(executeAfter: serverDate))
        g.api.resetRequestGetResults = [.success(pending(op2, executeAfter: past))]
        await g.model.pollResetOnce()
        XCTAssertEqual(g.model.phase, .resetReady)
        XCTAssertEqual(g.api.resetRequestExecutes.count, 1, "only the press executed, and it was refused")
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
        XCTAssertEqual(g.model.phase, .resetReady, "Try again asks about the request; it does not execute")
        XCTAssertEqual(g.api.resetRequestExecutes.count, 1)
        g.api.resetRequestGetResults = [.success(pending(op2, executeAfter: past))]
        await g.model.continueReadyStartOver()
        XCTAssertEqual(g.api.resetRequestExecutes.count, 2)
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

        // Already cancelled on the server: nothing left to withdraw, which counts as done.
        let (g, op2) = try await journaled()
        g.api.resetRequestGetResults = [.success(pending(op2))]
        await g.model.beginSetup()
        g.api.resetRequestCancelError = ResetRequestError.notPending(status: "cancelled")
        await g.model.cancelResetRequest()
        XCTAssertEqual(g.model.phase, .chooseJoinMethod)
        XCTAssertNil(g.journal.data)
        // Declined by another Mac before the cancel (review finding 2): the declined page, as a
        // status read that found it shows, with no extra read.
        let (h, op3) = try await journaled()
        h.api.resetRequestGetResults = [.success(pending(op3))]
        await h.model.beginSetup()
        h.api.resetRequestCancelError = ResetRequestError.notPending(status: "denied")
        await h.model.cancelResetRequest()
        XCTAssertEqual(h.model.phase, .resetRefused(.denied))
        XCTAssertNil(h.journal.data)
        XCTAssertEqual(h.api.resetRequestGets.count, 1, "the 409's status decides; no second read")
    }

    /// Codex review of `b150ee1e`, finding 1: Cancel request failed offline on the waiting
    /// page, the poll went on, and the request was executed when the network came back after
    /// the date. Nothing is executed without Continue on the ready page.
    func testAFailedCancelKeepsTheRequestAndNothingIsExecuted() async throws {
        let ahead = Date().addingTimeInterval(3600)
        let past = Date().addingTimeInterval(-1)
        let f = try await makeFixture()
        f.api.resetRequestPutResults = [.success(pending(UUID(), executeAfter: ahead))]
        await requestStartOver(f)
        XCTAssertEqual(f.model.phase, .waitingForReset(executeAfter: ahead))
        let operation = try XCTUnwrap(f.journal.store.load()).operationId
        f.api.resetRequestCancelError = KeyAPIError.transport(URLError(.notConnectedToInternet))
        await f.model.cancelResetRequest()
        XCTAssertEqual(f.model.phase, .waitingForReset(executeAfter: ahead))
        XCTAssertEqual(f.model.inputError, ResetRequestStrings.cancelFailed)

        // Back online: the poll goes on, and past the date the window asks.
        f.api.resetRequestGetResults = [.success(pending(operation, executeAfter: ahead)),
                                        .success(pending(operation, executeAfter: past))]
        await f.model.pollResetOnce()
        XCTAssertEqual(f.model.phase, .waitingForReset(executeAfter: ahead))
        await f.model.pollResetOnce()
        XCTAssertEqual(f.model.phase, .resetReady)
        XCTAssertTrue(f.api.resetRequestExecutes.isEmpty, "a request the user tried to cancel is not executed")
        XCTAssertNotNil(f.journal.data)

        // Cancel request works again from the ready page.
        f.api.resetRequestCancelError = nil
        await f.model.cancelResetRequest()
        XCTAssertEqual(f.model.phase, .chooseJoinMethod)
        XCTAssertTrue(f.api.resetRequestExecutes.isEmpty)
        XCTAssertNil(f.journal.data)

        // Continue on the ready page is the confirmation that executes it.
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
    }

    /// Codex reviews of `6b05d803` and `cb4d613c`: after the failed cancel the user closed the
    /// window and opened setup again before the date. The new window showed the waiting page
    /// with the date ahead, took that as agreement and executed at the date. No window executes
    /// without Continue, so nothing has to be remembered for it to ask, and a journal that
    /// cannot be written changes nothing.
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

    // MARK: Answers after the window closed

    /// A journaled request whose creation the server has not confirmed yet.
    private func journaledUnconfirmed() async throws -> (Fixture, SyncResetRequestJournal) {
        let journal = MemoryJournal()
        let provider = AccountKeyManagerTests.FakeDeviceKeyProvider()
        let record = SyncResetRequestJournal(operationId: UUID(), deviceKeyID: try provider.deviceKeyId(),
                                             createdAt: Date())
        try journal.store.save(record)
        return (try await makeFixture(journal: journal, provider: provider), record)
    }

    /// Lets a few main-actor turns pass, enough for a started task to reach its next wait.
    private func settle() async throws {
        for _ in 0..<20 { try await Task.sleep(for: .milliseconds(5)) }
    }

    /// Codex reviews of `cb4d613c` and `25c13998`, finding 1 of each: a status read still out
    /// when its window closed answered 404 later and cleared what another window had journaled
    /// since: a new request, or the same request confirmed pending. A closed window's answer to
    /// a question changes nothing, and the next window asks only after that exchange has ended.
    func testAClosedWindowsLateNotFoundClearsNothing() async throws {
        let (a, record) = try await journaledUnconfirmed()
        let executeAfter = Date().addingTimeInterval(3600)
        let (held, release) = AsyncStream<Void>.makeStream()
        a.api.beforeResetRequestGetOnce = { for await _ in held { break } }
        // A's read reaches the server before the PUT is committed (404); the answer is late.
        a.api.resetRequestGetResults = [.failure(ResetRequestError.notFound),
                                        .success(pending(record.operationId, executeAfter: executeAfter))]
        let windowA = Task { @MainActor in await a.model.beginSetup() }
        for _ in 0..<400 where a.api.resetRequestGets.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(a.api.resetRequestGets, [record.operationId], "A's status read is in flight")
        a.model.cancelFlow()  // Close

        let b = try await makeFixture(journal: a.journal, api: a.api, provider: a.provider)
        let windowB = Task { @MainActor in await b.model.beginSetup() }
        try await settle()
        XCTAssertEqual(a.api.resetRequestGets.count, 1, "B asks only after A's exchange has ended")

        release.finish()  // A's 404 arrives now
        await windowA.value
        await windowB.value
        XCTAssertEqual(a.api.resetRequestGets, [record.operationId, record.operationId])
        XCTAssertEqual(b.model.phase, .waitingForReset(executeAfter: executeAfter))
        let kept = try XCTUnwrap(b.journal.store.load())
        XCTAssertEqual(kept.operationId, record.operationId, "the request is still journaled")
        XCTAssertNotNil(kept.executeAfter)
        b.model.stopPolling()

        // With no window after it, the late 404 alone leaves the journal as it was.
        let (c, alone) = try await journaledUnconfirmed()
        let (heldC, releaseC) = AsyncStream<Void>.makeStream()
        c.api.beforeResetRequestGetOnce = { for await _ in heldC { break } }
        let windowC = Task { @MainActor in await c.model.beginSetup() }
        for _ in 0..<400 where c.api.resetRequestGets.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        c.model.cancelFlow()
        releaseC.finish()
        await windowC.value
        XCTAssertEqual(c.journal.store.load(), alone)
    }

    /// Codex review of `b1149317`: the user signed out and in again to the same account while
    /// a `PUT` was on the way. Each sign-in opens the account defaults anew, and a write saves
    /// that instance's whole copy of the plist, so the earlier session's late answer put its old
    /// copy back over what the new session had saved, other preferences included. A signed-out
    /// session writes nothing; the new session's status read, which takes its turn after that
    /// `PUT`, finds the request and journals it in its own copy.
    func testASignedOutSessionsLateAnswerWritesNothing() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("reset-journal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("account_defaults.plist")
        let account = Account(userID: "auth0|reset-journal-test")
        let key = SyncResetRequestJournalStore.defaultsKey
        var signedInSession = 1
        let gate = SyncResetRequestExchangeGate()  // the account's, shared by its sessions
        func sessionStore(_ defaults: AccountUserDefaults, session: Int) -> SyncResetRequestJournalStore {
            SyncResetRequestJournalStore(readData: { defaults.object(forKey: key) as? Data },
                                         writeData: { defaults.set($0, forKey: key) },
                                         mayWrite: { signedInSession == session },
                                         exchanges: gate)
        }

        let earlier = AccountUserDefaults(account: account, storeURL: url)
        let a = try await makeFixture(store: sessionStore(earlier, session: 1))
        let (held, release) = AsyncStream<Void>.makeStream()
        a.api.beforeResetRequestPutAnswerOnce = { for await _ in held { break } }
        let windowA = Task { @MainActor in await self.requestStartOver(a) }
        for _ in 0..<400 where a.api.resetRequestPuts.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let unconfirmed = try XCTUnwrap(earlier.object(forKey: key) as? Data, "journaled before the PUT")
        let operation = try XCTUnwrap(a.api.resetRequestPuts.first).operationId

        // Sign out and in again: a new copy of the defaults, which saves a preference.
        signedInSession = 2
        a.model.cancelFlow()
        let current = AccountUserDefaults(account: account, storeURL: url)
        XCTAssertTrue(current.set("kept", forKey: "some.preference"))
        let b = try await makeFixture(store: sessionStore(current, session: 2), api: a.api, provider: a.provider)
        let executeAfter = Date().addingTimeInterval(3600)
        a.api.resetRequestGetResults = [.success(pending(operation, executeAfter: executeAfter))]
        let windowB = Task { @MainActor in await b.model.beginSetup() }
        try await settle()
        XCTAssertTrue(a.api.resetRequestGets.isEmpty, "the new session asks only after the PUT was answered")

        release.finish()  // the PUT is answered: pending
        await windowA.value
        await windowB.value
        XCTAssertEqual(earlier.object(forKey: key) as? Data, unconfirmed, "the signed-out session wrote nothing")
        XCTAssertEqual(b.model.phase, .waitingForReset(executeAfter: executeAfter))
        b.model.stopPolling()
        let onDisk = AccountUserDefaults(account: account, storeURL: url)
        XCTAssertEqual(onDisk.string(forKey: "some.preference"), "kept")
        let journal = try XCTUnwrap(sessionStore(onDisk, session: 2).load())
        XCTAssertEqual(journal.operationId, operation)
        XCTAssertNotNil(journal.executeAfter, "the new session journaled the request it found")
    }

    /// The window is closed while its `PUT` is on the way. The next window asks only after the
    /// `PUT` was answered, so it finds the request; and what the `PUT` did is journaled although
    /// its window is gone: a pending request with its date, nothing for a refused new operation.
    func testAPutAnsweredAfterTheWindowClosedIsRecorded() async throws {
        let a = try await makeFixture()
        let (held, release) = AsyncStream<Void>.makeStream()
        a.api.beforeResetRequestPutAnswerOnce = { for await _ in held { break } }
        let windowA = Task { @MainActor in await self.requestStartOver(a) }
        for _ in 0..<400 where a.api.resetRequestPuts.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let operation = try XCTUnwrap(a.journal.store.load()).operationId
        a.model.cancelFlow()  // Close

        let b = try await makeFixture(journal: a.journal, api: a.api, provider: a.provider)
        let executeAfter = Date().addingTimeInterval(3600)
        a.api.resetRequestGetResults = [.success(pending(operation, executeAfter: executeAfter))]
        let windowB = Task { @MainActor in await b.model.beginSetup() }
        try await settle()
        XCTAssertTrue(a.api.resetRequestGets.isEmpty, "B asks only after A's PUT was answered")

        release.finish()  // the PUT is answered: pending
        await windowA.value
        await windowB.value
        XCTAssertEqual(a.api.resetRequestGets, [operation])
        XCTAssertEqual(b.model.phase, .waitingForReset(executeAfter: executeAfter))
        XCTAssertEqual(b.journal.store.load()?.operationId, operation)
        b.model.stopPolling()

        // Journaled with its date when no window follows.
        let c = try await makeFixture()
        let (heldC, releaseC) = AsyncStream<Void>.makeStream()
        c.api.beforeResetRequestPutAnswerOnce = { for await _ in heldC { break } }
        let windowC = Task { @MainActor in await self.requestStartOver(c) }
        for _ in 0..<400 where c.api.resetRequestPuts.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(c.journal.store.load()?.executeAfter)
        c.model.cancelFlow()
        releaseC.finish()
        await windowC.value
        XCTAssertNotNil(c.journal.store.load()?.executeAfter)

        // A new operation refused after the window closed was sent only once: dropped.
        let d = try await makeFixture()
        let (heldD, releaseD) = AsyncStream<Void>.makeStream()
        d.api.beforeResetRequestPutAnswerOnce = { for await _ in heldD { break } }
        d.api.resetRequestPutResults = [.failure(ResetRequestError.devicesActive(lastActiveAt: nil, deviceName: nil))]
        let windowD = Task { @MainActor in await self.requestStartOver(d) }
        for _ in 0..<400 where d.api.resetRequestPuts.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(d.journal.data)
        d.model.cancelFlow()
        releaseD.finish()
        await windowD.value
        XCTAssertNil(d.journal.data)
    }

    /// Cancel request in Settings → Sync takes its turn after an exchange a closed window left
    /// running, and a waiting page whose request it ended returns to the join choices.
    func testCancelFromSettingsTakesItsTurnAndEndsAnOpenWaitingPage() async throws {
        let (f, operation) = try await journaled()
        let controller = SyncKeyController(
            manager: f.manager,
            approvals: DeviceApprovalService(api: f.api, keyManager: f.manager, deviceKeyProvider: f.provider),
            profileKeys: ProfileKeyManager(api: f.api, keyManager: f.manager,
                                           mappingStore: ProfileKeyManagerTests.MemoryMappingStore()),
            localProfilesProvider: { [] }, notifyChromium: {},
            resetRequestJournal: f.journal.store)
        let (held, release) = AsyncStream<Void>.makeStream()
        f.api.beforeResetRequestGetOnce = { for await _ in held { break } }
        f.api.resetRequestGetResults = [.success(pending(operation))]
        let window = Task { @MainActor in await f.model.beginSetup() }
        for _ in 0..<400 where f.api.resetRequestGets.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        f.model.cancelFlow()  // Close
        let cancel = Task { @MainActor in try await controller.cancelResetRequest() }
        try await settle()
        XCTAssertTrue(f.api.resetRequestCancels.isEmpty, "the cancel waits for the status read")
        release.finish()
        await window.value
        try await cancel.value
        XCTAssertEqual(f.api.resetRequestCancels.map(\.operationId), [operation])
        XCTAssertNil(f.journal.data)

        // An open waiting page finds its journal gone at the next poll.
        let (g, op2) = try await journaled()
        g.api.resetRequestGetResults = [.success(pending(op2))]
        await g.model.beginSetup()
        guard case .waitingForReset = g.model.phase else { return XCTFail("the waiting page") }
        g.journal.store.clear(operation: op2)
        await g.model.pollResetOnce()
        XCTAssertEqual(g.model.phase, .chooseJoinMethod)
        XCTAssertEqual(g.api.resetRequestGets, [op2], "nothing is asked about a request that is not journaled")
    }

    /// A journal that cannot be removed is not asked about again and again: the account probe
    /// that follows a 404 would find it and start the same status read without end.
    func testAJournalThatCannotBeRemovedStopsOnTheErrorPage() async throws {
        let (f, operation) = try await journaled()
        f.journal.failWrites = true
        await f.model.beginSetup()  // 404
        XCTAssertEqual(f.model.phase, .resetError(KeyLayerStrings.saveFailed))
        XCTAssertEqual(f.api.resetRequestGets, [operation], "asked once")
        f.journal.failWrites = false
        await f.model.retryReset()  // 404 again, removed this time
        XCTAssertEqual(f.model.phase, .chooseJoinMethod)
        XCTAssertNil(f.journal.data)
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
                                      startOverOffered: true,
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
