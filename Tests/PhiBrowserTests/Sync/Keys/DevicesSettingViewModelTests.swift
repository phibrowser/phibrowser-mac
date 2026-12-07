import XCTest
import SwiftUI
import AppKit
import CryptoKit
@testable import Phi

@MainActor
final class DevicesSettingViewModelTests: XCTestCase {
    typealias FakeAPI = AccountKeyManagerTests.FakeAPI
    typealias FakeDeviceKeyProvider = AccountKeyManagerTests.FakeDeviceKeyProvider

    private func unlockedStack() async throws -> (FakeAPI, AccountKeyManager, DeviceApprovalService, FakeDeviceKeyProvider) {
        let api = FakeAPI()
        let provider = FakeDeviceKeyProvider()
        _ = try await AccountKeyManager(api: api, deviceKeyProvider: provider).bootstrap() // account + this device's envelope
        let mgr = AccountKeyManager(api: api, deviceKeyProvider: provider)
        let svc = DeviceApprovalService(api: api, keyManager: mgr, deviceKeyProvider: provider)
        return (api, mgr, svc, provider)
    }

    func testLoadAllUnlockedLoadsPending() async throws {
        let (api, mgr, svc, _) = try await unlockedStack()
        api.pendingSummaries = [JoinRequestSummaryDTO(requestId: "jr-1", requestingPublicKey: Data([1,2,3]),
            name: "Air", platform: "macos", status: "pending", createdAt: FakeAPI.fixedCreatedAt)]
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        await vm.loadAll()
        XCTAssertEqual(vm.unlockState, .unlocked)
        XCTAssertEqual(vm.pending.count, 1)
        await vm.stopPolling()
    }

    /// PHI-2002: the **Start over pending** row follows the journal, and its Cancel request
    /// keeps the row (with an error) when the withdrawal fails.
    func testStartOverPendingRowFollowsTheJournalAndCancels() async throws {
        let api = FakeAPI()
        let provider = FakeDeviceKeyProvider()
        let mgr = AccountKeyManager(api: api, deviceKeyProvider: provider)
        let svc = DeviceApprovalService(api: api, keyManager: mgr, deviceKeyProvider: provider)
        let executeAfter = Date(timeIntervalSince1970: 1_800_000_000)
        var journal: SyncResetRequestJournal? = SyncResetRequestJournal(
            operationId: UUID(), deviceKeyID: "dev", createdAt: Date())
            .confirmed(executeAfter: executeAfter, joinRequestId: "jr")
        var cancelError: Error? = KeyAPIError.transport(URLError(.notConnectedToInternet))
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        vm.resetRequestJournal = { journal }
        vm.cancelResetRequestAction = {
            if let cancelError { throw cancelError }
            journal = nil
            return nil
        }
        await vm.loadAll()
        XCTAssertEqual(vm.unlockState, .needsJoin)
        XCTAssertEqual(vm.startOverPending?.executeAfter, journal?.executeAfter)

        await vm.cancelStartOver()
        XCTAssertNotNil(vm.startOverPending, "a failed withdrawal keeps the row")
        XCTAssertEqual(vm.startOverError, ResetRequestStrings.cancelFailed)

        cancelError = nil
        await vm.cancelStartOver()
        XCTAssertNil(vm.startOverPending)
        XCTAssertNil(vm.startOverError)
        await vm.stopPolling()
    }

    /// PHI-2002, enrolled Mac: the banner shows another Mac's pending request with the device list
    /// and goes away once an answer resolved it; the answer goes through the injected center.
    func testResetApprovalBannerFollowsTheCheckAndAnswers() async throws {
        let (_, mgr, svc, _) = try await unlockedStack()
        let request = DeviceApprovalServiceTests.resetRequest(publicKey: Data(count: 32))
        var pending: PendingResetRequestDTO? = request
        var answers: [(SyncResetPromptChoice, String)] = []
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        vm.checkResetRequest = { pending }
        vm.answerResetRequest = { choice, answered in
            answers.append((choice, answered.operationId))
            pending = nil
        }
        await vm.loadAll()
        XCTAssertEqual(vm.unlockState, .unlocked)
        XCTAssertEqual(vm.resetApprovalRequest, request)

        await vm.answerResetApproval(.decline)
        XCTAssertEqual(answers.map(\.0), [.decline])
        XCTAssertEqual(answers.map(\.1), [request.operationId])
        XCTAssertNil(vm.resetApprovalRequest)
        XCTAssertFalse(vm.isAnsweringResetRequest)

        // Nothing pending: the banner's buttons answer nothing.
        await vm.answerResetApproval(.approve)
        XCTAssertEqual(answers.count, 1)
        await vm.stopPolling()
    }

    static func device(_ id: String, name: String = "Mac") throws -> AccountDeviceDTO {
        let json = #"{"device_key_id":"\#(id)","name":"\#(name)","platform":"macos","status":"active","created_at":"2026-12-01T10:00:00Z","revoked_at":null}"#
        return try JSONDecoder().decode(AccountDeviceDTO.self, from: Data(json.utf8))
    }

    /// PHI-2002 staging (package 1101): after an answered alert the pane showed no device list
    /// and offered "Remove this Mac from sync" on the account's only Mac until it was reopened.
    /// The pane went away and came back while its first load was still running: the device list
    /// of that load is discarded (its generation is stale), and the reload was dropped because
    /// the first pass still held `refreshInFlight` waiting for the shared approval center's
    /// check. Every later poll was dropped the same way. The reload must still load the list.
    func testReloadDuringAnInFlightLoadStillLoadsTheDeviceList() async throws {
        let (api, mgr, svc, provider) = try await unlockedStack()
        let thisMac = try Self.device(try provider.deviceKeyId(), name: "This Mac")
        api.listedDevices = [thisMac]
        var releaseList: CheckedContinuation<Void, Never>?
        api.beforeListDevicesOnce = { await withCheckedContinuation { releaseList = $0 } }
        var releaseCheck: CheckedContinuation<Void, Never>?
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        vm.checkResetRequest = {
            if releaseCheck == nil { await withCheckedContinuation { releaseCheck = $0 } }
            return nil
        }
        XCTAssertFalse(vm.devicesKnown, "no list yet: the Removal card offers nothing")

        let firstLoad = Task { await vm.loadAll() }
        while releaseList == nil || releaseCheck == nil { await Task.yield() }
        await vm.stopPolling()          // the pane disappears …
        let reload = Task { await vm.loadAll() } // … and appears again
        await reload.value
        releaseList?.resume()           // the first load's list arrives late

        for _ in 0..<200 where vm.devices.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(vm.devices, [thisMac], "the reload loads the list although the first pass is still waiting for the center")
        XCTAssertTrue(vm.devicesKnown)
        XCTAssertNil(vm.devicesLoadError)
        XCTAssertEqual(api.listDevicesCalls, 2)

        releaseCheck?.resume()
        await firstLoad.value
        await vm.stopPolling()
    }

    /// PHI-2002 staging (package 1101): with the banner, its join row and the device list, the
    /// pane is taller than the fixed Settings pane. Every card must stay reachable by scrolling.
    func testPaneWithTheBannerScrollsToTheRemovalCard() async throws {
        let (api, mgr, svc, provider) = try await unlockedStack()
        let request = DeviceApprovalServiceTests.resetRequest(publicKey: Data(count: 32))
        api.listedDevices = [try Self.device(try provider.deviceKeyId(), name: "This Mac")]
        api.pendingSummaries = [JoinRequestSummaryDTO(requestId: request.joinRequestId, requestingPublicKey: Data([1, 2, 3]),
            name: "New Mac", platform: "macos", status: "pending", createdAt: FakeAPI.fixedCreatedAt)]
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        vm.checkResetRequest = { request }
        // Hosted as the Settings pane hosts it: a themed hosting controller pinned inside a
        // fixed 680 × 561 container (`DevicesSettingViewController`).
        let removeModel = DevicesRemoveDeviceModel(remove: {}, reset: {})
        let hosting = ThemedHostingController(rootView: DevicesSettingView(viewModel: vm, removeModel: removeModel))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 680, height: 561))
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.topAnchor.constraint(equalTo: container.topAnchor),
            hosting.view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        window.orderFront(nil)
        defer { window.close() }
        for _ in 0..<10 { container.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 20_000_000) }
        // The cards arrive after the pane is on screen, as in the app.
        await vm.loadAll()
        XCTAssertNotNil(vm.resetApprovalRequest)
        for _ in 0..<20 { container.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 20_000_000) }

        func scrollViews(in view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        let scroll = try XCTUnwrap(scrollViews(in: hosting.view).first, "the pane's content is in a scroll view")
        let document = try XCTUnwrap(scroll.documentView)
        let visible = scroll.contentView.bounds.height
        XCTAssertGreaterThan(document.frame.height, visible, "the content is taller than the pane, so it scrolls")
        let before = scroll.contentView.bounds.origin.y
        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                          wheel1: -400, wheel2: 0, wheel3: 0))
        wheel.location = CGPoint(x: 340, y: 280)
        scroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
        for _ in 0..<10 { container.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 20_000_000) }
        let scrolled = scroll.contentView.bounds.origin.y
        XCTAssertNotEqual(scrolled, before, "a scroll moves the content")
        // The 3-second poll republishes the same cards; the scroll position stays.
        try await Task.sleep(nanoseconds: 3_500_000_000)
        for _ in 0..<5 { container.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 20_000_000) }
        print("[layout] document=\(document.frame.height) visible=\(visible) scrolled=\(scrolled - before) afterPoll=\(scroll.contentView.bounds.origin.y - before)")
        XCTAssertEqual(scroll.contentView.bounds.origin.y, scrolled, "a poll does not scroll the pane back")
        await vm.stopPolling()
    }

    /// PHI-2002 staging (package 1102): right after the banner's Decline the request's join row
    /// turned into an ordinary join (code, **Approve**, **Deny**) until the list reloaded. A
    /// resolved request's join row leaves the list with the banner and stays out while a load
    /// still returns it.
    func testAResolvedResetRequestsJoinRowNeverShowsAsAnOrdinaryJoin() async throws {
        let (api, mgr, svc, _) = try await unlockedStack()
        let request = DeviceApprovalServiceTests.resetRequest(publicKey: Data(count: 32))
        let joinRow = JoinRequestSummaryDTO(requestId: request.joinRequestId, requestingPublicKey: Data([1, 2, 3]),
            name: "New Mac", platform: "macos", status: "pending", createdAt: FakeAPI.fixedCreatedAt)
        let other = JoinRequestSummaryDTO(requestId: "jr-other", requestingPublicKey: Data([4, 5, 6]),
            name: "Air", platform: "macos", status: "pending", createdAt: FakeAPI.fixedCreatedAt)
        api.pendingSummaries = [joinRow, other]
        var pendingRequest: PendingResetRequestDTO? = request
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        vm.checkResetRequest = { pendingRequest }
        vm.answerResetRequest = { _, _ in pendingRequest = nil } // the server still lists the join row
        await vm.loadAll()
        await vm.stopPolling()
        XCTAssertEqual(Set(vm.pending.map(\.id)), [request.joinRequestId, "jr-other"])

        await vm.answerResetApproval(.decline)
        XCTAssertNil(vm.resetApprovalRequest)
        XCTAssertEqual(vm.pending.map(\.id), ["jr-other"], "gone with the banner, although the load still returned it")

        api.pendingSummaries = [other]
        await vm.refreshPending()
        api.pendingSummaries = [joinRow, other] // an unrelated later listing is shown as listed
        await vm.refreshPending()
        XCTAssertEqual(Set(vm.pending.map(\.id)), [request.joinRequestId, "jr-other"])
    }

    /// Review finding 1: the waiting list is published only after the load's read of the
    /// start-over request settled, whichever answers first; a failed read still publishes it, and
    /// the row's Approve always goes through the classifying action.
    func testWaitingListWaitsForTheStartOverReadAndApproveClassifies() async throws {
        let (api, mgr, svc, _) = try await unlockedStack()
        let request = DeviceApprovalServiceTests.resetRequest(publicKey: Data(count: 32))
        api.pendingSummaries = [JoinRequestSummaryDTO(requestId: request.joinRequestId, requestingPublicKey: Data(count: 32),
            name: "New Mac", platform: "macos", status: "pending", createdAt: FakeAPI.fixedCreatedAt,
            expiresAt: request.executeAfter)]
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        var release: CheckedContinuation<Void, Never>?
        var answer: PendingResetRequestDTO? = request
        vm.checkResetRequest = {
            await withCheckedContinuation { release = $0 }
            return answer
        }
        var classified: [String] = []
        vm.approveJoinAction = { classified.append($0.id) }
        let load = Task { await vm.loadAll() }
        while release == nil { await Task.yield() }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertTrue(vm.pending.isEmpty, "the device list answered first: its rows wait for the start-over read")
        release?.resume()
        await load.value
        for _ in 0..<200 where vm.pending.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(vm.pending.map(\.id), [request.joinRequestId])
        XCTAssertEqual(vm.resetApprovalRequest, request, "the row is known as the request's before it shows")
        await vm.stopPolling()

        // The start-over read answers first, or fails (nil): the rows show, Approve still classifies.
        answer = nil
        let failed = DevicesSettingViewModel(manager: mgr, approvals: svc)
        failed.checkResetRequest = { nil }
        failed.approveJoinAction = { classified.append($0.id) }
        await failed.loadAll()
        for _ in 0..<200 where failed.pending.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(failed.pending.map(\.id), [request.joinRequestId])
        XCTAssertNil(failed.resetApprovalRequest)
        await failed.approve(failed.pending[0])
        XCTAssertEqual(classified, [request.joinRequestId], "the click path classifies")
        var deniedThroughAction: [String] = []
        failed.denyJoinAction = { deniedThroughAction.append($0.id) }
        await failed.deny(failed.pending[0])
        XCTAssertEqual(deniedThroughAction, [request.joinRequestId], "Deny classifies too")
        await failed.stopPolling()
    }

    /// Review finding 4: after the request's date the banner offers Decline only.
    func testTheBannerAfterTheDateOffersOnlyDecline() async throws {
        let (_, mgr, svc, _) = try await unlockedStack()
        let request = DeviceApprovalServiceTests.resetRequest(publicKey: Data(count: 32))
        var answers: [SyncResetPromptChoice] = []
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        vm.checkResetRequest = { request }
        vm.canApproveResetRequest = { _ in false }
        vm.answerResetRequest = { choice, _ in answers.append(choice) }
        await vm.loadAll()
        XCTAssertEqual(vm.resetApprovalRequest, request)
        XCTAssertFalse(vm.resetApprovalCanApprove)
        await vm.answerResetApproval(.approve)
        XCTAssertTrue(answers.isEmpty, "no approval after the date")
        await vm.answerResetApproval(.decline)
        XCTAssertEqual(answers, [.decline])
        await vm.stopPolling()
    }

    /// A check that finishes after the pane stopped does not publish.
    func testResetApprovalCheckDoesNotPublishAfterThePaneStops() async throws {
        let (_, mgr, svc, _) = try await unlockedStack()
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        var release: CheckedContinuation<Void, Never>?
        vm.checkResetRequest = {
            await withCheckedContinuation { release = $0 }
            return DeviceApprovalServiceTests.resetRequest(publicKey: Data(count: 32))
        }
        let load = Task { await vm.refreshResetApproval() }
        while release == nil { await Task.yield() }
        await vm.stopPolling()
        release?.resume()
        await load.value
        XCTAssertNil(vm.resetApprovalRequest)
    }

    /// PHI-2002 follow-up: the row is ready exactly when `now >= execute_after`, and never
    /// before the server has confirmed a date.
    func testStartOverRowIsReadyFromExecuteAfter() {
        let executeAfter = Date(timeIntervalSince1970: 1_800_000_000)
        let unconfirmed = SyncResetRequestJournal(operationId: UUID(), deviceKeyID: "dev", createdAt: executeAfter)
        let confirmed = unconfirmed.confirmed(executeAfter: executeAfter, joinRequestId: "jr")
        typealias Row = DevicesSettingViewModel.StartOverPending

        XCTAssertNil(Row(journal: nil, now: executeAfter))
        XCTAssertEqual(Row(journal: unconfirmed, now: executeAfter.addingTimeInterval(86_400))?.isReady, false)
        XCTAssertNil(Row(journal: unconfirmed, now: executeAfter)?.executeAfter)
        XCTAssertEqual(Row(journal: confirmed, now: executeAfter.addingTimeInterval(-1))?.isReady, false)
        XCTAssertEqual(Row(journal: confirmed, now: executeAfter)?.isReady, true)
        XCTAssertEqual(Row(journal: confirmed, now: executeAfter.addingTimeInterval(1))?.isReady, true)
        XCTAssertEqual(Row(journal: confirmed, now: executeAfter)?.executeAfter, executeAfter)
    }

    /// A pane opened after the date shows the ready row at once.
    func testStartOverRowIsReadyWhenThePaneOpensAfterTheDate() async throws {
        let (vm, _) = startOverModel(executeAfter: Date(timeIntervalSince1970: 1_800_000_000))
        vm.now = { Date(timeIntervalSince1970: 1_800_000_000 + 60) }
        await vm.loadAll()
        XCTAssertEqual(vm.startOverPending?.isReady, true)
        XCTAssertFalse(vm.showsOrdinarySetupEntry,
                       "a ready request leaves only Continue and Cancel request: the ordinary entry would open the same request")
        await vm.stopPolling()

        let (waiting, _) = startOverModel(executeAfter: Date().addingTimeInterval(3600))
        await waiting.loadAll()
        XCTAssertEqual(waiting.startOverPending?.isReady, false)
        XCTAssertFalse(waiting.showsOrdinarySetupEntry,
                       "before the date the row (date, code, Cancel request) is the only entry (ruled 2026-12-06)")
        await waiting.stopPolling()
    }

    /// A journal whose `PUT` answer never arrived has no date: only the setup window can finish
    /// or repair that request, so the ordinary entry stays beside the row.
    func testAJournalWithoutADateKeepsTheOrdinaryEntry() async throws {
        let (vm, _) = startOverModel(executeAfter: Date().addingTimeInterval(3600))
        let undated = SyncResetRequestJournal(operationId: UUID(), deviceKeyID: "dev", createdAt: Date())
        vm.resetRequestJournal = { undated }
        await vm.loadAll()
        XCTAssertNotNil(vm.startOverPending)
        XCTAssertNil(vm.startOverPending?.executeAfter)
        XCTAssertTrue(vm.showsOrdinarySetupEntry)
        await vm.stopPolling()
    }

    /// Cancel request brings the ordinary entry back; a reconfiguration still hides it.
    func testTheOrdinaryEntryFollowsTheRowAndReconfigurationWins() async throws {
        let (vm, journal) = startOverModel(executeAfter: Date().addingTimeInterval(3600))
        var current: SyncResetRequestJournal? = journal
        vm.resetRequestJournal = { current }
        vm.cancelResetRequestAction = { current = nil; return nil }
        await vm.loadAll()
        XCTAssertFalse(vm.showsOrdinarySetupEntry)
        await vm.cancelStartOver()
        XCTAssertNil(vm.startOverPending)
        XCTAssertTrue(vm.showsOrdinarySetupEntry, "Cancel request brings the card back")
        vm.reconfigurationRequired = { true }
        await vm.loadAll()
        XCTAssertFalse(vm.showsOrdinarySetupEntry, "a reconfiguration still wins")
        await vm.stopPolling()
    }

    /// While the pane is shown the row flips at `execute_after` without a reload; once the
    /// pane has disappeared nothing flips until it loads again.
    func testStartOverRowFlipsAtTheDateOnlyWhileShown() async throws {
        let (shown, _) = startOverModel(executeAfter: Date().addingTimeInterval(0.4))
        await shown.loadAll()
        XCTAssertEqual(shown.startOverPending?.isReady, false)
        try await waitUntil(timeout: 5) { shown.startOverPending?.isReady == true }
        await shown.stopPolling()

        let (hidden, _) = startOverModel(executeAfter: Date().addingTimeInterval(0.4))
        await hidden.loadAll()
        await hidden.stopPolling()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(hidden.startOverPending?.isReady, false, "a hidden pane arms no timer")
        await hidden.loadAll()
        XCTAssertEqual(hidden.startOverPending?.isReady, true, "re-evaluated when the pane appears")
        await hidden.stopPolling()
    }

    // MARK: The row's status read (ruled 2026-12-02: the pane asks the server once when it opens)

    /// A journaled request past its date, with the pane's status read scripted.
    private func statusReadModel(_ outcome: SyncResetRequestRowStatus.Outcome?)
        -> (DevicesSettingViewModel, SyncResetRequestJournal, () -> Int) {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let (vm, journal) = startOverModel(executeAfter: date)
        vm.now = { date.addingTimeInterval(60) }
        var reads = 0
        vm.readResetRequestStatus = { _ in
            reads += 1
            return outcome.map { SyncResetRequestRowStatus(operationId: journal.operationId, outcome: $0) }
        }
        return (vm, journal, { reads })
    }

    func testStillPendingKeepsTheReadyRow() async throws {
        let (vm, _, reads) = statusReadModel(.pending)
        await vm.loadAll()
        await vm.startOverStatusRead?.value
        XCTAssertEqual(reads(), 1, "one status read per load")
        XCTAssertNil(vm.startOverOutcome)
        XCTAssertTrue(vm.startOverReadyShown)
        XCTAssertFalse(vm.showsOrdinarySetupEntry)
        await vm.stopPolling()
    }

    func testAFailedReadKeepsTheRowAsTheJournalSays() async throws {
        let (vm, _, reads) = statusReadModel(nil)
        await vm.loadAll()
        await vm.startOverStatusRead?.value
        XCTAssertEqual(reads(), 1)
        XCTAssertNil(vm.startOverOutcome)
        XCTAssertTrue(vm.startOverReadyShown, "offline, 5xx or signed out: the row is unchanged")
        await vm.stopPolling()
    }

    /// Declined, refused (`blocked`) and expired: no Continue, no Cancel request; Dismiss drops
    /// the journal for that operation only.
    func testAnEndedRequestOffersNoContinueAndDismissesItsOperation() async throws {
        let cases: [(SyncResetRequestRowStatus.Outcome, DevicesSettingViewModel.StartOverOutcome.Kind)] = [
            (.denied, .declined), (.blocked, .blocked), (.expired, .expired)]
        for (outcome, kind) in cases {
            let (vm, journal, _) = statusReadModel(outcome)
            var current: SyncResetRequestJournal? = journal
            vm.resetRequestJournal = { current }
            var dismissed: [UUID] = []
            var cancels = 0
            vm.dismissResetRequestAction = { operation in
                dismissed.append(operation)
                if current?.operationId == operation { current = nil }
            }
            vm.cancelResetRequestAction = { cancels += 1; return nil }
            await vm.loadAll()
            await vm.startOverStatusRead?.value
            XCTAssertEqual(vm.startOverOutcome, .init(operationId: journal.operationId, kind: kind))
            XCTAssertFalse(vm.startOverReadyShown, "\(kind): no Continue")
            XCTAssertTrue(vm.showsOrdinarySetupEntry, "\(kind): the ordinary setup card comes back")
            await vm.cancelStartOver()
            XCTAssertEqual(cancels, 0, "\(kind): no Cancel request")
            await vm.dismissStartOverOutcome()
            XCTAssertEqual(dismissed, [journal.operationId])
            XCTAssertNil(vm.startOverOutcome)
            XCTAssertNil(vm.startOverPending)
            await vm.stopPolling()
        }
    }

    /// Approved: the row sends the user to setup (the join path); never "ready", never Cancel
    /// request (a cancel answered `not_pending` would drop the journal the join needs), no Dismiss.
    func testAnApprovedRequestIsNeverReady() async throws {
        let (vm, journal, _) = statusReadModel(.approved)
        var cancels = 0
        var dismissed = 0
        vm.cancelResetRequestAction = { cancels += 1; return nil }
        vm.dismissResetRequestAction = { _ in dismissed += 1 }
        await vm.loadAll()
        await vm.startOverStatusRead?.value
        XCTAssertEqual(vm.startOverOutcome, .init(operationId: journal.operationId, kind: .approved))
        XCTAssertFalse(vm.startOverReadyShown)
        XCTAssertFalse(vm.showsOrdinarySetupEntry, "Continue setup is the entry: no second one beside it")
        await vm.cancelStartOver()
        await vm.dismissStartOverOutcome()
        XCTAssertEqual(cancels, 0)
        XCTAssertEqual(dismissed, 0)
        XCTAssertNotNil(vm.startOverPending, "the journal stays for setup's join")
        await vm.stopPolling()
    }

    /// Cancelled, 404, not this device's: the controller cleared the journal; the row goes.
    func testAClearedRequestRemovesTheRow() async throws {
        let (vm, journal, _) = statusReadModel(nil)
        var current: SyncResetRequestJournal? = journal
        vm.resetRequestJournal = { current }
        vm.readResetRequestStatus = { _ in
            current = nil
            return SyncResetRequestRowStatus(operationId: journal.operationId, outcome: .cleared)
        }
        await vm.loadAll()
        await vm.startOverStatusRead?.value
        XCTAssertNil(vm.startOverPending)
        XCTAssertNil(vm.startOverOutcome)
        await vm.stopPolling()
    }

    /// The pane closed while the read was out: its answer shows nothing, and the read was told so.
    func testALateAnswerFromAClosedPaneChangesNothing() async throws {
        let (vm, journal, _) = statusReadModel(nil)
        var release: CheckedContinuation<Void, Never>?
        var currentAtAnswer: Bool?
        vm.readResetRequestStatus = { isCurrent in
            await withCheckedContinuation { release = $0 }
            currentAtAnswer = isCurrent()
            return SyncResetRequestRowStatus(operationId: journal.operationId, outcome: .denied)
        }
        await vm.loadAll()
        while release == nil { await Task.yield() }
        await vm.stopPolling()
        release?.resume()
        await vm.startOverStatusRead?.value
        XCTAssertEqual(currentAtAnswer, false)
        XCTAssertNil(vm.startOverOutcome)
    }

    /// The pending and ready row show the code the controller computed for the journaled request;
    /// an ended request's card and a Mac without a journal show none.
    func testTheRowShowsTheRequestsVerificationCode() async throws {
        let (vm, journal, _) = statusReadModel(.pending)
        var current: SyncResetRequestJournal? = journal
        vm.resetRequestJournal = { current }
        vm.startOverVerificationCode = { current == nil ? nil : "K7QP-3M2A" }
        await vm.loadAll()
        await vm.startOverStatusRead?.value
        XCTAssertTrue(vm.startOverReadyShown)
        XCTAssertEqual(vm.startOverCode, "K7QP-3M2A")
        current = nil
        await vm.loadAll()
        XCTAssertNil(vm.startOverCode)
        await vm.stopPolling()
    }

    /// Review finding 2: a Cancel request that finds the request already approved shows the
    /// approved row (Continue setup) instead of dropping it.
    func testCancelThatFindsAnApprovedRequestShowsIt() async throws {
        let (vm, journal, _) = statusReadModel(.pending)
        vm.cancelResetRequestAction = {
            SyncResetRequestRowStatus(operationId: journal.operationId, outcome: .approved)
        }
        await vm.loadAll()
        await vm.startOverStatusRead?.value
        XCTAssertTrue(vm.startOverReadyShown)
        await vm.cancelStartOver()
        XCTAssertEqual(vm.startOverOutcome, .init(operationId: journal.operationId, kind: .approved))
        XCTAssertNotNil(vm.startOverPending)
        XCTAssertFalse(vm.showsOrdinarySetupEntry, "Continue setup is the entry")
        XCTAssertNil(vm.startOverError)
        await vm.stopPolling()
    }

    func testNothingJournaledAsksNothing() async throws {
        let (vm, _, reads) = statusReadModel(.denied)
        vm.resetRequestJournal = { nil }
        await vm.loadAll()
        await vm.startOverStatusRead?.value
        XCTAssertEqual(reads(), 0)
        await vm.stopPolling()
    }

    private func startOverModel(executeAfter: Date) -> (DevicesSettingViewModel, SyncResetRequestJournal) {
        let api = FakeAPI()
        let provider = FakeDeviceKeyProvider()
        let mgr = AccountKeyManager(api: api, deviceKeyProvider: provider)
        let svc = DeviceApprovalService(api: api, keyManager: mgr, deviceKeyProvider: provider)
        let journal = SyncResetRequestJournal(operationId: UUID(), deviceKeyID: "dev", createdAt: Date())
            .confirmed(executeAfter: executeAfter, joinRequestId: "jr")
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        vm.resetRequestJournal = { journal }
        return (vm, journal)
    }

    private func waitUntil(timeout: TimeInterval, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("condition not met within \(timeout) s") }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    func testMappingCompletionDoesNotPublishAfterThePaneStops() async throws {
        let (_, mgr, svc, _) = try await unlockedStack()
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        var resolve: CheckedContinuation<Void, Never>?
        vm.resolveMappingsAfterUnlock = { await withCheckedContinuation { resolve = $0 } }
        vm.pairingComplete = { true }
        var refreshes = 0
        vm.syncReport = { _ in refreshes += 1; return nil }
        let load = Task { await vm.loadAll() }
        let deadline = ContinuousClock.now + .seconds(2)
        while resolve == nil, ContinuousClock.now < deadline { await Task.yield() }
        let completion = try XCTUnwrap(resolve, "Pane never requested mapping recovery")
        await vm.stopPolling()
        completion.resume()
        await load.value
        XCTAssertEqual(refreshes, 0)
        XCTAssertFalse(vm.isUnlocked)
    }

    func testMappingCompletionDoesNotPublishAfterTheAccountChanges() async throws {
        let (_, mgr, svc, _) = try await unlockedStack()
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        var current = true
        vm.isCurrentAccount = { current }
        vm.resolveMappingsAfterUnlock = { current = false }
        vm.pairingComplete = { true }
        var refreshes = 0
        vm.syncReport = { _ in refreshes += 1; return nil }
        await vm.loadAll()
        XCTAssertEqual(refreshes, 0)
        XCTAssertFalse(vm.isUnlocked)
    }

    func testLoadAllNeedsJoinAndApproveBlocked() async throws {
        let api = FakeAPI()
        _ = try await AccountKeyManager(api: api, deviceKeyProvider: FakeDeviceKeyProvider()).bootstrap()
        let provider = FakeDeviceKeyProvider()                    // different, unjoined device
        let mgr = AccountKeyManager(api: api, deviceKeyProvider: provider)
        let svc = DeviceApprovalService(api: api, keyManager: mgr, deviceKeyProvider: provider)
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        await vm.loadAll()
        XCTAssertEqual(vm.unlockState, .needsJoin)

        let joiner = Curve25519.KeyAgreement.PrivateKey()
        await vm.approve(PendingApproval(id: "jr-1", name: "Air", platform: "macos", verificationCode: "X",
            deadline: Date(), requestingPublicKey: joiner.publicKey.rawRepresentation))
        XCTAssertNotNil(vm.actionError)
        XCTAssertTrue(api.approveCalls.isEmpty)
    }

    func testDenyCallsService() async throws {
        let (api, mgr, svc, _) = try await unlockedStack()
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        await vm.loadAll()
        await vm.deny(PendingApproval(id: "jr-7", name: "Air", platform: "macos", verificationCode: "X",
            deadline: Date(), requestingPublicKey: Data()))
        XCTAssertEqual(api.denyCalls, ["jr-7"])
        await vm.stopPolling()
    }

    func testSyncNowUsesTheRequestAPIAndAnnouncesTheEnd() async throws {
        let (_, mgr, svc, _) = try await unlockedStack()
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        vm.pairingComplete = { true }
        let started = Date(timeIntervalSince1970: 100)
        var detail = SyncNativeDetail()
        detail.kinds[.bookmarks] = SyncKindStatus(received: 2, sent: 1, activityAt: started, pending: 0, held: 1)
        var report = SyncHelper.Report()
        report.requiredIDs = ["phi"]
        report.snapshots = ["phi": SyncContextSnapshot(id: "phi", phase: .syncing, lastSuccess: nil, revision: 3, detail: detail)]
        report.summary = SyncStatusSummary(phase: .syncing, lastSuccess: nil)
        report.request = .inFlight(startedAt: started)
        var requests = 0
        vm.syncNowReport = { requests += 1; return report }
        vm.syncReport = { _ in report }
        await vm.loadAll()
        await vm.syncNow()
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(vm.requestState, .inFlight(startedAt: started))
        XCTAssertEqual(vm.nativeDetail, detail)
        XCTAssertTrue(vm.syncNowButton.showsProgress)
        XCTAssertFalse(vm.syncNowButton.isEnabled)
        XCTAssertNil(vm.syncNowOutcome)

        report.request = .idle
        report.summary = SyncStatusSummary(phase: .upToDate, lastSuccess: started)
        await vm.refreshStatus()
        XCTAssertEqual(vm.syncNowOutcome, .init(serial: 1, result: .finished))
        XCTAssertTrue(vm.syncNowButton.isEnabled)

        // A request that ends without a newer common success is a failure; a problem recorded
        // before the tap is not named.
        report.request = .inFlight(startedAt: started)
        await vm.syncNow()
        detail.lastProblem = SyncErrorSummary(category: .offline, kind: nil, at: started)
        report.snapshots["phi"] = SyncContextSnapshot(id: "phi", phase: .offline, lastSuccess: started, revision: 4, detail: detail)
        report.summary = SyncStatusSummary(phase: .offline, lastSuccess: started)
        report.request = .idle
        await vm.refreshStatus()
        XCTAssertEqual(vm.syncNowOutcome, .init(serial: 2, result: .failed(nil)))

        // A problem recorded after the tap is named.
        report.request = .inFlight(startedAt: started)
        await vm.syncNow()
        detail.lastProblem = SyncErrorSummary(category: .offline, kind: nil, at: Date())
        report.snapshots["phi"] = SyncContextSnapshot(id: "phi", phase: .offline, lastSuccess: started, revision: 5, detail: detail)
        report.request = .idle
        await vm.refreshStatus()
        XCTAssertEqual(vm.syncNowOutcome, .init(serial: 3, result: .failed(.offline)))

        // A newer common success is finished even when a new round already runs.
        report.request = .inFlight(startedAt: started)
        await vm.syncNow()
        report.summary = SyncStatusSummary(phase: .syncing, lastSuccess: Date())
        report.request = .idle
        await vm.refreshStatus()
        XCTAssertEqual(vm.syncNowOutcome, .init(serial: 4, result: .finished))
        // A sync the tap did not start still disables the button and shows progress.
        XCTAssertFalse(vm.syncNowButton.isEnabled)
        XCTAssertTrue(vm.syncNowButton.showsProgress)

        // A tap clears the previous outcome; a request dropped with the helper (no report)
        // ends silently.
        report.request = .inFlight(startedAt: started)
        await vm.syncNow()
        XCTAssertNil(vm.syncNowOutcome)
        vm.syncReport = { _ in nil }
        await vm.refreshStatus()
        XCTAssertNil(vm.syncNowOutcome)
        await vm.stopPolling()
    }

    func testLoadAllSignedOutShowsSignInWithoutKeyRequest() async throws {
        let api = FakeAPI()
        // What the real client throws when there is no token to send.
        api.deviceEnvelopeError = KeyAPIError.transport(URLError(.userAuthenticationRequired))
        let provider = FakeDeviceKeyProvider()
        let mgr = AccountKeyManager(api: api, deviceKeyProvider: provider)
        let svc = DeviceApprovalService(api: api, keyManager: mgr, deviceKeyProvider: provider)
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        vm.isSignedIn = { false }
        await vm.loadAll()
        XCTAssertEqual(vm.unlockState, .notSignedIn)
        XCTAssertNil(vm.actionError)
    }

    /// Opening the pane observes; it never asks the helper for a round.
    func testLoadAllOnlyObservesAndDoesNotRequestARound() async throws {
        let (_, mgr, svc, _) = try await unlockedStack()
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        vm.pairingComplete = { true }
        var requests: [Bool] = []
        vm.syncReport = { requestSync in requests.append(requestSync); return nil }
        await vm.loadAll()
        XCTAssertEqual(vm.unlockState, .unlocked)
        XCTAssertEqual(requests, [false])
        await vm.stopPolling()
    }

    /// The mapping pass belongs to a load that started locked; a reload of an unlocked
    /// pane does not run one.
    func testOnlyALoadThatStartedLockedResolvesMappings() async throws {
        let (api, mgr, svc, _) = try await unlockedStack()
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        vm.accountID = { "account-a" }
        vm.pairingComplete = { true }
        var passes = 0
        vm.resolveMappingsAfterUnlock = { passes += 1 }
        vm.syncReport = { _ in nil }

        api.deviceEnvelopeError = KeyAPIError.transport(URLError(.notConnectedToInternet))
        await vm.loadAll()
        XCTAssertEqual(passes, 0, "a failed first load unlocks nothing")

        api.deviceEnvelopeError = nil
        await vm.loadAll()  // Retry
        XCTAssertEqual(passes, 1)
        XCTAssertEqual(vm.unlockState, .unlocked)

        await vm.loadAll()  // the pane shown again
        XCTAssertEqual(passes, 1)
        await vm.stopPolling()
    }

    func testFailedReloadKeepsTheUnlockedPane() async throws {
        let (api, mgr, svc, _) = try await unlockedStack()
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        vm.accountID = { "account-a" }
        await vm.loadAll()
        XCTAssertEqual(vm.unlockState, .unlocked)

        api.deviceEnvelopeError = KeyAPIError.transport(URLError(.notConnectedToInternet))
        await vm.loadAll()
        XCTAssertEqual(vm.unlockState, .unlocked)
        await vm.stopPolling()
    }

    func testFailedFirstLoadShowsTheFailure() async throws {
        let (api, mgr, svc, _) = try await unlockedStack()
        api.deviceEnvelopeError = KeyAPIError.transport(URLError(.notConnectedToInternet))
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        await vm.loadAll()
        XCTAssertEqual(vm.unlockState, .failed(DevicesSettingViewModel.requestFailed))
    }

    func testFailedReloadForAnotherAccountShowsTheFailure() async throws {
        let (api, mgr, svc, _) = try await unlockedStack()
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        var account = "account-a"
        vm.accountID = { account }
        await vm.loadAll()
        XCTAssertEqual(vm.unlockState, .unlocked)

        account = "account-b"
        api.deviceEnvelopeError = KeyAPIError.transport(URLError(.notConnectedToInternet))
        await vm.loadAll()
        XCTAssertEqual(vm.unlockState, .failed(DevicesSettingViewModel.requestFailed))
        await vm.stopPolling()
    }

    func testFailedPaneReloadsOnceWhenTheConnectionReturns() async throws {
        let (api, mgr, svc, _) = try await unlockedStack()
        api.deviceEnvelopeError = KeyAPIError.transport(URLError(.notConnectedToInternet))
        let vm = DevicesSettingViewModel(manager: mgr, approvals: svc)
        var loads = 0
        vm.isSignedIn = { loads += 1; return true } // Read once per `loadAll()`.
        var onUpdate: (@MainActor (Bool) -> Void)?
        var observations = 0
        vm.observeNetworkPath = { handler in observations += 1; onUpdate = handler; return {} }
        vm.connectivityReloadDelay = 0
        await vm.loadAll()
        XCTAssertEqual(vm.unlockState, .failed(DevicesSettingViewModel.requestFailed))
        XCTAssertEqual(observations, 1)

        // The first update reports the path as it is; a satisfied one does not reload.
        onUpdate?(true)
        XCTAssertNil(vm.connectivityReload)

        onUpdate?(false)
        onUpdate?(true)
        let reload = try XCTUnwrap(vm.connectivityReload)
        await reload.value
        XCTAssertEqual(loads, 2)
        // Still failing: the reload watches again, and its first satisfied update does not loop.
        XCTAssertEqual(vm.unlockState, .failed(DevicesSettingViewModel.requestFailed))
        XCTAssertEqual(observations, 2)
        onUpdate?(true)
        XCTAssertNil(vm.connectivityReload)
        XCTAssertEqual(loads, 2)
    }
}
