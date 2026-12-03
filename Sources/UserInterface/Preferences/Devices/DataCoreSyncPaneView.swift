// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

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

    /// The account's devices (step A7b, ABI 1.42).
    enum Devices: Equatable {
        case loading
        case listed([Phi_Host_V1_AccountDevice])
        case notSignedIn
        case unavailable
        case busy
    }

    @Published private(set) var devices: Devices = .loading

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

    init() {}

    /// Binds the pane to the current account's core and follows account changes.
    func start() {
        bind()
        guard accountObserver == nil else { return }
        accountObserver = NotificationCenter.default.addObserver(
            forName: .mainAccountChanged, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.bind() }
        }
    }

    func stop() {
        observation?.cancel()
        observation = nil
        reportObservation?.cancel()
        reportObservation = nil
        storeObservation?.cancel()
        storeObservation = nil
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

    /// Sync now: asks the mount for a round.
    func syncNow() { boundCore?.requestSync(.user, reason: "Sync now") }

    /// Whether the list of devices holds no answer of the service: it is
    /// worth reading again when the mount's sync becomes ready.
    private var devicesNeedReading: Bool {
        switch devices {
        case .unavailable, .busy: true
        case .loading, .listed, .notSignedIn: false
        }
    }

    /// Reads the account's devices again (step A7b): when the pane opens,
    /// after a cleanup, when a store that was not in use is mounted, and when
    /// the mount's sync becomes ready while the list holds no answer.
    func refreshDevices() async {
        guard let core = boundCore else { return }
        devices = .loading
        guard let answer = await core.listDevices() else { return devices = .unavailable }
        switch answer.outcome {
        case .listed: devices = .listed(answer.devices)
        case .notSignedIn: devices = .notSignedIn
        case .busy: devices = .busy
        case .unavailable, .unspecified, .UNRECOGNIZED(_): devices = .unavailable
        }
    }

    /// Sends the confirmed cleanup, or the pending one again.
    func runCleanup(_ mode: Phi_Host_V1_SyncCleanupMode) async {
        guard let core = boundCore, !cleanupRunning else { return }
        confirming = nil
        cleanupRunning = true
        defer { cleanupRunning = false }
        switch await core.runCleanupResult(mode) {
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
        storeProblem = nil
        report = nil
        boundCore = nil
        setup = nil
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

/// The account's devices and the three actions on this Mac (step A7b): the
/// list from the core, "This Mac" marked, and the removal of this Mac, the
/// reset of the account's sync data and the reconfiguration, each after the
/// app's own confirmation. While a cleanup is pending only its retry is
/// offered. No approving, denying or removing of another device.
struct DataCoreDevicesCard: View {
    @ObservedObject var model: DataCoreSyncPaneModel

    var body: some View {
        SettingsDetailCard {
            VStack(alignment: .leading, spacing: 10) {
                Text(NSLocalizedString("sync.devices.title", value: "Devices", comment: "Devices settings - section title"))
                    .font(.system(size: 13, weight: .semibold))
                    .themedForeground(.textPrimary)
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
                case .busy:
                    note(NSLocalizedString("sync.core.setup.problem.busy", value: "Setup is still busy with an earlier step. Try again in a moment.",
                                           comment: "Sync setup - error when another step of the setup still runs"))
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
                value: "This Mac stops syncing and leaves your account’s list of devices. Your browsing data stays on this Mac. To sync again, set it up with your recovery code.",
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
