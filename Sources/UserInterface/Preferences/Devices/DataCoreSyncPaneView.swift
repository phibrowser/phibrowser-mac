// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import PhiDataCore
import SwiftUI

/// Settings → Sync on the data core's integration branch (docs/phi-data-core.md,
/// "The sync status"): the core's sync state of the signed-in account's mount,
/// the first-time setup of an account that holds no keys (step A3) and Sync
/// now (step A4). The legacy pane (`DevicesSettingView`) and the legacy key
/// layer behind it are not used on this branch. What the core does not report
/// yet (the time of the last success, a round in progress, problems, counts,
/// the devices of the account) is not shown.
@MainActor
final class DataCoreSyncPaneModel: ObservableObject {
    enum Account: Equatable {
        /// This build has no sign-in (the open-source build).
        case unsupported
        case signedOut
        case signedIn
    }

    @Published private(set) var account: Account = .signedOut
    @Published private(set) var state: DataCoreSyncState = .notStarted
    /// The core's report of the mount's sync (step A7a); nil before its
    /// first report.
    @Published private(set) var report: Phi_Host_V1_SyncReport?
    /// What the store holds (step M8), as one line; nil when nothing is held.
    @Published private(set) var heldLine: String?
    private var reportObservation: DataCoreSyncStatusObservation?
    /// Why the account's store is not in use (`AccountDataCore.storeProblem`);
    /// nil while it is mounted or mounting.
    @Published private(set) var storeProblem: DataCoreStoreProblem?
    private var storeObservation: DataCoreSyncStatusObservation?

    /// The pane's work with the key service, one work at a time: the device
    /// list, the waiting requests, the decisions and the cleanups.
    private let work = DataCoreDevicePaneWork()

    /// The account's devices (step A7b, ABI 1.42).
    var devices: DataCoreDeviceListing { work.devices }

    /// The requests of other devices that wait for this Mac's approval (ABI
    /// 1.60), read every 3 seconds while the pane is open and this Mac's sync
    /// is ready, as the legacy pane polls.
    var requests: [Phi_Host_V1_PendingJoinRequest] { work.requests }
    @Published private(set) var busyRequests: Set<String> = []
    @Published private(set) var requestMessage: String?
    private var requestPoll: Task<Void, Never>?

    /// Another device's request to start sync over (core ABI 1.61), read
    /// with the requests to join; only in builds that offer starting over
    /// (`DataCoreSyncBackend.offersStartOver`).
    var startOverRequest: Phi_Host_V1_StartOverRequest? { work.startOver }
    /// The code step after Approve: the request whose code the user
    /// compares with the one the asking device shows.
    @Published var comparingStartOver: Phi_Host_V1_StartOverRequest?
    /// What the last answer to a request to start over says, while its
    /// message shows.
    @Published var startOverAnswer: DataCoreStartOverAnswer?
    @Published private(set) var answeringStartOver = false
    /// The core's notices about requests to start sync over
    /// (`AccountDataCore.startOverNotices`): the pane reads again at once,
    /// beside its 3-second poll.
    private var noticeObservation: AnyCancellable?

    /// The account's devices when the list was read, else nil.
    var listedDevices: [Phi_Host_V1_AccountDevice]? {
        if case .listed(let list) = devices { return list }
        return nil
    }
    /// The cleanup that waits for the user's confirmation.
    @Published var confirming: Phi_Host_V1_SyncCleanupMode?
    @Published private(set) var cleanupRunning = false
    @Published private(set) var cleanupMessage: String?
    /// A cleanup of this store answered `pending`: only its retry is offered.
    @Published private(set) var cleanupPending = false
    /// The setup that the pane shows in a sheet, while it shows it.
    @Published var setup: DataCoreSetupFlow?
    private var observation: DataCoreSyncStatusObservation?
    private var accountObserver: NSObjectProtocol?
    private var boundCore: AccountDataCore?

    init() {
        work.willChange = { [weak self] in self?.objectWillChange.send() }
    }

    /// Binds the pane to the current account's core and follows account changes.
    func start() {
        bind()
        startRequestPolling()
        guard accountObserver == nil else { return }
        accountObserver = NotificationCenter.default.addObserver(
            forName: .mainAccountChanged, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.bind() }
        }
    }

    func stop() {
        requestPoll?.cancel()
        requestPoll = nil
        observation?.cancel()
        observation = nil
        reportObservation?.cancel()
        reportObservation = nil
        storeObservation?.cancel()
        storeObservation = nil
        noticeObservation = nil
        if let accountObserver { NotificationCenter.default.removeObserver(accountObserver) }
        accountObserver = nil
    }

    /// Whether the setup can begin: an account's mount that may sync and is
    /// not syncing yet.
    var canSetUp: Bool {
        guard account == .signedIn,
              state == .notStarted || state == .needsJoin || report?.setupRequired == true else { return false }
        return boundCore?.setupWorks != nil
    }

    /// The setup row's Set up: opens the setup sheet.
    func setUp() {
        guard canSetUp, let core = boundCore, let works = core.setupWorks else { return }
        let flow = DataCoreSetupFlow(works: works, deviceName: Host.current().localizedName ?? "Mac",
                                     replace: core.replaceContext,
                                     startOver: core.startOverContext,
                                     note: { AppLogInfo($0) },
                                     onPaired: { [weak self, weak core] in
                                         core?.startSync(reason: "setup")
                                         Task { @MainActor in await self?.setupPaired() }
                                     })
        setup = flow
        Task { await flow.start() }
    }

    /// After a setup paired this Mac (findings V3 and V6 of the device run):
    /// the note of an earlier cleanup ("This Mac was removed…") no longer
    /// describes this Mac, and the account's list has this Mac in it.
    func setupPaired() async {
        cleanupMessage = nil
        await refreshDevices()
    }

    /// Closes the setup sheet. The flow, and with it a recovery code that a page
    /// still held, is dropped. The device list is read again, because a setup
    /// that paired, or one that was left half way, can have changed it.
    func closeSetup() {
        guard setup != nil else { return }
        setup = nil
        Task { await refreshDevices() }
    }

    private func startRequestPolling() {
        guard requestPoll == nil else { return }
        requestPoll = Task { [weak self] in
            while !Task.isCancelled {
                await self?.pollOnce()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    /// One tick of the poll: a list read that met other work again, then the
    /// waiting requests. Nothing while the setup sheet shows, whose steps
    /// would meet the pane's reads.
    private func pollOnce() async {
        guard setup == nil else { return }
        await work.poll(boundCore, mayApprove: state == .ready)
    }

    /// The core's notice about a request to start sync over: the setup's
    /// waiting or ready page reads its own request again; without the setup
    /// sheet the requests of other devices are read again.
    private func startOverNoticed() {
        if let setup {
            Task { await setup.startOverNoticed() }
        } else {
            Task { await refreshRequests() }
        }
    }

    /// Reads the waiting requests again; none while this Mac's sync is not
    /// ready, because only then can it approve.
    func refreshRequests() async {
        await work.refreshRequests(boundCore, mayApprove: state == .ready)
    }

    /// Approve, with the code that the row showed and the user compared.
    func approve(_ request: Phi_Host_V1_PendingJoinRequest) async {
        await decide(request) { core in
            await core.approveJoinRequest(request.requestID, code: request.verificationCode)
        }
    }

    func deny(_ request: Phi_Host_V1_PendingJoinRequest) async {
        await decide(request) { core in await core.denyJoinRequest(request.requestID) }
    }

    /// Sends a decision after the pane's work that runs (a poll), so that
    /// only a refusal of the core's own shows.
    private func decide(_ request: Phi_Host_V1_PendingJoinRequest,
                        _ decision: @escaping (AccountDataCore) async -> Phi_Host_V1_JoinRequestDecisionOutcome?) async {
        guard let core = boundCore, !busyRequests.contains(request.requestID) else { return }
        busyRequests.insert(request.requestID)
        defer { busyRequests.remove(request.requestID) }
        requestMessage = DataCoreJoinRequestText.message(await work.run { await decision(core) })
        await refreshRequests()
        await refreshDevices()
    }

    /// Approve on a request to start sync over: the code step first. Nothing
    /// is sent until the user says that the asking device shows the same
    /// code. Not offered once the request can no longer be approved.
    func approveStartOver() {
        guard let request = startOverRequest, request.approvable, !request.verificationCode.isEmpty,
              !answeringStartOver else { return }
        comparingStartOver = request
    }

    /// "Same code, let it join": the request's join request is approved with
    /// the code that the step showed; the core compares it with the request
    /// it reads again before it seals the account key. The request comes
    /// with the press: the alert clears `comparingStartOver` when one of its
    /// buttons is pressed, before the button's task runs (seen on a device
    /// on 2026-12-08: the alert closed and nothing was sent).
    func confirmStartOverCode(_ request: Phi_Host_V1_StartOverRequest) async {
        guard let core = boundCore, !answeringStartOver else { return }
        comparingStartOver = nil
        await answerStartOver { await core.approveJoinRequest(request.joinRequestID, code: request.verificationCode) }
    }

    /// Decline: the core declines the request through its own route.
    func declineStartOver() async {
        guard let request = startOverRequest, let core = boundCore, !answeringStartOver else { return }
        await answerStartOver { await core.denyJoinRequest(request.joinRequestID) }
    }

    /// Sends one answer after the pane's work that runs, shows what it means
    /// and reads the requests again. The user's press is the only sender.
    private func answerStartOver(_ decision: @escaping @MainActor () async -> Phi_Host_V1_JoinRequestDecisionOutcome?) async {
        answeringStartOver = true
        defer { answeringStartOver = false }
        let outcome = await work.run { await decision() }
        AppLogInfo("[DataCoreSync] answer to a request to start sync over: \(outcome.map { "\($0)" } ?? "not sent")")
        startOverAnswer = DataCoreStartOverAnswer.of(outcome)
        await refreshRequests()
        await refreshDevices()
    }

    /// Sync now: asks the mount for a round.
    func syncNow() { boundCore?.requestSync(.user, reason: "Sync now") }

    /// Try Again after the Keychain could not be read (core ABI 1.67): a new
    /// unlock, which reads the key anew. The core retries nothing by itself
    /// in that state.
    func retryUnlock() {
        guard state.offersUnlockRetry else { return }
        boundCore?.startSync(reason: "Try Again")
    }

    /// Whether the list of devices holds no answer of the service: it is
    /// worth reading again when the mount's sync becomes ready.
    private var devicesNeedReading: Bool {
        devices == .unavailable || work.devicesOwed
    }

    /// Reads the account's devices again (step A7b): when the pane opens,
    /// after a cleanup, when a store that was not in use is mounted, when the
    /// mount's sync becomes ready while the list holds no answer, and at the
    /// next poll after a read that met other work (`DataCoreDevicePaneWork`).
    func refreshDevices() async {
        guard let core = boundCore else { return }
        await work.refreshDevices(core)
    }

    /// Sends the confirmed cleanup, or the pending one again, after the
    /// pane's work that runs.
    func runCleanup(_ mode: Phi_Host_V1_SyncCleanupMode) async {
        guard let core = boundCore, !cleanupRunning else { return }
        confirming = nil
        cleanupRunning = true
        defer { cleanupRunning = false }
        switch await work.run({ await core.runCleanupResult(mode) }) {
        case .success(let answer): cleanupMessage = DataCoreCleanupText.message(answer)
        case .failure(let failure): cleanupMessage = DataCoreCleanupText.message(failure)
        }
        cleanupPending = (try? core.cleanupRecord.read())?.pending != nil
        await refreshDevices()
    }

    /// Try again for a pending cleanup: the same work as the record keeps.
    func retryPendingCleanup() async {
        guard let core = boundCore, let raw = (try? core.cleanupRecord.read())?.pending,
              let mode = Phi_Host_V1_SyncCleanupMode(rawValue: raw) else { return }
        await runCleanup(mode)
    }

    /// Reads what the store holds again and shows its line (step M8).
    private func refreshHeld() {
        guard let core = boundCore, report != nil else {
            heldLine = nil
            return
        }
        Task { [weak self] in
            let line = await core.refreshHeldInput()?.line
            guard let self, self.boundCore === core else { return }
            self.heldLine = line
        }
    }

    /// Asks the account's store to open again after a refused admission or a
    /// failed mount; the feed clears the line when it is mounted.
    func retryStore() {
        boundCore?.open()
    }

    /// The report's lines (step A7a), with the time as the pane shows it.
    var reportLines: DataCoreSyncReportLines? {
        guard let report, state != .notStarted else { return nil }
        return DataCoreSyncReportLines.make(report) { date in
            DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .short)
        }
    }

    private func bind() {
        observation?.cancel()
        observation = nil
        reportObservation?.cancel()
        reportObservation = nil
        storeObservation?.cancel()
        storeObservation = nil
        noticeObservation = nil
        storeProblem = nil
        report = nil
        boundCore = nil
        setup = nil
        comparingStartOver = nil
        startOverAnswer = nil
        work.reset()
        guard PhiBuildCapabilities.supportsAuthentication else {
            account = .unsupported
            state = .notStarted
            return
        }
        guard let signedIn = AccountController.shared.account else {
            account = .signedOut
            state = .notStarted
            return
        }
        account = .signedIn
        boundCore = signedIn.dataCore
        cleanupPending = (try? signedIn.dataCore.cleanupRecord.read())?.pending != nil
        Task { await refreshDevices() }
        // On the main thread already (`AccountDataCore.startOverNotices`).
        noticeObservation = signedIn.dataCore.startOverNotices.sink { [weak self] in
            MainActor.assumeIsolated { self?.startOverNoticed() }
        }
        observation = signedIn.dataCore.syncStatus.observe { [weak self] state in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let becameReady = state == .ready && self.state != .ready
                    self.state = state
                    // A list that could not be read before this Mac's sync was
                    // ready (the store was not in use, or the unlock ran) is
                    // read again.
                    if becameReady, self.devicesNeedReading { Task { await self.refreshDevices() } }
                }
            }
        }
        storeObservation = signedIn.dataCore.storeProblem.observe { [weak self] problem in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let cleared = self.storeProblem != nil && problem == nil
                    self.storeProblem = problem
                    // The list was asked for while the store was not in use.
                    if cleared { Task { await self.refreshDevices() } }
                }
            }
        }
        reportObservation = signedIn.dataCore.syncReport.observe { [weak self] report in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.report = report
                    self?.refreshHeld()
                }
            }
        }
    }
}

struct DataCoreSyncPaneView: View {
    @ObservedObject var model: DataCoreSyncPaneModel

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 24) {
                switch model.account {
                case .unsupported:
                    SettingsDetailCard {
                        row(NSLocalizedString("sync.core.unsupported", value: "Sync isn’t available in this build.",
                                              comment: "Sync settings - shown in a build without sign-in"),
                            detail: nil) { EmptyView() }
                    }
                case .signedOut:
                    SettingsDetailCard {
                        row(NSLocalizedString("sync.settings.signIn", value: "Sign in to sync across devices",
                                              comment: "Sync settings signed out explanation"),
                            detail: nil) {
                            button(NSLocalizedString("sync.settings.signInAction", value: "Sign in",
                                                     comment: "Sync settings sign in action")) {
                                LoginController.shared.showLoginWindow()
                            }
                        }
                    }
                case .signedIn:
                    if let problem = model.storeProblem {
                        SettingsDetailCard {
                            row(problem.message, detail: nil) {
                                button(NSLocalizedString("sync.core.store.retry", value: "Try Again",
                                                         comment: "Sync settings - opens the account's local data again")) {
                                    model.retryStore()
                                }
                            }
                        }
                    }
                    SettingsDetailCard {
                        row(model.state.title, detail: model.state.detail) {
                            if model.state == .ready {
                                button(NSLocalizedString("sync.status.syncNow", value: "Sync Now",
                                                         comment: "Sync settings - button that asks this Mac to sync all content now")) {
                                    model.syncNow()
                                }
                            } else if model.state.offersUnlockRetry {
                                button(NSLocalizedString("sync.core.status.tryAgain", value: "Try Again",
                                                         comment: "Sync settings - button shown when this Mac's sync key could not be read for now; starts sync on this Mac again")) {
                                    model.retryUnlock()
                                }
                            }
                        }
                    }
                    if let lines = model.reportLines {
                        SettingsDetailCard {
                            row(lines.problem ?? lines.status ?? model.state.title, detail: lines.lastSuccess) {
                                EmptyView()
                            }
                        }
                    }
                    if let held = model.heldLine {
                        SettingsDetailCard {
                            row(held, detail: nil) {
                                EmptyView()
                            }
                        }
                    }
                    DataCoreDevicesCard(model: model)
                    if !model.cleanupPending,
                       model.state == .notStarted || model.state == .needsJoin || model.report?.setupRequired == true {
                        SettingsDetailCard {
                            row(NSLocalizedString("sync.core.setUp.title", value: "Set up sync on this Mac",
                                                  comment: "Sync settings - title of the row that sets up sync on this Mac"),
                                detail: nil) {
                                button(NSLocalizedString("sync.devices.setUp", value: "Set up sync on this device",
                                                         comment: "Devices settings - button that starts sync setup on this device")) {
                                    model.setUp()
                                }
                                .disabled(!model.canSetUp)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 36)
            .padding(.horizontal, 36)
        }
        .themedBackground(PhiPreferences.fixedWindowBackground)
        .frame(width: 680, height: 561)
        .onAppear { model.start() }
        .onDisappear { model.stop() }
        .sheet(isPresented: Binding(get: { model.setup != nil }, set: { if !$0 { model.closeSetup() } })) {
            if let flow = model.setup {
                DataCoreSetupView(flow: flow, onClose: { model.closeSetup() })
            }
        }
    }

    private func button(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.bordered)
            .controlSize(.small)
    }

    private func row<Control: View>(_ title: String, detail: String?,
                                    @ViewBuilder control: () -> Control) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 13))
                    .themedForeground(.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .themedForeground(.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            control()
        }
    }
}

/// What a decision on another device's request to join says (ABI 1.60); nil
/// when it needs no words.
enum DataCoreJoinRequestText {
    static func message(_ outcome: Phi_Host_V1_JoinRequestDecisionOutcome?) -> String? {
        switch outcome {
        case .approved?, .denied?, .alreadyResolved?: nil
        // The decline of a request to start sync over (ABI 1.61): its warning
        // is the pane's alert (`DataCoreStartOverAnswer.declined`).
        case .declinedStartOver?: nil
        case .expired?:
            NSLocalizedString("sync.devices.error.requestExpired", value: "That request already expired.",
                              comment: "Devices settings - error shown when approving a request that already expired")
        case .changed?:
            NSLocalizedString("sync.core.devices.requestChanged",
                              value: "This request changed. Compare the code on the other device again.",
                              comment: "Devices settings - the request to join no longer matches the code that was shown")
        case .notReady?:
            NSLocalizedString("sync.core.devices.notReady", value: "Sync on this Mac isn’t ready yet. Try again in a moment.",
                              comment: "Devices settings - a request to join cannot be approved before this Mac's sync is ready")
        case .notEnrolled?:
            NSLocalizedString("sync.core.devices.notEnrolled", value: "This Mac can’t approve devices for this account.",
                              comment: "Devices settings - the sync service does not take this Mac as an approver")
        case .notSignedIn?:
            NSLocalizedString("sync.status.pause.failure.signInExpired", value: "Your sign-in needs to be renewed.",
                              comment: "Sync status - the sync service refused the sign-in")
        case .unavailable?, .busy?, .unspecified?, .UNRECOGNIZED(_)?, nil:
            NSLocalizedString("sync.settings.requestFailed",
                              value: "Couldn’t load sync information. Check your connection and retry.",
                              comment: "Sync settings request failed")
        }
    }
}

/// The account's devices and the three actions on this Mac (step A7b): the
/// list from the core, "This Mac" marked, and the removal of this Mac, the
/// reset of the account's sync data and the reconfiguration, each after the
/// app's own confirmation. While a cleanup is pending only its retry is
/// offered. Above them, the requests of other devices that wait for an
/// approval, with Approve and Deny (ABI 1.60). No removing of another device
/// (the coordinator's ruling R7 of 2026-12-04).
struct DataCoreDevicesCard: View {
    @ObservedObject var model: DataCoreSyncPaneModel

    var body: some View {
        SettingsDetailCard {
            VStack(alignment: .leading, spacing: 10) {
                Text(NSLocalizedString("sync.devices.title", value: "Devices", comment: "Devices settings - section title"))
                    .font(.system(size: 13, weight: .semibold))
                    .themedForeground(.textPrimary)
                    .modifier(DataCoreStartOverAlerts(model: model))
                if let request = model.startOverRequest { startOverBanner(request) }
                if !model.requests.isEmpty { requestRows }
                if let message = model.requestMessage { note(message) }
                switch model.devices {
                case .loading:
                    ProgressView().controlSize(.small)
                case .listed(let devices):
                    ForEach(Array(devices.enumerated()), id: \.offset) { _, device in
                        deviceRow(device)
                    }
                case .notSignedIn:
                    note(NSLocalizedString("sync.status.pause.failure.signInExpired", value: "Your sign-in needs to be renewed.",
                                           comment: "Sync status - the sync service refused the sign-in"))
                case .unavailable:
                    note(NSLocalizedString("sync.settings.requestFailed",
                                           value: "Couldn’t load sync information. Check your connection and retry.",
                                           comment: "Sync settings request failed"))
                }
                if let message = model.cleanupMessage { note(message) }
                HStack(spacing: 8) {
                    if model.cleanupPending {
                        action(NSLocalizedString("sync.setup.tryAgain", value: "Try again", comment: "Sync setup - retry button")) {
                            Task { await model.retryPendingCleanup() }
                        }
                    } else {
                        if DataCoreCleanupOffer.removeAndReset(state: model.state, devices: model.listedDevices) {
                            action(NSLocalizedString("sync.core.cleanup.remove.action", value: "Remove This Mac…",
                                                     comment: "Sync settings - button that removes this Mac from the account's sync")) {
                                model.confirming = .removeThisDevice
                            }
                            action(NSLocalizedString("sync.removal.resetRowAction", value: "Reset…", comment: "Sync settings - reset button")) {
                                model.confirming = .resetAccountSyncData
                            }
                        }
                        if DataCoreCleanupOffer.setUpAgain(state: model.state) {
                            action(NSLocalizedString("sync.core.cleanup.reconfigure.action", value: "Set Up Again…",
                                                     comment: "Sync settings - button that clears this Mac's sync setup")) {
                                model.confirming = .reconfigure
                            }
                        }
                    }
                    if model.cleanupRunning { ProgressView().controlSize(.small) }
                }
                .disabled(model.cleanupRunning)
            }
        }
        .alert(Self.title(model.confirming), isPresented: Binding(get: { model.confirming != nil },
                                                                   set: { if !$0 { model.confirming = nil } })) {
            Button(Self.confirmButton(model.confirming), role: .destructive) {
                if let mode = model.confirming { Task { await model.runCleanup(mode) } }
            }
            Button(NSLocalizedString("sync.core.setup.cancel", value: "Cancel", comment: "Sync setup - button that leaves the setup"),
                   role: .cancel) { model.confirming = nil }
        } message: {
            Text(Self.explanation(model.confirming))
        }
    }

    private func deviceRow(_ device: Phi_Host_V1_AccountDevice) -> some View {
        let created = DateFormatter.localizedString(from: Date(timeIntervalSince1970: TimeInterval(device.createdMs) / 1000),
                                                    dateStyle: .medium, timeStyle: .none)
        let name = device.thisDevice
            ? String(format: NSLocalizedString("sync.core.devices.thisMac", value: "%@ (This Mac)",
                                               comment: "Sync settings - this Mac's row in the device list"), device.name)
            : device.name
        var detail = "\(device.platform) · \(Self.status(device.status)) · " + String(format: NSLocalizedString(
            "sync.core.devices.added", value: "Added %@", comment: "Sync settings - when a device was added"), created)
        if device.hasRevokedMs {
            detail += " · " + String(format: NSLocalizedString("sync.core.devices.removed", value: "Removed %@",
                                                              comment: "Sync settings - when a device was removed"),
                                     DateFormatter.localizedString(from: Date(timeIntervalSince1970: TimeInterval(device.revokedMs) / 1000),
                                                                   dateStyle: .medium, timeStyle: .none))
        }
        return VStack(alignment: .leading, spacing: 2) {
            Text(name).font(.system(size: 13)).themedForeground(.textPrimary)
            Text(detail).font(.system(size: 11)).themedForeground(.textTertiary)
        }
    }

    /// The requests that wait, as the legacy pane shows them: name and
    /// platform, the expiry, the code to compare, Approve and Deny.
    private var requestRows: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(NSLocalizedString("sync.core.devices.waiting", value: "Waiting for approval",
                                   comment: "Devices settings - heading of the devices that ask to join"))
                .font(.system(size: 12, weight: .semibold))
                .themedForeground(.textPrimary)
            ForEach(model.requests, id: \.requestID) { request in
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(format: NSLocalizedString("sync.devices.pendingRequestTitle", value: "%1$@ · %2$@",
                                                          comment: "Devices settings - a device waiting to join; %1$@ is the device name, %2$@ its platform, such as macOS"),
                                request.name, request.platform))
                        .font(.system(size: 13)).themedForeground(.textPrimary)
                    // Not selectable (no `.textSelection`): the 3-second poll
                    // can remove the row mid-drag, as in the legacy pane.
                    Text(String(format: NSLocalizedString("sync.devices.expiresAt", value: "Expires: %@",
                                                          comment: "Devices settings - when a pending join request expires; %@ is the time"),
                                Date(timeIntervalSince1970: Double(request.expiresMs) / 1000)
                                    .formatted(date: .omitted, time: .shortened)))
                        .font(.system(size: 11)).themedForeground(.textTertiary)
                    Text(String(format: NSLocalizedString("sync.devices.verifyCode", value: "Verify this code matches the other device: %@",
                                                          comment: "Devices settings - asks to compare a join request's code with the other device; %@ is the code"),
                                request.verificationCode))
                        .font(.system(size: 12, design: .monospaced)).themedForeground(.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        action(NSLocalizedString("sync.devices.approve", value: "Approve",
                                                 comment: "Devices settings - button that approves a device waiting to join")) {
                            Task { await model.approve(request) }
                        }
                        action(NSLocalizedString("sync.devices.deny", value: "Deny",
                                                 comment: "Devices settings - button that denies a device waiting to join")) {
                            Task { await model.deny(request) }
                        }
                        if model.busyRequests.contains(request.requestID) { ProgressView().controlSize(.small) }
                    }
                    .disabled(model.busyRequests.contains(request.requestID))
                }
            }
            Divider()
        }
    }

    /// Another device's request to start sync over (the development line's
    /// Settings → Sync banner at `3d5863f2`): who asked, when, and from when
    /// that device can delete the account's sync data, with Approve (that
    /// device joins instead, nothing is deleted) and Decline. Once the request
    /// can no longer be approved (`approvable`: its date has come, or its key
    /// is no other device's), only Decline.
    private func startOverBanner(_ request: Phi_Host_V1_StartOverRequest) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(DataCoreStartOverText.bannerTitle)
                .font(.system(size: 12, weight: .semibold))
                .themedForeground(.textPrimary)
            Text(request.approvable
                 ? DataCoreStartOverText.bannerDetail(request)
                 : DataCoreStartOverText.bannerDetailAfterDate(request))
                .font(.system(size: 11)).themedForeground(.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                if request.approvable, !request.verificationCode.isEmpty {
                    action(DataCoreStartOverText.bannerApprove) { model.approveStartOver() }
                }
                action(DataCoreStartOverText.bannerDecline) { Task { await model.declineStartOver() } }
                if model.answeringStartOver { ProgressView().controlSize(.small) }
            }
            .disabled(model.answeringStartOver)
            Divider()
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).themedForeground(.textTertiary).fixedSize(horizontal: false, vertical: true)
    }

    private func action(_ title: String, _ perform: @escaping () -> Void) -> some View {
        Button(title, action: perform).buttonStyle(.bordered).controlSize(.small)
    }

    static func status(_ status: Phi_Host_V1_AccountDeviceStatus) -> String {
        switch status {
        case .active: NSLocalizedString("sync.core.devices.active", value: "Active", comment: "Sync settings - an active device")
        case .revoked: NSLocalizedString("sync.core.devices.revoked", value: "Removed", comment: "Sync settings - a removed device")
        default: NSLocalizedString("sync.core.devices.other", value: "Unknown", comment: "Sync settings - a device status Phi doesn't know")
        }
    }

    static func title(_ mode: Phi_Host_V1_SyncCleanupMode?) -> String {
        switch mode {
        case .removeThisDevice?:
            NSLocalizedString("sync.core.cleanup.remove.title", value: "Remove this Mac from sync?", comment: "Sync settings - removal confirmation title")
        case .resetAccountSyncData?:
            NSLocalizedString("sync.removal.resetRowTitle", value: "Reset sync", comment: "Sync settings - reset row title")
        default:
            NSLocalizedString("sync.core.cleanup.reconfigure.title", value: "Set up sync again on this Mac?",
                              comment: "Sync settings - reconfiguration confirmation title")
        }
    }

    static func confirmButton(_ mode: Phi_Host_V1_SyncCleanupMode?) -> String {
        switch mode {
        case .removeThisDevice?:
            NSLocalizedString("sync.core.cleanup.remove.confirm", value: "Remove", comment: "Sync settings - confirm the removal")
        case .resetAccountSyncData?:
            NSLocalizedString("sync.core.cleanup.reset.confirm", value: "Delete All Sync Data", comment: "Sync settings - confirm the reset")
        default:
            NSLocalizedString("sync.core.cleanup.reconfigure.confirm", value: "Set Up Again", comment: "Sync settings - confirm the reconfiguration")
        }
    }

    static func explanation(_ mode: Phi_Host_V1_SyncCleanupMode?) -> String {
        switch mode {
        case .removeThisDevice?:
            NSLocalizedString("sync.core.cleanup.remove.message",
                value: "This Mac stops syncing and leaves your account’s list of devices. Your browsing data stays on this Mac. To sync again, set it up with approval from another device or your saved recovery code.",
                comment: "Sync settings - removal confirmation message")
        case .resetAccountSyncData?:
            NSLocalizedString("sync.core.cleanup.reset.message",
                value: "This deletes everything your account holds for sync at the service, for every device, and removes this Mac. It works only when this Mac is the last device that syncs with your account. It can’t be undone. Your browsing data stays on this Mac.",
                comment: "Sync settings - reset confirmation message")
        default:
            NSLocalizedString("sync.core.cleanup.reconfigure.message",
                value: "This Mac’s sync setup is cleared, and you set it up again from the start. This Mac stays in your account’s list of devices. Your browsing data stays on this Mac.",
                comment: "Sync settings - reconfiguration confirmation message")
        }
    }
}

/// The code step after Approve on a request to start sync over, and the
/// message after an answer (the development line's alerts at `3d5863f2`,
/// `SyncResetApprovalAlertPresenter`). Attached to a view that the Devices
/// card always shows, so that a request that the next poll no longer lists
/// does not take its message away.
private struct DataCoreStartOverAlerts: ViewModifier {
    @ObservedObject var model: DataCoreSyncPaneModel

    func body(content: Content) -> some View {
        content
            .alert(DataCoreStartOverText.codeTitle,
                   isPresented: Binding(get: { model.comparingStartOver != nil },
                                        set: { if !$0 { model.comparingStartOver = nil } }),
                   presenting: model.comparingStartOver) { request in
                // It hands the account key to that device, so it is not the
                // default button; Cancel decides nothing. The alert keeps the
                // request that it presents for its buttons.
                Button(DataCoreStartOverText.codeConfirm, role: .destructive) {
                    Task { await model.confirmStartOverCode(request) }
                }
                Button(DataCoreStartOverText.codeCancel, role: .cancel) { model.comparingStartOver = nil }
            } message: { request in
                Text(DataCoreStartOverText.codeMessage(request))
            }
            .background(Color.clear.alert(DataCoreStartOverText.answerTitle(model.startOverAnswer),
                                          isPresented: Binding(get: { model.startOverAnswer != nil },
                                                               set: { if !$0 { model.startOverAnswer = nil } })) {
                if model.startOverAnswer == .declined {
                    Button(DataCoreStartOverText.openAccountPage) {
                        model.startOverAnswer = nil
                        NSWorkspace.shared.open(DataCoreStartOverText.accountPageURL)
                    }
                    Button(DataCoreStartOverText.close, role: .cancel) { model.startOverAnswer = nil }
                } else {
                    Button(DataCoreStartOverText.ok, role: .cancel) { model.startOverAnswer = nil }
                }
            } message: {
                Text(model.startOverAnswer == .declined ? DataCoreStartOverText.compromiseMessage : "")
            })
    }
}

/// The copy of answering another device's request to start sync over: the
/// development line's `ResetApprovalStrings` at `3d5863f2`, with its catalog
/// keys and wording ("Mac" as there).
enum DataCoreStartOverText {
    static let bannerTitle = NSLocalizedString("sync.resetApproval.banner.title",
        value: "A Mac asked to start sync over",
        comment: "Settings → Sync - title of the banner shown while another Mac's request to delete the account's sync data and start over is pending")

    static func bannerDetail(_ request: Phi_Host_V1_StartOverRequest) -> String {
        String(format: NSLocalizedString("sync.resetApproval.banner.detail",
            value: "“%1$@” (%2$@) asked on %3$@ to delete this account’s sync data and start over. That Mac can delete it from %4$@. Approve only if you asked for this on that Mac: that Mac then gets access to your synced data.",
            comment: "Settings → Sync - detail of the start over request banner; %1$@ is the requesting Mac's name, %2$@ its platform such as macOS, %3$@ the date and time it asked, %4$@ the date and time from which that Mac can delete the account's sync data"),
            request.name, request.platform, formatted(ms: request.createdMs), formatted(ms: request.executeAfterMs))
    }

    static func bannerDetailAfterDate(_ request: Phi_Host_V1_StartOverRequest) -> String {
        String(format: NSLocalizedString("sync.resetApproval.banner.detailAfterDate",
            value: "“%@” asked to start sync over. It can no longer join from here. Decline if this was not you.",
            comment: "Settings → Sync - detail of the start over request banner once the request is past its date and can only be declined; %@ is the requesting Mac's name"),
            request.name)
    }

    static let bannerApprove = NSLocalizedString("sync.resetApproval.banner.approve",
        value: "Approve",
        comment: "Settings → Sync - banner button that lets the Mac that asked to start sync over join instead; nothing is deleted")

    static let bannerDecline = NSLocalizedString("sync.resetApproval.banner.decline",
        value: "Decline",
        comment: "Settings → Sync - banner button that declines another Mac's request to start sync over")

    static let codeTitle = NSLocalizedString("sync.resetApproval.code.title",
        value: "Check the code",
        comment: "Title of the step after Yes on another Mac's request to start sync over: compare the verification code with the one that Mac shows")

    /// The step's text with the code below it.
    static func codeMessage(_ request: Phi_Host_V1_StartOverRequest) -> String {
        String(format: NSLocalizedString("sync.resetApproval.code.message",
            value: "“%@” shows this code on its start-over page or in Settings → Sync. Let it join only if it shows the same code. If the codes are different, cancel, then decline the request in Settings → Sync.",
            comment: "Text of the code step after Yes on another Mac's request to start sync over; %@ is the requesting Mac's name; the code is shown below the text"),
            request.name) + "\n\n" + request.verificationCode
    }

    static let codeConfirm = NSLocalizedString("sync.resetApproval.code.confirm",
        value: "Same code, let it join",
        comment: "Button of the code step: the requesting Mac shows the same code; lets that Mac join sync")

    static let codeCancel = NSLocalizedString("sync.resetApproval.code.cancel",
        value: "Cancel",
        comment: "Button of the code step that closes it without answering; the request stays in Settings → Sync")

    static func answerTitle(_ answer: DataCoreStartOverAnswer?) -> String {
        switch answer {
        case .approved?:
            NSLocalizedString("sync.resetApproval.approved",
                value: "That Mac can now set up sync. Nothing was deleted.",
                comment: "Shown after the user approved another Mac's request to start sync over")
        case .declined?:
            NSLocalizedString("sync.resetApproval.compromise.title",
                value: "Someone may have access to your account.",
                comment: "Shown after the user declined a request to start sync over that they did not make")
        case .failed(let outcome)?:
            DataCoreJoinRequestText.message(outcome)
                ?? DataCoreJoinRequestText.message(.unavailable) ?? ""
        case nil:
            ""
        }
    }

    static let compromiseMessage = NSLocalizedString("sync.resetApproval.compromise.message",
        value: "Change your password and review your signed-in devices.",
        comment: "Text under the warning shown after the user declined a request to start sync over that they did not make")

    static let openAccountPage = NSLocalizedString("sync.resetApproval.compromise.openAccount",
        value: "Open Account Page",
        comment: "Button on the warning shown after declining a request to start sync over; opens the Phi account web page")

    static let close = NSLocalizedString("sync.resetApproval.close",
        value: "Close",
        comment: "Button that closes an alert about another Mac's request to start sync over")

    static let ok = NSLocalizedString("sync.resetApproval.ok",
        value: "OK",
        comment: "Button that closes the message shown after answering another Mac's request to start sync over")

    /// The Phi account web page (password, signed-in devices) on this build's
    /// account host, as the development line's `SyncHelpLinks.accountPageURL`.
    static var accountPageURL: URL {
        #if DEBUG
        URL(string: AuthManager.useStagingAuth0 ? "https://account.stag.phibrowser.com/" : "https://account.phibrowser.com/")!
        #elseif NIGHTLY_BUILD
        URL(string: "https://account.stag.phibrowser.com/")!
        #else
        URL(string: "https://account.phibrowser.com/")!
        #endif
    }

    /// A date of the service, in milliseconds since 1970, in the user's
    /// locale (medium date, short time, as the development line shows it).
    static func formatted(ms: Int64) -> String {
        DateFormatter.localizedString(from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000),
                                      dateStyle: .medium, timeStyle: .short)
    }
}
