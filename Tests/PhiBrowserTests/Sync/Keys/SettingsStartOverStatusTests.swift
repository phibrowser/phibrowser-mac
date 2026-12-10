import XCTest
@testable import Phi

/// Settings → Sync's one status read for this Mac's journaled start-over request
/// (`SyncKeyController.readResetRequestStatus` / `dismissResetRequest`; docs/sync.md, "Starting
/// over from a Mac that is not set up for sync", Settings → Sync): `GET` only, in the account's
/// exchange turn, operation-scoped clears, nothing from a pane that closed meanwhile.
@MainActor
final class SettingsStartOverStatusTests: XCTestCase {
    typealias FakeAPI = AccountKeyManagerTests.FakeAPI
    typealias MemoryJournal = KeyLayerResetRequestTests.MemoryJournal

    private var api: FakeAPI!
    private var journal: MemoryJournal!
    private var controller: SyncKeyController!
    private let operation = UUID()

    override func setUp() async throws {
        api = FakeAPI()
        journal = MemoryJournal()
        let provider = AccountKeyManagerTests.FakeDeviceKeyProvider()
        let manager = AccountKeyManager(api: api, deviceKeyProvider: provider)
        controller = SyncKeyController(
            manager: manager,
            approvals: DeviceApprovalService(api: api, keyManager: manager, deviceKeyProvider: provider),
            profileKeys: ProfileKeyManager(api: api, keyManager: manager,
                                           mappingStore: ProfileKeyManagerTests.MemoryMappingStore()),
            localProfilesProvider: { [] }, notifyChromium: {},
            resetRequestJournal: journal.store)
        try journal.store.save(SyncResetRequestJournal(operationId: operation, deviceKeyID: "dev", createdAt: Date())
            .confirmed(executeAfter: Date().addingTimeInterval(-60), joinRequestId: "reset-join"))
    }

    private func row(_ status: String) -> ResetRequestDTO {
        ResetRequestDTO(operationId: operation.uuidString.lowercased(), status: status, createdAt: Date(),
                        executeAfter: Date().addingTimeInterval(-60), joinRequestId: "reset-join")
    }

    private func assertOnlyOneGet(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(api.resetRequestGets, [operation], file: file, line: line)
        XCTAssertTrue(api.resetRequestPuts.isEmpty, "never a PUT", file: file, line: line)
        XCTAssertTrue(api.resetRequestExecutes.isEmpty, "never an execute", file: file, line: line)
        XCTAssertTrue(api.resetRequestCancels.isEmpty, "never a cancel", file: file, line: line)
    }

    func testAnswersThatLeaveSomethingToSayKeepTheJournal() async throws {
        let cases: [(String, SyncResetRequestRowStatus.Outcome)] = [
            ("pending", .pending), ("approved", .approved), ("denied", .denied),
            ("blocked", .blocked), ("expired", .expired)]
        for (status, outcome) in cases {
            try await setUp()
            api.resetRequestGetResults = [.success(row(status))]
            let answer = await controller.readResetRequestStatus(isCurrent: { true })
            XCTAssertEqual(answer, SyncResetRequestRowStatus(operationId: operation, outcome: outcome), status)
            XCTAssertEqual(journal.store.load()?.operationId, operation, "\(status): the journal stays")
            assertOnlyOneGet()
        }
    }

    func testAnswersThatEndTheRequestSilentlyClearItsJournal() async throws {
        let answers: [Result<ResetRequestDTO, Error>] = [
            .success(row("cancelled")), .failure(ResetRequestError.notFound), .failure(ResetRequestError.notRequester)]
        for result in answers {
            try await setUp()
            api.resetRequestGetResults = [result]
            let answer = await controller.readResetRequestStatus(isCurrent: { true })
            XCTAssertEqual(answer?.outcome, .cleared)
            XCTAssertNil(journal.store.load())
            assertOnlyOneGet()
        }
    }

    func testAFailedReadKeepsTheJournalAndReportsNothing() async throws {
        api.resetRequestGetResults = [.failure(KeyAPIError.transport(URLError(.notConnectedToInternet)))]
        let offline = await controller.readResetRequestStatus(isCurrent: { true })
        XCTAssertNil(offline)
        api.resetRequestGetResults = [.failure(KeyAPIError.http(503, ""))]
        let unavailable = await controller.readResetRequestStatus(isCurrent: { true })
        XCTAssertNil(unavailable)
        XCTAssertEqual(journal.store.load()?.operationId, operation)
    }

    /// A pane that closed (or reloaded) while the read was out gets nothing, and even a 404 then
    /// writes nothing: the next load asks again.
    func testAnAnswerForAClosedPaneChangesNothing() async throws {
        var shown = true
        api.resetRequestGetResults = [.failure(ResetRequestError.notFound)]
        api.beforeResetRequestGetOnce = { await MainActor.run { shown = false } }
        let answer = await controller.readResetRequestStatus(isCurrent: { shown })
        XCTAssertNil(answer)
        XCTAssertEqual(journal.store.load()?.operationId, operation)
    }

    /// The read waits for an exchange that asked earlier, and sees what it left.
    func testTheReadTakesItsTurn() async throws {
        let earlier = await journal.store.exchanges.begin()
        api.resetRequestGetResults = [.success(row("denied"))]
        let read = Task { await self.controller.readResetRequestStatus(isCurrent: { true }) }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(api.resetRequestGets.isEmpty, "no GET while another exchange holds the turn")
        // The earlier exchange ended this request and journaled none.
        journal.store.clear(operation: operation)
        earlier.end()
        let answer = await read.value
        XCTAssertNil(answer, "nothing journaled any more: nothing to ask")
        XCTAssertTrue(api.resetRequestGets.isEmpty)
    }

    /// A signed-out session's store writes nothing (`mayWrite`).
    func testAStoreThatMayNotWriteKeepsTheJournal() async throws {
        let memory = MemoryJournal()
        let store = SyncResetRequestJournalStore(readData: { memory.data }, writeData: { memory.data = $0; return true },
                                                 mayWrite: { false })
        memory.data = journal.data
        let provider = AccountKeyManagerTests.FakeDeviceKeyProvider()
        let manager = AccountKeyManager(api: api, deviceKeyProvider: provider)
        let signedOut = SyncKeyController(
            manager: manager,
            approvals: DeviceApprovalService(api: api, keyManager: manager, deviceKeyProvider: provider),
            profileKeys: ProfileKeyManager(api: api, keyManager: manager,
                                           mappingStore: ProfileKeyManagerTests.MemoryMappingStore()),
            localProfilesProvider: { [] }, notifyChromium: {}, resetRequestJournal: store)
        api.resetRequestGetResults = [.failure(ResetRequestError.notFound)]
        _ = await signedOut.readResetRequestStatus(isCurrent: { true })
        XCTAssertNotNil(memory.data)
    }

    /// Review finding 2: Cancel request from Settings on a request another Mac answered first.
    /// Approved keeps the journal (Continue setup finishes the join); denied, blocked and expired
    /// are reported like the status read; cancelled clears.
    func testCancelFromSettingsKeepsAnAnsweredRequest() async throws {
        for status in ["approved", "denied", "blocked", "expired"] {
            try await setUp()
            api.resetRequestCancelError = ResetRequestError.notPending(status: status)
            let answer = try await controller.cancelResetRequest()
            XCTAssertEqual(answer, SyncResetRequestRowStatus(operationId: operation,
                outcome: SyncKeyController.rowOutcome(forTerminalStatus: status)!), status)
            XCTAssertEqual(journal.store.load()?.operationId, operation, "\(status): the journal stays")
        }
        try await setUp()
        api.resetRequestCancelError = ResetRequestError.notPending(status: nil)
        api.resetRequestGetResults = [.success(row("approved"))]
        let approvedAfterRead = try await controller.cancelResetRequest()
        XCTAssertEqual(approvedAfterRead?.outcome, .approved)
        XCTAssertNotNil(journal.store.load())

        try await setUp()
        api.resetRequestCancelError = ResetRequestError.notPending(status: nil)
        api.resetRequestGetResults = [.failure(KeyAPIError.transport(URLError(.timedOut)))]
        do { _ = try await controller.cancelResetRequest(); XCTFail("a failed read throws") } catch {}
        XCTAssertNotNil(journal.store.load(), "the journal is kept")

        try await setUp()
        api.resetRequestCancelError = ResetRequestError.notPending(status: "cancelled")
        let cancelled = try await controller.cancelResetRequest()
        XCTAssertNil(cancelled)
        XCTAssertNil(journal.store.load())
    }

    /// Dismiss clears the named operation only.
    func testDismissClearsOnlyItsOperation() async throws {
        await controller.dismissResetRequest(operation: UUID())
        XCTAssertEqual(journal.store.load()?.operationId, operation, "another operation's dismissal keeps this one")
        await controller.dismissResetRequest(operation: operation)
        XCTAssertNil(journal.store.load())
        XCTAssertTrue(api.resetRequestGets.isEmpty && api.resetRequestCancels.isEmpty, "dismissal sends nothing")
    }
}
