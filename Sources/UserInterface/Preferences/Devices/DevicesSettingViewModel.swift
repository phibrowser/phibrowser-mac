import Foundation

/// Drives the Settings → Sync pane: unlocks this device, polls pending join requests
/// while the pane is open, and approves/denies them. Presentation stays in the view.
@MainActor
final class DevicesSettingViewModel: ObservableObject {
    enum UnlockState: Equatable { case loading, unlocked, needsJoin, notSignedIn, failed(String) }

    @Published private(set) var unlockState: UnlockState = .loading
    @Published private(set) var pending: [PendingApproval] = []
    @Published private(set) var actionError: String?
    /// The pending-approval list failed to load; cleared by the next successful load.
    @Published private(set) var pendingLoadError: String?
    @Published private(set) var devices: [AccountDeviceDTO] = []
    @Published private(set) var devicesLoadError: String?
    /// Whether `devices` is the account's device list as the server last answered it. False
    /// until the first list lands and after a failed load: the Removal card offers no action
    /// while it is false, because an empty or stale list would offer "Remove this Mac from
    /// sync" on the account's only Mac.
    @Published private(set) var devicesKnown = false
    @Published private(set) var busyRequestIDs: Set<String> = []
    @Published private(set) var contextSnapshots: [String: SyncContextSnapshot] = [:]
    @Published private(set) var requiredIDs: Set<String> = []
    @Published private(set) var paired = false
    @Published private(set) var requiresReconfiguration = false
    @Published var reconfigurationError: String?
    @Published var isReconfiguring = false
    var reconfigurationRequired: () -> Bool = { false }
    /// This Mac's journaled request to start sync over (docs/sync.md, "Starting over from a Mac
    /// that is not set up for sync"), read from account defaults on every load: no network call.
    var resetRequestJournal: () -> SyncResetRequestJournal? = { nil }
    /// Withdraws that request and drops the journal; throws (journal kept) on a transport failure.
    /// Answers the row status instead when another Mac had already answered the request.
    var cancelResetRequestAction: () async throws -> SyncResetRequestRowStatus? = { nil }
    /// Shown as the **Start over pending** row while the journal holds an operation, and as
    /// **Ready to start over** once its date has passed.
    @Published private(set) var startOverPending: StartOverPending?
    struct StartOverPending: Equatable {
        let operationId: UUID
        /// Nil until the server has confirmed the request.
        let executeAfter: Date?
        /// The waiting period is over (`now >= execute_after`, the rule the waiting page
        /// executes by): the row offers **Continue**, which opens setup on the waiting page.
        /// Nothing runs until the user clicks it.
        let isReady: Bool

        /// The row for `journal` at `now`; nil when nothing is journaled.
        init?(journal: SyncResetRequestJournal?, now: Date) {
            guard let journal else { return nil }
            operationId = journal.operationId
            executeAfter = journal.executeAfter
            isReady = journal.executeAfter.map { now >= $0 } ?? false
        }
    }
    /// Whether the pane shows the ordinary **Set up sync on this device** card while this Mac
    /// is not set up (ruled 2026-12-06: never a second setup entry beside a request row that is
    /// itself the way forward). A pending reconfiguration wins: its card is the only way
    /// forward. Hidden while the start-over row shows a request with a date, pending or ready
    /// (it shows the date, the code and **Cancel request**, which brings the card back), and
    /// while it shows an approved request (**Continue setup** is the entry). Shown for a request
    /// the server ended otherwise (declined, refused, expired: setup is the next step), and for
    /// a journal without a date yet (the `PUT`'s answer never arrived): only the setup window
    /// can finish or repair that request.
    var showsOrdinarySetupEntry: Bool {
        guard !requiresReconfiguration else { return false }
        if let outcome = startOverOutcome { return outcome.kind != .approved }
        guard let pending = startOverPending else { return true }
        return pending.executeAfter == nil
    }
    /// The row offers **Continue**: the journal's date has passed and the pane's status read
    /// did not find the request already ended on the server.
    var startOverReadyShown: Bool { startOverPending?.isReady == true && startOverOutcome == nil }
    /// Where the server says the journaled request stands, from the pane's one status read per
    /// load (docs/sync.md, "Starting over from a Mac that is not set up for sync", Settings →
    /// Sync). Nil while it is pending or unknown (not read yet, or the read failed): the row then
    /// follows the journal. Set only for the operation the journal still holds.
    @Published private(set) var startOverOutcome: StartOverOutcome?
    struct StartOverOutcome: Equatable {
        enum Kind: Equatable { case approved, declined, blocked, expired }
        let operationId: UUID
        let kind: Kind
    }
    /// `SyncKeyController.readResetRequestStatus(isCurrent:)`: one `GET` in the exchange turn.
    var readResetRequestStatus: @MainActor (_ isCurrent: @escaping @MainActor () -> Bool) async -> SyncResetRequestRowStatus? = { _ in nil }
    /// `SyncKeyController.startOverVerificationCode()`: the code of this Mac's own journaled
    /// request, shown on the pending and ready row. Read with the journal on every load.
    var startOverVerificationCode: () -> String? = { nil }
    @Published private(set) var startOverCode: String?
    /// `SyncKeyController.dismissResetRequest(operation:)`.
    var dismissResetRequestAction: @MainActor (UUID) async -> Void = { _ in }
    /// The status read of the current load, kept so tests can wait for it.
    private(set) var startOverStatusRead: Task<Void, Never>?
    /// The clock the row is evaluated against.
    var now: () -> Date = { Date() }
    /// Flips the row to ready at `execute_after` while the pane is shown. A wall-clock
    /// deadline, so a Mac that slept through the date flips on wake. A timer source with
    /// an explicit leeway, not `asyncAfter`: that one lets the system defer the block by a
    /// tenth of the delay, up to a minute, and the row would keep a date that has passed.
    private var startOverReadyTimer: DispatchSourceTimer?
    private static let startOverReadyLeeway: DispatchTimeInterval = .seconds(1)
    @Published private(set) var isCancellingStartOver = false
    @Published private(set) var startOverError: String?
    /// Another Mac's pending request to start sync over (docs/sync.md, "Answering a request to
    /// start over on a Mac that is set up for sync"), shown as the banner above the device list
    /// until it resolves. Read with the device list on every load and poll.
    @Published private(set) var resetApprovalRequest: PendingResetRequestDTO?
    @Published private(set) var isAnsweringResetRequest = false
    /// Whether the banner offers **Approve**: false after the request's date (the center's
    /// `canApprove`); **Decline** stays (review finding 4).
    @Published private(set) var resetApprovalCanApprove = true
    var canApproveResetRequest: (PendingResetRequestDTO) -> Bool = { _ in true }
    /// `SyncResetApprovalCenter.check(.settings)` on the shared controller; nil when none.
    var checkResetRequest: () async -> PendingResetRequestDTO? = { nil }
    /// `SyncResetApprovalCenter.answer(_:to:)`, which also shows the outcome.
    var answerResetRequest: (SyncResetPromptChoice, PendingResetRequestDTO) async -> Void = { _, _ in }
    private var resetApprovalGeneration: UInt64 = 0
    private var loadGeneration: UInt64 = 0
    private var deviceGeneration: UInt64 = 0
    private var pendingGeneration: UInt64 = 0
    private var refreshInFlight = false
    /// A refresh asked for while one was running: the running one makes one more pass, so a
    /// reload (the pane reappearing, a poll) is never dropped.
    private var refreshAgain = false
    /// The banner's read of the shared approval center, which `refresh()` does not hold its
    /// in-flight flag for: the center's single-flight check may be shared with other triggers.
    private var resetApprovalReadInFlight = false
    /// Join rows of requests to start sync over that resolved while the pane showed them
    /// (answered here or in the alert, withdrawn, expired). Hidden at once and kept out of the
    /// pending list until a load no longer returns them: between the answer and the next load the
    /// row would otherwise turn into an ordinary join with a code and **Approve**.
    private var resolvedResetJoinIDs: Set<String> = []
    /// Finishes a successful pane unlock on the shared controller before requesting sync.
    var resolveMappingsAfterUnlock: () async -> Void = {}
    var syncReport: (_ requestSync: Bool) async -> SyncHelper.Report? = { _ in nil }
    /// Sync now: records an explicit request with the helper and returns its report.
    var syncNowReport: () async -> SyncHelper.Report? = { nil }
    @Published private(set) var summary = SyncStatusSummary(phase: .notStarted, lastSuccess: nil)
    @Published private(set) var requestState: SyncRequestState = .idle
    @Published private(set) var nativeDetail: SyncNativeDetail?
    /// The helper report's pause fields as last read; `statusPresentation` lays them over the
    /// summary on every read (docs/sync.md, "Sync status contract"), and nothing else interprets them.
    @Published private(set) var profileMappingPause: SyncProfileMappingPauseStatus = .none
    @Published private(set) var syncNowCancelledByPause = false
    @Published private(set) var profileListNotEnumeratedSince: Date?
    /// The pin scope follower's failures as last read (B-3 stage 1, design 3.2); shown as a
    /// problem line under the status, beside the pause fields above.
    @Published private(set) var pinScopeMigrationFailure: SyncPinScopeMigrationFailure?
    /// When the report was last read; the unread Profile list's age is measured against it.
    @Published private(set) var statusReadAt = Date()
    /// Bumped when a shown pause ends, so the view announces that sync resumed.
    @Published private(set) var pauseEndedSerial: UInt64 = 0
    /// The pause card's Retry: `PhiChromiumCoordinator.retryProfileMappingRepair()`.
    var retryProfileMappingRepair: () -> Void = {}
    /// From a Sync now tap until the helper answers, so the control never looks idle in between.
    @Published private(set) var isSubmittingSyncNow = false
    /// Set when a Sync now request the helper accepted or queued has ended, or when the helper
    /// refused it; the view announces it and shows a failure under the status row until the
    /// next tap clears it. `serial` makes repeated outcomes distinct.
    @Published private(set) var syncNowOutcome: SyncNowOutcome?
    struct SyncNowOutcome: Equatable {
        enum Result: Equatable {
            /// A common success newer than at the tap.
            case finished
            /// Ended without that success; the native last problem, if one was recorded after the tap.
            case failed(SyncProblemCategory?)
            case rejected
        }
        let serial: UInt64
        let result: Result
    }
    private var awaitingSyncNow = false
    /// The common success time when the tap was made; only a newer one means the sync finished.
    private var syncNowBaseline: Date?
    /// Only a problem recorded at or after the tap describes this request.
    private var syncNowTappedAt = Date.distantPast
    private var syncNowSerial: UInt64 = 0
    var pairingComplete: () -> Bool = { ProfilePairingGate.shared.isPaired }
    var isCurrentAccount: () -> Bool = { true }
    /// The signed-in account's id. A reload that fails keeps the pane loaded only for the
    /// account it was unlocked for.
    var accountID: () -> String? = { nil }
    /// The account the pane last showed `.unlocked` for; nil when it has not (a nil id is
    /// `.some(nil)`).
    private var unlockedAccountID: String??
    /// Starts watching the network path for a pane whose first load failed and returns the
    /// action that stops it. `onUpdate` gets whether the path is satisfied, at once and on
    /// every change.
    var observeNetworkPath: (_ onUpdate: @escaping @MainActor (Bool) -> Void) -> (() -> Void) = { _ in {} }
    /// How long the connection must be back before the failed pane reloads, so a flapping
    /// path reloads once.
    var connectivityReloadDelay: UInt64 = 1_000_000_000
    private var stopObservingNetworkPath: (() -> Void)?
    private var sawUnsatisfiedPath = false
    private(set) var connectivityReload: Task<Void, Never>?
    /// Whether an account is signed in. The key API refuses to send a request
    /// without a token and reports that as a transport failure, so a signed-out
    /// pane has to be recognised here or it would show a connection error.
    var isSignedIn: () -> Bool = { true }
    var profileNames: () -> [String: String] = { [:] }
    func contextTitle(_ id: String) -> String {
        if id == "phi" { return NSLocalizedString("sync.status.phiData", value: "Phi data", comment: "Native sync context display name") }
        return profileNames()[id] ?? NSLocalizedString("sync.status.profile", value: "Profile", comment: "Unknown profile display name")
    }
    var currentDeviceID: String? { try? manager.deviceKeyProviderForTesting.deviceKeyId() }
    static let requestFailed = NSLocalizedString("sync.settings.requestFailed", value: "Couldn’t load sync information. Check your connection and retry.", comment: "Sync settings request failed")

    func refreshStatus(requestSync: Bool = false) async {
        guard isCurrentAccount() else { return }
        let generation = loadGeneration
        requiresReconfiguration = reconfigurationRequired()
        paired = pairingComplete()
        guard paired else { clearStatus(); return }
        let report = await syncReport(requestSync)
        guard generation == loadGeneration, isCurrentAccount() else { return }
        paired = pairingComplete()
        guard paired else { clearStatus(); return }
        apply(report)
    }

    /// Sync now. Calls the helper directly instead of `refresh`, whose in-flight guard would
    /// drop a tap made during the 3 s poll.
    func syncNow() async {
        guard isUnlocked, !isSubmittingSyncNow, isCurrentAccount() else { return }
        let generation = loadGeneration
        syncNowBaseline = summary.lastSuccess
        syncNowTappedAt = Date()
        syncNowOutcome = nil // The previous outcome no longer describes the pane.
        isSubmittingSyncNow = true
        defer { isSubmittingSyncNow = false }
        let report = await syncNowReport()
        guard generation == loadGeneration, isCurrentAccount() else { return }
        paired = pairingComplete()
        guard paired else { clearStatus(); return }
        apply(report)
        switch requestState {
        case .queued, .inFlight: awaitingSyncNow = true
        case .rejected: finishSyncNow(.rejected)
        case .idle: break // Nothing was recorded (helper stopped or ineligible).
        }
    }

    /// What the status row shows: the summary with the Profile mapping pause and the unread
    /// Profile list laid over it. Computed from the last report on every read, never stored.
    var statusPresentation: SyncStatusPresentation {
        SyncStatusPresentation.present(summary: summary.phase, request: requestState,
            profileMappingPause: profileMappingPause, syncNowCancelledByPause: syncNowCancelledByPause,
            profileListNotEnumeratedSince: profileListNotEnumeratedSince,
            resetRequired: resetRequired,
            profileNames: profileNames, now: statusReadAt)
    }

    /// A reset or reconfiguration wins over the pause: Retry cannot fix it.
    private var resetRequired: Bool {
        requiresReconfiguration || nativeDetail?.lastProblem?.category == .resetRequired
    }

    /// The Sync now control: the helper's request state, the pane's own unlock and pairing
    /// checks, and progress while a tap is being submitted. Hidden while the pause shows Retry.
    var syncNowButton: SyncNowButtonState {
        guard isUnlocked, paired else {
            return SyncNowButtonState(isVisible: false, isEnabled: false, showsProgress: false, hint: .none)
        }
        let state = statusPresentation.syncNow
        guard isSubmittingSyncNow else { return state }
        return SyncNowButtonState(isVisible: state.isVisible, isEnabled: false, showsProgress: true, hint: .none)
    }

    private func apply(_ report: SyncHelper.Report?) {
        let wasPaused = statusPresentation.pause != nil
        contextSnapshots = report?.snapshots ?? [:]
        requiredIDs = report?.requiredIDs ?? []
        summary = report?.summary ?? SyncStatusSummary(phase: .checking, lastSuccess: nil)
        requestState = report?.request ?? .idle
        nativeDetail = report?.snapshots["phi"]?.detail
        profileMappingPause = report?.profileMappingPause ?? .none
        syncNowCancelledByPause = report?.syncNowCancelledByPause ?? false
        profileListNotEnumeratedSince = report?.profileListNotEnumeratedSince
        pinScopeMigrationFailure = report?.pinScopeMigrationFailure
        statusReadAt = Date()
        // The pause ended in the report; one that gives way to a reset or Not started has not resumed sync.
        if report != nil, profileMappingPause == .none,
           SyncStatusPresentation.announcesResume(wasPaused: wasPaused, now: statusPresentation,
                                                  resetRequired: resetRequired) { pauseEndedSerial &+= 1 }
        guard awaitingSyncNow else { return }
        // A dropped request (no helper, ineligible, sync not started) ends without a word.
        guard report != nil, summary.phase != .notStarted else { awaitingSyncNow = false; return }
        // A request the pause cancelled returns the control to idle and is not announced.
        guard statusPresentation.announcesSyncNowOutcome else { awaitingSyncNow = false; return }
        switch requestState {
        case .queued, .inFlight: break
        case .rejected: finishSyncNow(.rejected)
        case .idle:
            // The helper moves `lastSuccess` only on a coordinated success, so a newer one is enough
            // even if a later local edit has already started another round.
            let succeeded = summary.lastSuccess.map { success in syncNowBaseline.map { success > $0 } ?? true } == true
            let problem = nativeDetail?.lastProblem.flatMap { $0.at >= syncNowTappedAt ? $0.category : nil }
            finishSyncNow(succeeded ? .finished : .failed(problem))
        }
    }

    private func finishSyncNow(_ result: SyncNowOutcome.Result) {
        awaitingSyncNow = false
        syncNowSerial &+= 1
        syncNowOutcome = SyncNowOutcome(serial: syncNowSerial, result: result)
    }

    private func clearStatus() {
        contextSnapshots = [:]; requiredIDs = []
        summary = SyncStatusSummary(phase: .notStarted, lastSuccess: nil)
        requestState = .idle
        nativeDetail = nil
        profileMappingPause = .none
        syncNowCancelledByPause = false
        profileListNotEnumeratedSince = nil
        pinScopeMigrationFailure = nil
        awaitingSyncNow = false
    }

    func refreshDevices() async {
        deviceGeneration &+= 1
        let generation = deviceGeneration
        do {
            let rows = try await approvals.listDevices()
            guard generation == deviceGeneration, isCurrentAccount() else {
                AppLogInfo("[phi-sync] settings device list discarded (superseded load)")
                return
            }
            devices = rows.filter { $0.status == "active" && $0.revokedAt == nil }
            devicesLoadError = nil
            devicesKnown = true
            SyncLaunchAnalytics.recordActiveDeviceCount(SyncLaunchAnalytics.activeDeviceCount(rows))
        } catch {
            guard generation == deviceGeneration, isCurrentAccount() else { return }
            devices = []
            devicesLoadError = Self.requestFailed
            devicesKnown = false
        }
    }

    /// One pass over status, pending approvals and devices, plus the banner's read. A call that
    /// arrives while a pass is running is not dropped: the running pass goes round once more,
    /// with the generation of that later load. The banner's read goes through the approval
    /// center's shared single-flight check, so it runs beside the pass and does not hold
    /// `refreshInFlight`: a slow check must not keep later passes (and the device list) out.
    private func refresh(requestSync: Bool = false) async {
        guard isCurrentAccount() else { return }
        let resetRead = startResetApprovalRead()
        if refreshInFlight {
            refreshAgain = true
        } else {
            refreshInFlight = true
            repeat {
                refreshAgain = false
                async let pendingLoad: Void = refreshPending()
                async let deviceLoad: Void = refreshDevices()
                await refreshStatus(requestSync: requestSync)
                await pendingLoad
                await deviceLoad
            } while refreshAgain && isCurrentAccount()
            refreshInFlight = false
        }
        await resetRead?.value
    }

    /// Starts the banner's read unless one is running; returns it so a load can wait for it.
    private func startResetApprovalRead() -> Task<Void, Never>? {
        guard !resetApprovalReadInFlight else { return nil }
        resetApprovalReadInFlight = true
        let read = Task { @MainActor [weak self] in
            await self?.refreshResetApproval()
            self?.resetApprovalReadInFlight = false
            self?.resetApprovalRead = nil
        }
        resetApprovalRead = read
        return read
    }
    /// The running read of the start-over request, which `refreshPending` waits for.
    private var resetApprovalRead: Task<Void, Never>?

    /// The banner's request: whatever the shared controller's check answers (a failed read keeps
    /// the last known request there).
    func refreshResetApproval() async {
        resetApprovalGeneration &+= 1
        let generation = resetApprovalGeneration
        let request = await checkResetRequest()
        guard generation == resetApprovalGeneration, isCurrentAccount() else { return }
        if let shown = resetApprovalRequest, shown.joinRequestId != request?.joinRequestId {
            resolvedResetJoinIDs.insert(shown.joinRequestId)
            pending.removeAll { $0.id == shown.joinRequestId }
        }
        resetApprovalRequest = request
        resetApprovalCanApprove = request.map(canApproveResetRequest) ?? true
    }

    /// The banner's **Approve** (`.approve`) and **Decline** (`.decline`). The outcome is shown by
    /// the center's presenter, as after the alert; the pane then reloads what the answer changed.
    func answerResetApproval(_ choice: SyncResetPromptChoice) async {
        guard let request = resetApprovalRequest, !isAnsweringResetRequest, isCurrentAccount(),
              choice != .approve || resetApprovalCanApprove else { return }
        isAnsweringResetRequest = true
        defer { isAnsweringResetRequest = false }
        await answerResetRequest(choice, request)
        guard isCurrentAccount() else { return }
        await refreshResetApproval()
        await refreshPending()
        await refreshDevices()
    }

    private let manager: AccountKeyManager
    private let approvals: DeviceApprovalService
    private var pollTimer: Timer?

    /// The ordinary **Approve** of a waiting-list row. Wired to
    /// `SyncResetApprovalCenter.approveJoin`, which sends a start-over request's join row through
    /// the code step; the default (no controller) is the service's classifying approval, which
    /// refuses such a row.
    var approveJoinAction: (PendingApproval) async throws -> Void
    /// The ordinary **Deny**, its twin: wired to `SyncResetApprovalCenter.denyJoin`; the default is
    /// the service's classifying denial, which refuses a start-over request's row.
    var denyJoinAction: (PendingApproval) async throws -> Void

    init(manager: AccountKeyManager, approvals: DeviceApprovalService) {
        self.manager = manager
        self.approvals = approvals
        approveJoinAction = { [approvals] in try await approvals.approve($0) }
        denyJoinAction = { [approvals] in try await approvals.deny($0) }
    }

    deinit {
        stopObservingNetworkPath?()
        connectivityReload?.cancel()
    }

    var isUnlocked: Bool { unlockState == .unlocked }

    /// Reads the journal (every pane load, and after Cancel request) and, while the date is
    /// still ahead, arms one timer for it. The pane's loads run while it is shown and
    /// `stopPolling()` cancels the timer when it disappears.
    private func refreshStartOverPending() {
        cancelStartOverReadyTimer()
        let current = now()
        let journal = resetRequestJournal()
        let pending = StartOverPending(journal: journal, now: current)
        // Read only when the journaled request changes (it reads the device key).
        if journal?.operationId != startOverPending?.operationId || (journal != nil && startOverCode == nil) {
            startOverCode = journal == nil ? nil : startOverVerificationCode()
        }
        startOverPending = pending
        // An outcome describes one operation; another journal (or none) drops it.
        if let outcome = startOverOutcome, journal?.operationId != outcome.operationId { startOverOutcome = nil }
        guard let pending, !pending.isReady, let executeAfter = pending.executeAfter else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(wallDeadline: .now() + max(0, executeAfter.timeIntervalSince(current)),
                       leeway: Self.startOverReadyLeeway)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.refreshStartOverPending() }
        }
        startOverReadyTimer = timer
        timer.resume()
    }

    private func cancelStartOverReadyTimer() {
        startOverReadyTimer?.cancel()
        startOverReadyTimer = nil
    }

    /// Asks the server once, per pane load, where the journaled request stands. Only while the
    /// journal holds one; the answer counts only for the load that asked (a pane that closed or
    /// reloaded meanwhile gets nothing). A failed read leaves the row as the journal says.
    private func readStartOverStatus(generation: UInt64) {
        startOverStatusRead?.cancel()
        startOverStatusRead = nil
        guard startOverPending != nil else { return }
        startOverStatusRead = Task { [weak self] in
            guard let self else { return }
            let isCurrent: @MainActor () -> Bool = { [weak self] in
                guard let self else { return false }
                return generation == self.loadGeneration && self.isCurrentAccount()
            }
            let status = await self.readResetRequestStatus(isCurrent)
            guard isCurrent(), let status else { return }
            self.applyStartOverStatus(status)
            self.refreshStartOverPending()
        }
    }

    /// The row for a status the server answered (the pane's read, or a cancel that found the
    /// request already answered).
    private func applyStartOverStatus(_ status: SyncResetRequestRowStatus) {
        switch status.outcome {
        case .pending: startOverOutcome = nil
        case .approved: startOverOutcome = StartOverOutcome(operationId: status.operationId, kind: .approved)
        case .denied: startOverOutcome = StartOverOutcome(operationId: status.operationId, kind: .declined)
        case .blocked: startOverOutcome = StartOverOutcome(operationId: status.operationId, kind: .blocked)
        case .expired: startOverOutcome = StartOverOutcome(operationId: status.operationId, kind: .expired)
        case .cleared: startOverOutcome = nil
        }
    }

    /// The ended request's **Dismiss**: drops the journal for that operation only.
    func dismissStartOverOutcome() async {
        guard let outcome = startOverOutcome, outcome.kind != .approved else { return }
        await dismissResetRequestAction(outcome.operationId)
        startOverOutcome = nil
        refreshStartOverPending()
    }

    /// The **Start over pending** row's **Cancel request**.
    func cancelStartOver() async {
        // An ended request offers no Cancel request: a cancel answered `not_pending` would drop
        // an approved request's journal before setup finished the join.
        guard startOverPending != nil, startOverOutcome == nil, !isCancellingStartOver else { return }
        isCancellingStartOver = true
        defer { isCancellingStartOver = false }
        startOverError = nil
        do {
            if let ended = try await cancelResetRequestAction() { applyStartOverStatus(ended) }
        } catch {
            AppLogWarn("[phi-sync] start over cancel from Settings failed: \(PhiSyncLog.describe(error))")
            startOverError = ResetRequestStrings.cancelFailed
        }
        refreshStartOverPending()
    }

    func loadAll() async {
        loadGeneration &+= 1
        let generation = loadGeneration
        guard isSignedIn() else {
            stopObservingConnectivity()
            doStopPolling()
            cancelStartOverReadyTimer()
            unlockedAccountID = nil
            actionError = nil
            pendingLoadError = nil
            requiresReconfiguration = false
            unlockState = .notSignedIn
            return
        }
        let account = accountID()
        refreshStartOverPending()
        readStartOverStatus(generation: generation)
        // A pane already loaded for this account keeps its content while it reloads, unless the
        // key was discarded since (this device left the account).
        let wasUnlocked = unlockState == .unlocked && unlockedAccountID == .some(account)
            && manager.currentARK != nil
        if !wasUnlocked { unlockState = .loading }
        requiresReconfiguration = reconfigurationRequired()
        let result: UnlockResult
        do {
            result = try await manager.unlockAtStartup()
        } catch {
            guard generation == loadGeneration, isCurrentAccount() else { return }
            // A failed reload (usually offline) does not undo this device's unlock: the status
            // row keeps reporting the helper's state. Only a first load shows the failure card.
            if wasUnlocked {
                await showUnlocked(generation: generation)
                return
            }
            unlockedAccountID = nil
            unlockState = .failed(Self.requestFailed)
            observeConnectivity()
            return
        }
        guard generation == loadGeneration, isCurrentAccount() else { return }
        stopObservingConnectivity()
        switch result {
        case .unlocked:
            // A load that started locked (Retry, connectivity recovery, a launch whose
            // silent unlock failed) must publish the Profile keys now rather than wait for
            // the launch-time unlock retry. An ordinary reload of an unlocked pane resolves
            // nothing: the controller already holds the keys, and a mapping pass per pane
            // open would cost a network round trip before the status shows.
            if !wasUnlocked { await resolveMappingsAfterUnlock() }
            guard generation == loadGeneration, isCurrentAccount() else { return }
            unlockedAccountID = account
            await showUnlocked(generation: generation)
        case .needsJoin:    unlockedAccountID = nil; unlockState = .needsJoin
        case .notSignedIn:  unlockedAccountID = nil; unlockState = .notSignedIn
        }
    }

    /// Opening or reloading the pane only observes (owner ruling 2026-10-12): a round per
    /// pane open flipped Up to date to Checking → Syncing every time the pane was shown.
    /// Sync now is the user's request; the helper's own stale-evidence rule still requests a
    /// round when the last success is old.
    private func showUnlocked(generation: UInt64) async {
        unlockState = .unlocked
        await refresh(requestSync: false)
        guard generation == loadGeneration, isCurrentAccount() else { return }
        startPolling()
    }

    /// While the first load has failed, reloads once after the connection comes back. A
    /// failure while the path was already satisfied waits for Retry, so it cannot loop.
    private func observeConnectivity() {
        stopObservingConnectivity()
        sawUnsatisfiedPath = false
        stopObservingNetworkPath = observeNetworkPath { [weak self] satisfied in
            self?.networkPathChanged(satisfied: satisfied)
        }
    }

    private func networkPathChanged(satisfied: Bool) {
        guard case .failed = unlockState else { return }
        connectivityReload?.cancel()
        connectivityReload = nil
        guard satisfied else { sawUnsatisfiedPath = true; return }
        guard sawUnsatisfiedPath else { return }
        sawUnsatisfiedPath = false
        let delay = connectivityReloadDelay
        connectivityReload = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, let self, case .failed = self.unlockState else { return }
            // Cleared first: the reload stops observing, which must not cancel this task.
            self.connectivityReload = nil
            await self.loadAll()
        }
    }

    private func stopObservingConnectivity() {
        stopObservingNetworkPath?()
        stopObservingNetworkPath = nil
        connectivityReload?.cancel()
        connectivityReload = nil
    }

    func refreshPending() async {
        pendingGeneration &+= 1
        let generation = pendingGeneration
        do {
            let rows = try await approvals.listPendingApprovals()
            guard generation == pendingGeneration, isCurrentAccount() else { return }
            pendingLoadError = nil
            // The rows are published only after the running read of the start-over request has
            // settled, so a request's join row is not first shown as an ordinary one. The pass
            // does not wait for it: a slow read must not hold back the device list or later
            // passes. (The click path classifies the row again in any case: `approveJoinAction`.)
            guard let read = resetApprovalRead else { publishPending(rows); return }
            Task { @MainActor [weak self] in
                await read.value
                guard let self, generation == self.pendingGeneration, self.isCurrentAccount() else { return }
                self.publishPending(rows)
            }
        } catch {
            guard generation == pendingGeneration, isCurrentAccount() else { return }
            pendingLoadError = Self.requestFailed
        }
    }

    private func publishPending(_ rows: [PendingApproval]) {
        resolvedResetJoinIDs.formIntersection(rows.map(\.id))
        pending = rows.filter { !resolvedResetJoinIDs.contains($0.id) }
    }

    func approve(_ item: PendingApproval) async {
        guard !busyRequestIDs.contains(item.id), isCurrentAccount() else { return }
        busyRequestIDs.insert(item.id)
        defer { busyRequestIDs.remove(item.id) }
        actionError = nil
        do {
            try await approveJoinAction(item)
            await refreshPending()
            await refreshDevices()
            await refreshResetApproval()
        } catch DeviceApprovalError.notUnlocked {
            actionError = NSLocalizedString("sync.devices.error.locked",
                value: "This device isn’t unlocked yet.",
                comment: "Devices settings - error shown when approving a device before this device is unlocked")
        } catch let e as JoinRequestError where e == .notPending {
            actionError = NSLocalizedString("sync.devices.error.requestExpired",
                value: "That request already expired.",
                comment: "Devices settings - error shown when approving a request that already expired")
            await refreshPending()
        } catch {
            actionError = Self.requestFailed
        }
    }

    func deny(_ item: PendingApproval) async {
        guard !busyRequestIDs.contains(item.id), isCurrentAccount() else { return }
        busyRequestIDs.insert(item.id)
        defer { busyRequestIDs.remove(item.id) }
        actionError = nil
        do {
            try await denyJoinAction(item)
            await refreshPending()
            await refreshResetApproval()
        } catch { actionError = Self.requestFailed }
    }

    func stopPolling() async {
        loadGeneration &+= 1
        deviceGeneration &+= 1
        pendingGeneration &+= 1
        resetApprovalGeneration &+= 1
        refreshAgain = false
        awaitingSyncNow = false
        stopObservingConnectivity()
        doStopPolling()
        cancelStartOverReadyTimer()
    }

    private func startPolling() {
        doStopPolling()
        let timer = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func doStopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }
}
