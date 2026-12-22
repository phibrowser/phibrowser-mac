// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if !HISTORY_MOCK_HARNESS
import AppKit
import Combine
import SnapKit
import SwiftUI

/// Hosts the native History page inside a `chrome://history` tab. It reads the window's Profile from
/// Chromium; Debug builds launched with `--native-history-mock` use in-memory fixtures instead.
final class NativeHistoryViewController: NSViewController {
    private let model: NativeHistoryModel
    private let restricted: Bool
    private var changeObserver: NSObjectProtocol?
    private var archiveObserver: NSObjectProtocol?
    private var profileSubscription: AnyCancellable?

    /// `hostTab` returns the tab showing this page.
    init(browserState: BrowserState, initialTab: NativeHistoryTab, hostTab: @escaping () -> Tab?) {
        restricted = browserState.isIncognito
        model = Self.makeModel(browserState)
        model.setTab(initialTab)
        super.init(nibName: nil, bundle: nil)
        guard !model.isDemo else { return }
        model.navigateCurrentTab = { [weak browserState] url in
            if let wrapper = hostTab()?.webContentWrapper {
                wrapper.navigate(toURL: url)
            } else {
                browserState?.createTab(url)
            }
        }
        profileSubscription = browserState.$profileId.dropFirst().removeDuplicates().sink { [weak self] profileID in
            self?.model.setProfile(profileID, name: Self.profileName(profileID))
        }
        changeObserver = NotificationCenter.default.addObserver(
            forName: .phiNativeHistoryChanged, object: nil, queue: .main) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self, notification.userInfo?["profileId"] as? String == self.model.profileID else { return }
                self.model.historyChanged(deleted: notification.userInfo?["deleted"] as? Bool ?? false)
            }
        }
        archiveObserver = NotificationCenter.default.addObserver(
            forName: LocalStore.tabArchiveChanged, object: browserState.localStore, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.archivesChanged() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let changeObserver { NotificationCenter.default.removeObserver(changeObserver) }
        if let archiveObserver { NotificationCenter.default.removeObserver(archiveObserver) }
    }

    /// The page card is a hole over Chromium's content surface, so an opaque background keeps a closed tab's
    /// last frame from showing through until Chromium repaints.
    override func loadView() {
        view = NSView()
        view.wantsLayer = true
        view.phiLayer?.setBackgroundColor(.extensionSurfaceBackground)
        let hostingView = NSHostingView(rootView: NativeHistoryView(
            model: model, restricted: restricted,
            presentDeleteConfirmation: { [weak self] request in self?.presentDeleteConfirmation(request) }))
        view.addSubview(hostingView)
        hostingView.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
    }

    private func presentDeleteConfirmation(_ request: HistoryDeleteConfirmation) {
        guard let window = view.window else {
            model.pendingDelete = nil
            return
        }
        let configuration = PhiAlertAppKitConfiguration(
            title: request.title,
            message: NSLocalizedString("history.delete.confirmMessage", value: "This action can't be undone.", comment: "History - Delete confirmation message"),
            style: .critical,
            defaultButton: .noButton,
            secondaryAction: PhiAlertAppKitAction(NSLocalizedString("history.delete.cancelButton", value: "Cancel", comment: "History - Cancel deletion"),
                                                  response: .alertSecondButtonReturn),
            primaryAction: PhiAlertAppKitAction(NSLocalizedString("history.delete.confirmButton", value: "Delete", comment: "History - Confirm deletion"),
                                                response: .alertFirstButtonReturn))
        window.presentPhiAlert(configuration) { [weak self] response in
            guard let self else { return }
            if response == .alertFirstButtonReturn {
                Task { await self.model.confirmDelete(request) }
            } else if self.model.pendingDelete?.id == request.id {
                self.model.pendingDelete = nil
            }
        }
    }

    func focusContent() {
        model.pendingListFocus = true
    }

    private static func makeModel(_ state: BrowserState) -> NativeHistoryModel {
        #if DEBUG
        if NativeHistoryDemo.isEnabled {
            let model = NativeHistoryModel()
            model.grouped = false
            return model
        }
        #endif
        let model = NativeHistoryModel(
            profileID: state.profileId, profileName: profileName(state.profileId),
            history: ChromiumHistoryProvider(), archive: LocalArchiveProvider(store: state.localStore),
            isDemo: false,
            openTabs: { [weak state] pages in
                state?.openTabs(pages.map { ($0.url, $0.title) }, activateFirst: true) ?? []
            },
            faviconLoader: { profileID, pageURL, completion in
                HistoryFavicons.load(profileID: profileID, pageURL: pageURL, completion: completion)
            })
        model.openURLsInNewWindow = { [weak state] urls in
            guard let profileID = state?.profileId, !urls.isEmpty else { return }
            ChromiumLauncher.sharedInstance().bridge?.openURLs(inNewWindow: urls, profileId: profileID)
        }
        model.grouped = false
        return model
    }

    private static func profileName(_ profileID: String) -> String {
        ProfileManager.shared.profile(for: profileID)?.displayName ?? profileID
    }
}
#endif
