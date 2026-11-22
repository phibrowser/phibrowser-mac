// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import SwiftUI

/// Settings → Sync on the data core's integration branch (docs/phi-data-core.md,
/// "The sync status"): the core's sync state of the signed-in account's mount
/// and the entry to setting up sync. The legacy pane (`DevicesSettingView`)
/// and the legacy key layer behind it are not used on this branch. What the
/// core does not report yet (the time of the last success, a round in
/// progress, problems, counts, the devices of the account) is not shown.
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
    private var observation: DataCoreSyncStatusObservation?
    private var accountObserver: NSObjectProtocol?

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
        if let accountObserver { NotificationCenter.default.removeObserver(accountObserver) }
        accountObserver = nil
    }

    private func bind() {
        observation?.cancel()
        observation = nil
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
        observation = signedIn.dataCore.syncStatus.observe { [weak self] state in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.state = state }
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
                            Button(NSLocalizedString("sync.settings.signInAction", value: "Sign in",
                                                     comment: "Sync settings sign in action")) {
                                LoginController.shared.showLoginWindow()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                case .signedIn:
                    SettingsDetailCard {
                        row(model.state.title, detail: model.state.detail) { EmptyView() }
                    }
                    SettingsDetailCard {
                        row(NSLocalizedString("sync.core.setUp.title", value: "Set up sync on this Mac",
                                              comment: "Sync settings - title of the row that sets up sync on this Mac"),
                            detail: NSLocalizedString("sync.core.setUp.unavailable",
                                value: "Setting up sync isn’t available in this version yet.",
                                comment: "Sync settings - shown while this build cannot set up sync")) {
                            Button(NSLocalizedString("sync.devices.setUp", value: "Set up sync on this device",
                                                     comment: "Devices settings - button that starts sync setup on this device")) {}
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(true)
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
