import Cocoa
import Network
import SwiftUI

final class DevicesSettingHostingViewController: NSViewController {
    /// The app-scoped shared controller (built via `PhiChromiumCoordinator`, same
    /// instance the bridge pulls sync info from); nil only in the signed-out empty
    /// state, since there is no account for the coordinator to build one against.
    /// Kept around (not just its manager/approvals) so pairing entry points
    /// (`needsPairing`, `startPairing(controller:)`) have something to call.
    ///
    /// Resolved on every access rather than captured once: the coordinator
    /// drops and rebuilds this controller across sign-out / sign-in, so a pane
    /// that was opened while signed out must pick up the real controller once
    /// an account exists instead of staying pinned to nil.
    private var syncKeyController: SyncKeyController? {
        PhiChromiumCoordinator.shared.syncKeyControllerCreatingIfNeeded()
    }
    /// Signed-out fallback stack. Created at most once per pane so the pane's
    /// view model and its key-layer window keep talking to the same
    /// `AccountKeyManager` (the unlocked ARK lives in that instance).
    private var fallbackSyncStack: (manager: AccountKeyManager, approvals: DeviceApprovalService)?
    /// Manager/approvals for the pane's own unlock + approval flow — from the
    /// shared controller when one exists, otherwise the pane-local fallback.
    private var syncStack: (manager: AccountKeyManager, approvals: DeviceApprovalService) {
        if let shared = syncKeyController {
            return (shared.manager, shared.approvals)
        }
        if let fallbackSyncStack { return fallbackSyncStack }
        let stack = SyncKeyStack.make(accountId: AccountController.shared.account?.userID)
        let made = (manager: stack.manager, approvals: stack.approvals)
        fallbackSyncStack = made
        return made
    }
    private lazy var viewModel = DevicesSettingViewModel(manager: syncStack.manager, approvals: syncStack.approvals)
    /// Rebuilt alongside `viewModel` whenever the pane rebinds, so a removal
    /// state left over from a previous account never shows up under a new one.
    private lazy var removeModel = makeRemoveDeviceModel()
    /// The `AccountKeyManager` the current `viewModel` was built against, used
    /// to detect that the pane is showing a stack from a previous account.
    private weak var boundManager: AccountKeyManager?
    private var hostingController: ThemedHostingController<DevicesSettingView>?
    override func loadView() {
        view = NSView()
        view.wantsLayer = true
        view.phiLayer?.setBackgroundColor(PhiPreferences.fixedWindowBackground)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        installHostingController()
        NotificationCenter.default.addObserver(self, selector: #selector(syncContextDidChange), name: .mainAccountChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(syncContextDidChange), name: .phiSyncPairingStateDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(syncContextDidChange), name: .phiSyncSetupDidDismiss, object: nil)
    }

    @objc private func syncContextDidChange() {
        Task { @MainActor [weak self] in
            guard let self, self.isViewLoaded, self.view.window != nil else { return }
            self.viewWillAppear()
            await self.viewModel.loadAll()
        }
    }

    /// Rebinds the pane when the account changed underneath it. `viewModel`
    /// captures an `AccountKeyManager` at construction, so a pane first laid
    /// out while signed out stays bound to the fallback stack even after the
    /// coordinator builds the real one. Comparing manager identity keeps this
    /// a no-op in the common case (same account, pane merely re-shown).
    override func viewWillAppear() {
        super.viewWillAppear()
        guard boundManager !== syncStack.manager else { return }
        let stale = viewModel
        Task { @MainActor in await stale.stopPolling() }
        hostingController?.view.removeFromSuperview()
        hostingController?.removeFromParent()
        hostingController = nil
        viewModel = DevicesSettingViewModel(manager: syncStack.manager, approvals: syncStack.approvals)
        removeModel = makeRemoveDeviceModel()
        installHostingController()

    }

    /// The runtime "remove this device from sync" entry point.
    ///
    /// The teardown is bound to the coordinator-owned `syncKeyController` and to
    /// nothing else: that is the only instance with `retirePhiSync` /
    /// `deviceKeyRotator` / `engineDefaults` / `spaceStateStore` injected, so a
    /// removal run on any other one would revoke this device server-side and then
    /// leave the engine running, the device key unrotated and the Space cursors
    /// in place. The pane's `fallbackSyncStack` cannot be reached from here by
    /// construction — `SyncKeyStack.make(accountId:)` yields a
    /// `(manager, approvals)` pair, never a controller — and that fallback only
    /// exists while signed out, where `unlockState` is `.notSignedIn` and the
    /// button is not rendered at all.
    private func makeRemoveDeviceModel() -> DevicesRemoveDeviceModel {
        DevicesRemoveDeviceModel(remove: { [weak self] in
            guard let controller = self?.syncKeyController else {
                // All but unreachable while the button is on screen (unlocked
                // implies an account, and the coordinator builds a controller for
                // any account) — but a sign-out in another window can empty it
                // under a pane still showing a stale `.unlocked`. Throwing keeps
                // the model out of `.done`: a removal that never reached the
                // server must not be reported as one that did.
                AppLogWarn("[phi-sync] remove this device: no shared sync key controller")
                throw DevicesRemoveDeviceError.syncControllerUnavailable
            }
            try await controller.removeThisDeviceFromSync()
        }, reset: { [weak self] in
            // Same binding rule as the removal above.
            guard let controller = self?.syncKeyController else {
                AppLogWarn("[phi-sync] account reset: no shared sync key controller")
                throw DevicesRemoveDeviceError.syncControllerUnavailable
            }
            try await controller.resetSyncAndRemoveThisDevice()
        }, onRemoved: { [weak self] in
            // `unlockState` lives on `DevicesSettingViewModel` and only moves when
            // `loadAll()` runs, so the pane is refreshed by hand here: the poll is
            // stopped first (it would otherwise keep asking the account this
            // device just left for pending approvals), then the reload drops the
            // pane to `.needsJoin` and "Set up sync on this device" comes back.
            await self?.viewModel.stopPolling()
            await self?.viewModel.loadAll()
        }, onRefused: { [weak self] in
            // The server refused the reset (another device joined, or this Mac is
            // no longer enrolled) and deleted nothing. Re-read the device list so
            // the Removal row flips back to "Remove this Mac from sync"; the
            // device is still enrolled, so the poll keeps running.
            await self?.viewModel.refreshDevices()
        })
    }

    private func installHostingController() {
        let accountID = AccountController.shared.account?.userID
        viewModel.isCurrentAccount = { AccountController.shared.account?.userID == accountID }
        viewModel.isSignedIn = { AccountController.shared.account != nil }
        viewModel.accountID = { AccountController.shared.account?.userID }
        viewModel.observeNetworkPath = { onUpdate in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                let satisfied = path.status == .satisfied
                Task { @MainActor in onUpdate(satisfied) }
            }
            monitor.start(queue: .main)
            return { monitor.cancel() }
        }
        viewModel.syncReport = { requestSync in
            guard let helper = PhiChromiumCoordinator.shared.syncHelper else { return nil }
            await helper.refresh(requestSync: requestSync)
            return helper.report
        }
        // Bind to the same controller as this pane's manager, never a later account's.
        // Every Settings window builds a new view model, so the model's own "started
        // locked" check cannot see across windows; the controller's cache can: keys it
        // already resolved need no pass (a pass per window open cost about 3 s of lookups
        // before the status showed, 2026-10-12).
        viewModel.resolveMappingsAfterUnlock = { [weak controller = syncKeyController] in
            guard let controller, controller.resolved.isEmpty else { return }
            await controller.resolveMappings()
        }
        viewModel.syncNowReport = { await PhiChromiumCoordinator.shared.requestSyncNow() }
        viewModel.retryProfileMappingRepair = { PhiChromiumCoordinator.shared.retryProfileMappingRepair() }
        viewModel.reconfigurationRequired = { [weak self] in
            self?.syncKeyController?.requiresReconfiguration == true
                || PhiChromiumCoordinator.shared.nativeSyncRequiresReconfiguration
        }
        viewModel.resetRequestJournal = { [weak self] in
            guard AccountController.shared.account?.userID == accountID else { return nil }
            return self?.syncKeyController?.resetRequestJournal?.load()
        }
        // The row's one status read per pane load, and its Dismiss: through the controller and
        // the account's exchange turn, bound to this pane's account.
        viewModel.readResetRequestStatus = { [weak self] isCurrent in
            guard AccountController.shared.account?.userID == accountID,
                  let controller = self?.syncKeyController else { return nil }
            return await controller.readResetRequestStatus(isCurrent: isCurrent)
        }
        viewModel.startOverVerificationCode = { [weak self] in
            guard AccountController.shared.account?.userID == accountID else { return nil }
            return self?.syncKeyController?.startOverVerificationCode()
        }
        viewModel.dismissResetRequestAction = { [weak self] operation in
            guard AccountController.shared.account?.userID == accountID,
                  let controller = self?.syncKeyController else { return }
            await controller.dismissResetRequest(operation: operation)
        }
        viewModel.cancelResetRequestAction = { [weak self] in
            guard let controller = self?.syncKeyController else {
                throw DevicesRemoveDeviceError.syncControllerUnavailable
            }
            return try await controller.cancelResetRequest()
        }
        // Another Mac's request to start sync over: the same center the alert uses, bound to this
        // pane's account (docs/sync.md, "Answering a request to start over on a Mac that is set
        // up for sync").
        viewModel.checkResetRequest = { [weak self] in
            guard AccountController.shared.account?.userID == accountID,
                  let controller = self?.syncKeyController else { return nil }
            return await controller.resetApprovals.check(.settings)
        }
        // Every ordinary Approve goes through the center: a start-over request's join row takes
        // the code step there instead of the ordinary approval.
        if let center = syncKeyController?.resetApprovals {
            viewModel.canApproveResetRequest = { [weak center] in center?.canApprove($0) ?? false }
            viewModel.approveJoinAction = { [weak center] item in
                guard AccountController.shared.account?.userID == accountID, let center else {
                    throw DevicesRemoveDeviceError.syncControllerUnavailable
                }
                try await center.approveJoin(item)
            }
            viewModel.denyJoinAction = { [weak center] item in
                guard AccountController.shared.account?.userID == accountID, let center else {
                    throw DevicesRemoveDeviceError.syncControllerUnavailable
                }
                try await center.denyJoin(item)
            }
        }
        viewModel.answerResetRequest = { [weak self] choice, request in
            guard AccountController.shared.account?.userID == accountID,
                  let controller = self?.syncKeyController else { return }
            await controller.resetApprovals.answer(choice, to: request)
        }
        viewModel.profileNames = { Dictionary(uniqueKeysWithValues:
            ProfileManager.shared.userAssignableProfiles.map { ($0.profileId, $0.displayName) }) }
        boundManager = syncStack.manager
        let host = ThemedHostingController(rootView: DevicesSettingView(viewModel: viewModel,
            removeModel: removeModel,
            onJoinThisDevice: { [weak self] in self?.presentKeyLayer() },
            onResolvePairing: { [weak self] in self?.presentKeyLayer() },
            onContinueStartOver: { [weak self] in self?.presentKeyLayer(startOverConfirmed: true) },
            needsPairingCheck: { [weak self] in self?.syncKeyController != nil && !ProfilePairingGate.shared.isPaired }))
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        self.hostingController = host
    }

    /// All setup entry points share the coordinator-owned enrollment host.
    /// `startOverConfirmed` is true only for **Continue** on the **Ready to start over** row:
    /// setup then executes the request without asking again. Every other entry that finds a
    /// request past its date lands on setup's own ready page first.
    private func presentKeyLayer(startOverConfirmed: Bool = false) {
        guard let controller = syncKeyController else { return }
        guard !viewModel.isReconfiguring else { return }
        if controller.requiresReconfiguration {
            viewModel.isReconfiguring = true
            guard SyncReconfigurationStrings.confirm(resumingReset: controller.resetResumePending) else {
                viewModel.isReconfiguring = false; return
            }
            let accountID = AccountController.shared.account?.userID
            let model = viewModel
            Task { @MainActor [weak self] in
                defer { model.isReconfiguring = false }
                do {
                    try await controller.reconfigureSync()
                    guard let self, AccountController.shared.account?.userID == accountID else { return }
                    self.viewWillAppear()
                    await self.viewModel.loadAll()
                    guard AccountController.shared.account?.userID == accountID,
                          let fresh = self.syncKeyController else { return }
                    ProfilePairingGate.shared.requestPresentation(controller: fresh)
                } catch {
                    guard let self, AccountController.shared.account?.userID == accountID else { return }
                    self.viewWillAppear()
                    self.viewModel.reconfigurationError = SyncReconfigurationStrings.failed
                    await self.viewModel.loadAll()
                }
            }
            return
        }
        Task { @MainActor in
            // An upgraded device whose launch-time legacy check failed would otherwise
            // be sent through matching again although its pairing is already complete.
            guard !(await PhiChromiumCoordinator.shared.verifyPendingLegacyEnrollment()) else { return }
            ProfilePairingGate.shared.requestPresentation(controller: controller,
                                                          startOverConfirmed: startOverConfirmed)
        }
    }
}
