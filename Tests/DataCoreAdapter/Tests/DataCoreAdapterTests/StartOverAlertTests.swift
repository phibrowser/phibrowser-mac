import AppKit
import XCTest
import PhiDataCore
@testable import DataCoreAdapter

private func startOver(_ id: String = "join-9", approvable: Bool = true) -> Phi_Host_V1_StartOverRequest {
    var request = Phi_Host_V1_StartOverRequest()
    request.joinRequestID = id
    request.name = "Old Mac"
    request.platform = "macos"
    request.verificationCode = "K7QP-3M2A"
    request.createdMs = 1_796_000_000_000
    request.executeAfterMs = 1_796_172_800_000
    request.approvable = approvable
    return request
}

private func listed(_ request: Phi_Host_V1_StartOverRequest?) -> Phi_Host_V1_JoinRequests {
    var answer = Phi_Host_V1_JoinRequests()
    answer.outcome = .listed
    if let request { answer.startOver = request }
    return answer
}

private func unread(_ outcome: Phi_Host_V1_JoinRequestsOutcome) -> Phi_Host_V1_JoinRequests {
    var answer = Phi_Host_V1_JoinRequests()
    answer.outcome = outcome
    return answer
}

/// The mount's key service: `answers` in their order, then `standing`.
@MainActor
private final class ScriptedStartOverSource: DataCoreStartOverSource {
    var answers: [Phi_Host_V1_JoinRequests?] = []
    var standing: Phi_Host_V1_JoinRequests? = listed(nil)
    var decision: Phi_Host_V1_JoinRequestDecisionOutcome? = .approved
    /// Runs inside a read, before it is answered.
    var duringRead: (() async -> Void)?
    private(set) var reads = 0
    private(set) var sent: [String] = []

    func listJoinRequests() async -> Phi_Host_V1_JoinRequests? {
        reads += 1
        let answer = answers.isEmpty ? standing : answers.removeFirst()
        let during = duringRead
        duringRead = nil
        await during?()
        return answer
    }

    func approveJoinRequest(_ id: String, code: String) async -> Phi_Host_V1_JoinRequestDecisionOutcome? {
        sent.append("approve \(id) \(code)")
        return decision
    }

    func denyJoinRequest(_ id: String) async -> Phi_Host_V1_JoinRequestDecisionOutcome? {
        sent.append("deny \(id)")
        return decision
    }
}

/// The alert host without windows: an alert waits for `turn()`, as the real
/// one waits for the run loop, and then stays up until `press` or `close`.
@MainActor
private final class RecordingStartOverPresenter: DataCoreStartOverPresenting {
    private var waiting: [() -> Void] = []
    private(set) var prompts: [(id: String, offersYes: Bool)] = []
    private(set) var codes: [String] = []
    private(set) var answers: [DataCoreStartOverAnswer] = []
    private(set) var closed: [String] = []
    private var up: (id: String, press: (DataCoreStartOverChoice) -> Void)?
    var scheduled: Int { waiting.count }
    var isUp: Bool { up != nil }

    func presentPrompt(_ request: Phi_Host_V1_StartOverRequest, canApprove: @escaping @MainActor () -> Bool,
                       isCurrent: @escaping @MainActor () -> Bool,
                       answer: @escaping @MainActor (DataCoreStartOverChoice) -> Void) {
        waiting.append {
            guard isCurrent() else { return }
            self.prompts.append((request.joinRequestID, canApprove()))
            self.up = (request.joinRequestID, answer)
        }
    }

    func presentCode(_ request: Phi_Host_V1_StartOverRequest, isCurrent: @escaping @MainActor () -> Bool,
                     confirm: @escaping @MainActor (Bool) -> Void) {
        waiting.append {
            guard isCurrent() else { return confirm(false) }
            self.codes.append(request.verificationCode)
            self.up = (request.joinRequestID, { confirm($0 == .approve) })
        }
    }

    func presentAnswer(_ answer: DataCoreStartOverAnswer) { answers.append(answer) }

    func close(_ joinRequestID: String) {
        guard up?.id == joinRequestID else { return }
        closed.append(joinRequestID)
        press(.dismiss)
    }

    /// The run loop reaches the alerts that wait, until one is up.
    func turn() {
        while up == nil, !waiting.isEmpty { waiting.removeFirst()() }
    }

    func press(_ choice: DataCoreStartOverChoice) {
        let alert = up
        up = nil
        alert?.press(choice)
    }
}

/// When the "Was that you?" alert about another device's request to start
/// sync over is shown, not shown and closed, and how it is answered
/// (`DataCoreStartOverCenter`).
@MainActor
final class StartOverAlertTests: XCTestCase {
    private var source: ScriptedStartOverSource!
    private var presenter: RecordingStartOverPresenter!
    private var ledger: DataCoreStartOverLedger!
    private var works: DataCoreKeyServiceWorks!
    private var signedIn = true
    /// An hour after the requests were made.
    private var now = Date(timeIntervalSince1970: 1_796_003_600)
    private var pauses: [Duration] = []

    override func setUp() async throws {
        source = ScriptedStartOverSource()
        presenter = RecordingStartOverPresenter()
        ledger = DataCoreStartOverLedger()
        works = DataCoreKeyServiceWorks()
        signedIn = true
        now = Date(timeIntervalSince1970: 1_796_003_600)
        pauses = []
    }

    private func makeCenter() -> DataCoreStartOverCenter {
        DataCoreStartOverCenter(source: source, works: works, presenter: presenter, ledger: ledger,
                                isCurrentAccount: { [unowned self] in signedIn }, now: { [unowned self] in now },
                                pause: { [weak self] length in await self?.paused(length) })
    }

    private func paused(_ length: Duration) { pauses.append(length) }

    private func settle(_ done: () -> Bool = { false }) async {
        for _ in 0..<300 where !done() { await Task.yield() }
    }

    /// A center whose mount is ready and whose first read is over.
    private func readyCenter() async -> DataCoreStartOverCenter {
        let center = makeCenter()
        center.take(.ready)
        await settle()
        return center
    }

    // MARK: Show

    func testARequestThatWaitsAtTheLaunchIsAskedAboutWhenTheSyncIsReady() async {
        source.standing = listed(startOver())
        let center = makeCenter()
        for state in [DataCoreSyncState.unlocking, .resolving, .waiting] {
            center.take(state)
            await center.check(.notice)
        }
        XCTAssertEqual(source.reads, 0, "nothing is read before this Mac can answer")
        center.take(.ready)
        await settle()
        presenter.turn()
        XCTAssertEqual(presenter.prompts.map(\.id), ["join-9"])
        XCTAssertEqual(presenter.prompts.map(\.offersYes), [true])
        XCTAssertEqual(center.pending, startOver())
    }

    func testANoticeShowsANewRequestOnceAndNotAgain() async {
        let center = await readyCenter()
        presenter.turn()
        XCTAssertTrue(presenter.prompts.isEmpty)
        source.standing = listed(startOver())
        await center.check(.notice)
        presenter.turn()
        XCTAssertEqual(presenter.prompts.count, 1)
        presenter.press(.dismiss)
        // Not Now decides nothing: the banner keeps the request, and neither
        // a later notice, the pane's poll nor a new mount asks again.
        await settle()
        XCTAssertEqual(center.pending, startOver())
        XCTAssertTrue(source.sent.isEmpty && presenter.answers.isEmpty)
        await center.check(.notice)
        center.take(listed(startOver()))
        center.take(.notStarted)
        XCTAssertNil(center.pending)
        center.take(.ready)
        await settle()
        presenter.turn()
        XCTAssertEqual(center.pending, startOver())
        XCTAssertEqual(presenter.prompts.count, 1)
        // Another request is another question.
        source.standing = listed(startOver("join-10"))
        await center.check(.notice)
        presenter.turn()
        XCTAssertEqual(presenter.prompts.map(\.id), ["join-9", "join-10"])
    }

    /// A read that runs may have been answered before the notice.
    func testNoticesDuringAReadAreFollowedByOneLaterRead() async {
        let center = await readyCenter()
        let before = source.reads
        source.answers = [listed(nil), listed(startOver())]
        source.standing = listed(startOver())
        source.duringRead = { [unowned self] in
            Task { await center.check(.notice) }
            Task { await center.check(.notice) }
            Task { await center.check(.wake) }
            await settle()
        }
        await center.check(.wake)
        XCTAssertEqual(source.reads - before, 2)
        presenter.turn()
        XCTAssertEqual(presenter.prompts.count, 1)
        // A trigger that brings no news shares the read that runs.
        source.duringRead = { [unowned self] in
            Task { await center.check(.wake) }
            await settle()
        }
        await center.check(.wake)
        XCTAssertEqual(source.reads - before, 3)
    }

    func testAReadWithoutAnAnswerIsMadeAgainAndKeepsWhatIsKnown() async {
        source.answers = [unread(.busy), nil, unread(.unavailable)]
        source.standing = listed(startOver())
        let center = makeCenter()
        center.take(.ready)
        await settle { center.pending != nil }
        XCTAssertEqual(pauses, DataCoreStartOverCenter.retryPauses)
        presenter.turn()
        XCTAssertEqual(presenter.prompts.count, 1)
        // The service does not answer any more: the request and its alert stay,
        // and the reads end after the last pause.
        source.standing = unread(.unavailable)
        pauses = []
        let before = source.reads
        await center.check(.notice)
        await settle()
        XCTAssertEqual(pauses, DataCoreStartOverCenter.retryPauses)
        XCTAssertEqual(source.reads - before, 4)
        XCTAssertEqual(center.pending, startOver())
        XCTAssertTrue(presenter.isUp)
        // Neither does a sign-in that has to be renewed end it.
        XCTAssertFalse(center.take(unread(.notSignedIn)))
        center.take(.notSignedIn)
        XCTAssertEqual(center.pending, startOver())
        XCTAssertTrue(presenter.isUp)
    }

    func testTheFallbackReadsAtMostOnceAMinute() async {
        let center = await readyCenter()
        let before = source.reads
        await center.check(.fallback)
        now += 59
        await center.check(.fallback)
        XCTAssertEqual(source.reads, before)
        now += 1
        source.standing = listed(startOver())
        await center.check(.fallback)
        XCTAssertEqual(source.reads, before + 1)
        presenter.turn()
        XCTAssertEqual(presenter.prompts.count, 1)
    }

    // MARK: Do not show

    func testNeitherTheGuestNorABuildWithoutTheFeatureIsAsked() {
        let account = DataCoreMountOwner.account(id: "acct-1", backend: "staging")
        XCTAssertTrue(DataCoreStartOverCenter.isOffered(account, buildSupportsAuthentication: true, offersStartOver: true))
        XCTAssertFalse(DataCoreStartOverCenter.isOffered(.guest, buildSupportsAuthentication: true, offersStartOver: true))
        XCTAssertFalse(DataCoreStartOverCenter.isOffered(account, buildSupportsAuthentication: false, offersStartOver: true))
        XCTAssertFalse(DataCoreStartOverCenter.isOffered(account, buildSupportsAuthentication: true, offersStartOver: false))
    }

    /// An import runs before the mount, and a Mac that is not set up has no
    /// unlock: neither has a sync that is ready.
    func testNothingIsReadOrShownWithoutAReadySync() async {
        source.standing = listed(startOver())
        for state in DataCoreSyncState.allCases where state != .ready {
            let center = makeCenter()
            center.take(state)
            await center.check(.notice)
            await center.check(.wake)
            center.take(listed(startOver()))
            presenter.turn()
            XCTAssertNil(center.pending, "\(state)")
        }
        XCTAssertEqual(source.reads, 0)
        XCTAssertTrue(presenter.prompts.isEmpty)
    }

    func testAnAccountThatIsNotTheSignedInOneIsNotAsked() async {
        source.standing = listed(startOver())
        signedIn = false
        let center = await readyCenter()
        XCTAssertEqual(source.reads, 0)
        XCTAssertNil(center.pending)
        // Signed out between the read and the alert's turn.
        signedIn = true
        await center.check(.notice)
        XCTAssertEqual(presenter.scheduled, 1)
        signedIn = false
        presenter.turn()
        XCTAssertTrue(presenter.prompts.isEmpty)
        let answered = await center.answer(.decline, to: startOver())
        XCTAssertNil(answered)
        XCTAssertTrue(source.sent.isEmpty)
    }

    func testNothingIsReadOrShownWhileTheSetupSheetIsOpen() async {
        let center = await readyCenter()
        let before = source.reads
        source.standing = listed(startOver())
        center.setupOnScreen = true
        await center.check(.notice)
        XCTAssertEqual(source.reads, before)
        center.setupOnScreen = false
        await settle()
        presenter.turn()
        XCTAssertEqual(presenter.prompts.count, 1)
        // Closed again with nothing missed: no read.
        let after = source.reads
        center.setupOnScreen = true
        center.setupOnScreen = false
        await settle()
        XCTAssertEqual(source.reads, after)
        // A read that was under way when the sheet opened shows nothing over it.
        center.setupOnScreen = true
        center.take(listed(startOver("join-10")))
        presenter.turn()
        XCTAssertEqual(presenter.prompts.count, 1)
        source.standing = listed(startOver("join-10"))
        center.setupOnScreen = false
        await settle()
        presenter.press(.dismiss)
        presenter.turn()
        XCTAssertEqual(presenter.prompts.map(\.id), ["join-9", "join-10"])
    }

    func testARequestThatEndedBeforeTheAlertsTurnShowsNothing() async {
        source.standing = listed(startOver())
        let center = await readyCenter()
        XCTAssertEqual(presenter.scheduled, 1)
        source.standing = listed(nil)
        await center.check(.notice)
        presenter.turn()
        XCTAssertTrue(presenter.prompts.isEmpty)
    }

    // MARK: Close

    func testAnAnswerElsewhereClosesTheOpenAlertAndSendsNothing() async {
        source.standing = listed(startOver())
        let center = await readyCenter()
        presenter.turn()
        XCTAssertTrue(presenter.isUp)
        source.standing = listed(nil)
        await center.check(.notice)
        await settle()
        XCTAssertEqual(presenter.closed, ["join-9"])
        XCTAssertFalse(presenter.isUp)
        XCTAssertNil(center.pending)
        XCTAssertTrue(source.sent.isEmpty && presenter.answers.isEmpty)
    }

    /// The Sync pane's own read tells it as well, and the code step closes
    /// like the alert.
    func testAnAnswerElsewhereClosesTheCodeStep() async {
        source.standing = listed(startOver())
        let center = await readyCenter()
        presenter.turn()
        presenter.press(.approve)
        await settle { self.presenter.scheduled == 1 }
        presenter.turn()
        XCTAssertEqual(presenter.codes, ["K7QP-3M2A"])
        center.take(listed(nil))
        await settle()
        XCTAssertEqual(presenter.closed, ["join-9"])
        XCTAssertTrue(source.sent.isEmpty && presenter.answers.isEmpty)
        XCTAssertTrue(center.answering.isEmpty)
    }

    /// The mount ends under the open alert: it closes, and because the user
    /// did not answer, the next mount asks once more, once.
    func testASignOutClosesTheAlertAndTheNextMountAsksAgain() async {
        source.standing = listed(startOver())
        let center = await readyCenter()
        presenter.turn()
        center.take(.notStarted)
        await settle()
        XCTAssertEqual(presenter.closed, ["join-9"])
        XCTAssertNil(center.pending)
        center.take(.ready)
        await settle()
        presenter.turn()
        presenter.press(.dismiss)
        presenter.turn()
        XCTAssertEqual(presenter.prompts.count, 2)
        XCTAssertFalse(presenter.isUp)
    }

    /// The same with an alert that still waits for its turn: one is shown.
    func testAnAlertThatWaitedOverTwoMountsIsShownOnce() async {
        source.standing = listed(startOver())
        let center = await readyCenter()
        center.take(.notStarted)
        center.take(.ready)
        await settle()
        XCTAssertEqual(presenter.scheduled, 2)
        presenter.turn()
        presenter.press(.dismiss)
        presenter.turn()
        XCTAssertEqual(presenter.prompts.count, 1)
    }

    /// The answer of a read that the mount's end overtook is not taken.
    func testAReadOfAnEndedMountShowsNothing() async {
        source.standing = listed(startOver())
        let center = makeCenter()
        source.duringRead = { [unowned self] in
            center.take(.stopped)
            center.take(.ready)
            source.standing = listed(nil)
            await settle()
        }
        center.take(.ready)
        await settle { self.source.reads == 2 }
        await settle()
        XCTAssertEqual(presenter.scheduled, 0)
        presenter.turn()
        XCTAssertNil(center.pending)
        XCTAssertTrue(presenter.prompts.isEmpty)
        XCTAssertEqual(source.reads, 2)
    }

    // MARK: Answer

    func testYesTakesTheCodeStepThenApprovesAndReadsAgain() async {
        source.answers = [listed(startOver())]
        let center = await readyCenter()
        presenter.turn()
        presenter.press(.approve)
        await settle { self.presenter.scheduled == 1 }
        XCTAssertTrue(source.sent.isEmpty, "nothing is sent before the codes are compared")
        XCTAssertEqual(center.answering, ["join-9"])
        // The banner is not a second way in while the alert is being answered.
        let second = await center.answer(.decline, to: startOver())
        XCTAssertNil(second)
        presenter.turn()
        presenter.press(.approve)
        await settle()
        XCTAssertEqual(source.sent, ["approve join-9 K7QP-3M2A"])
        XCTAssertEqual(presenter.answers, [.approved])
        XCTAssertNil(center.pending)
        XCTAssertTrue(center.answering.isEmpty)
        XCTAssertEqual(source.reads, 2)
    }

    func testCancelInTheCodeStepSendsNothingAndTheBannerAsksForTheCodeAgain() async {
        source.standing = listed(startOver())
        let center = await readyCenter()
        presenter.turn()
        presenter.press(.approve)
        await settle { self.presenter.scheduled == 1 }
        presenter.turn()
        presenter.press(.dismiss)
        await settle()
        XCTAssertTrue(source.sent.isEmpty && presenter.answers.isEmpty)
        XCTAssertEqual(center.pending, startOver())
        // The banner's Approve.
        let approval = Task { await center.answer(.approve, to: startOver()) }
        await settle { self.presenter.scheduled == 1 }
        presenter.turn()
        XCTAssertEqual(presenter.codes.count, 2)
        presenter.press(.approve)
        let answered = await approval.value
        XCTAssertEqual(answered, .approved)
        XCTAssertEqual(presenter.prompts.count, 1)
    }

    /// An answer on the banner before the alert's turn: the alert is not shown.
    func testAnAnswerOnTheBannerTakesTheWaitingAlertAway() async {
        source.answers = [listed(startOver())]
        source.decision = .declinedStartOver
        let center = await readyCenter()
        XCTAssertEqual(presenter.scheduled, 1)
        let answered = await center.answer(.decline, to: startOver())
        XCTAssertEqual(answered, .declined)
        XCTAssertEqual(source.sent, ["deny join-9"])
        XCTAssertEqual(presenter.answers, [.declined])
        presenter.turn()
        XCTAssertTrue(presenter.prompts.isEmpty)
        XCTAssertNil(center.pending)
    }

    /// The answer went through, so the request is over even when the read
    /// after it gets no answer.
    func testAnAnswerThatWentThroughEndsTheRequestWithoutAnotherRead() async {
        source.answers = [listed(startOver())]
        source.standing = unread(.unavailable)
        source.decision = .declinedStartOver
        let center = await readyCenter()
        presenter.turn()
        presenter.press(.decline)
        await settle()
        XCTAssertEqual(presenter.answers, [.declined])
        XCTAssertNil(center.pending)
    }

    func testAFailedAnswerSaysWhyAndKeepsTheRequest() async {
        source.standing = listed(startOver())
        source.decision = .unavailable
        let center = await readyCenter()
        presenter.turn()
        presenter.press(.decline)
        await settle()
        XCTAssertEqual(presenter.answers, [.failed(.unavailable)])
        XCTAssertEqual(center.pending, startOver())
        presenter.turn()
        XCTAssertEqual(presenter.prompts.count, 1)
    }

    // MARK: After the date

    func testAnExpiredRequestOffersOnlyTheDecline() async {
        source.standing = listed(startOver(approvable: false))
        source.decision = .declinedStartOver
        let center = await readyCenter()
        presenter.turn()
        XCTAssertEqual(presenter.prompts.map(\.offersYes), [false])
        presenter.press(.decline)
        await settle()
        XCTAssertEqual(source.sent, ["deny join-9"])
        // The banner's Approve cannot be pressed, and would send nothing.
        source.decision = .approved
        let refused = await center.answer(.approve, to: startOver(approvable: false))
        XCTAssertEqual(refused, .failed(.expired))
        XCTAssertTrue(presenter.codes.isEmpty)
        XCTAssertEqual(source.sent.count, 1)
    }

    /// The date comes after the read, while the alert waits or is up.
    func testTheDateThatComesAfterTheReadTakesYesAway() async {
        source.standing = listed(startOver())
        let center = await readyCenter()
        XCTAssertTrue(center.canApprove(startOver()))
        now = Date(timeIntervalSince1970: 1_796_172_800)
        XCTAssertFalse(center.canApprove(startOver()))
        presenter.turn()
        XCTAssertEqual(presenter.prompts.map(\.offersYes), [false])
    }

    /// This Mac's clock is behind: the service refuses the approval, and it is
    /// not offered again.
    func testAnApprovalRefusedForItsDateIsNotOfferedAgain() async {
        source.standing = listed(startOver())
        source.decision = .expired
        let center = await readyCenter()
        presenter.turn()
        presenter.press(.approve)
        await settle { self.presenter.scheduled == 1 }
        presenter.turn()
        presenter.press(.approve)
        await settle()
        XCTAssertEqual(presenter.answers, [.failed(.expired)])
        XCTAssertEqual(center.pending, startOver())
        XCTAssertFalse(center.canApprove(startOver()))
    }
}

/// The alerts themselves: the development line's texts and buttons, and no
/// button that Return presses where one gives access to the account's data.
/// Nothing is shown here.
@MainActor
final class StartOverAlertPresenterTests: XCTestCase {
    override func setUp() async throws { _ = NSApplication.shared }

    func testThePromptNamesTheRequestAndKeepsReturnOffItsButtons() {
        let alert = DataCoreStartOverAlertPresenter.promptAlert(for: startOver(), canApprove: true)
        XCTAssertEqual(alert.messageText, "Was that you?")
        XCTAssertTrue(alert.informativeText.hasPrefix("“Old Mac” (macOS) asked on "))
        XCTAssertTrue(alert.informativeText.contains(DataCoreStartOverText.formatted(ms: 1_796_172_800_000)))
        XCTAssertEqual(alert.buttons.map(\.title), ["Yes, let that Mac join", "No, it wasn’t me", "Not Now"])
        XCTAssertEqual(alert.buttons.map(\.keyEquivalent), ["", "", "\u{1b}"])
        let choices = [NSApplication.ModalResponse.alertFirstButtonReturn, .alertSecondButtonReturn,
                       .alertThirdButtonReturn, .abort].map {
            DataCoreStartOverAlertPresenter.choice(for: $0, canApprove: true)
        }
        XCTAssertEqual(choices, [.approve, .decline, .dismiss, .dismiss])
    }

    func testThePromptAfterTheDateHasNoYes() {
        let alert = DataCoreStartOverAlertPresenter.promptAlert(for: startOver(), canApprove: false)
        XCTAssertEqual(alert.informativeText, DataCoreStartOverText.promptMessageAfterDate(startOver()))
        XCTAssertEqual(alert.buttons.map(\.title), ["No, it wasn’t me", "Not Now"])
        XCTAssertEqual(alert.buttons.map(\.keyEquivalent), ["", "\u{1b}"])
        let choices = [NSApplication.ModalResponse.alertFirstButtonReturn, .alertSecondButtonReturn, .abort].map {
            DataCoreStartOverAlertPresenter.choice(for: $0, canApprove: false)
        }
        XCTAssertEqual(choices, [.decline, .dismiss, .dismiss])
    }

    func testTheCodeStepShowsTheCodeAndKeepsReturnOffTheConfirmation() {
        let alert = DataCoreStartOverAlertPresenter.codeAlert(for: startOver())
        XCTAssertEqual(alert.messageText, "Check the code")
        XCTAssertEqual((alert.accessoryView as? NSTextField)?.stringValue, "K7QP-3M2A")
        XCTAssertEqual(alert.buttons.map(\.title), ["Same code, let it join", "Cancel"])
        XCTAssertEqual(alert.buttons.map(\.keyEquivalent), ["", "\u{1b}"])
    }

    func testEachAnswerHasItsAlert() {
        XCTAssertEqual(DataCoreStartOverAlertPresenter.answerAlert(for: .approved).messageText,
                       "That Mac can now set up sync. Nothing was deleted.")
        let declined = DataCoreStartOverAlertPresenter.answerAlert(for: .declined)
        XCTAssertEqual(declined.messageText, "Someone may have access to your account.")
        XCTAssertEqual(declined.buttons.map(\.title), ["Open Account Page", "Close"])
        XCTAssertEqual(DataCoreStartOverAlertPresenter.answerAlert(for: .failed(.expired)).messageText,
                       "That request already expired.")
    }

    /// An alert is scheduled, never entered on the caller's stack, and at its
    /// turn a request that is gone shows nothing and confirms nothing.
    func testAnAlertWaitsForItsTurnAndIsSkippedWhenTheRequestIsGone() {
        var scheduled: [() -> Void] = []
        let presenter = DataCoreStartOverAlertPresenter(scheduler: { scheduled.append($0) }, openAccountPage: {})
        var choices: [DataCoreStartOverChoice] = []
        var confirmed: [Bool] = []
        presenter.presentPrompt(startOver(), canApprove: { true }, isCurrent: { false }, answer: { choices.append($0) })
        presenter.presentCode(startOver(), isCurrent: { false }, confirm: { confirmed.append($0) })
        XCTAssertEqual(scheduled.count, 2)
        XCTAssertTrue(confirmed.isEmpty)
        scheduled.forEach { $0() }
        XCTAssertTrue(choices.isEmpty)
        XCTAssertEqual(confirmed, [false])
        presenter.close("join-9")
    }
}
