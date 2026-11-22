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
    private var reportObservation: DataCoreSyncStatusObservation?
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
                                     note: { AppLogInfo($0) },
                                     onPaired: { [weak core] in core?.startSync(reason: "setup") })
        setup = flow
        Task { await flow.start() }
    }

    /// Closes the setup sheet. The flow, and with it a recovery code that a page
    /// still held, is dropped.
    func closeSetup() { setup = nil }

    /// Sync now: asks the mount for a round.
    func syncNow() { boundCore?.requestSync(.user, reason: "Sync now") }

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
        observation = signedIn.dataCore.syncStatus.observe { [weak self] state in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.state = state }
            }
        }
        reportObservation = signedIn.dataCore.syncReport.observe { [weak self] report in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.report = report }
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
                    if model.state == .notStarted || model.state == .needsJoin || model.report?.setupRequired == true {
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
