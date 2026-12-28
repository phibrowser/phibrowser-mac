// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import PostHog

enum KioskWindowFramePersistence {
    static let autosaveName = NSWindow.FrameAutosaveName(
        "KioskBrowserWindow"
    )

    @MainActor
    @discardableResult
    static func restoreFrame(for window: NSWindow) -> Bool {
        window.setFrameUsingName(autosaveName)
    }

    @MainActor
    static func enableAutosave(for window: NSWindow) {
        window.setFrameAutosaveName(autosaveName)
    }

    @MainActor
    @discardableResult
    static func restoreFrameAndEnableAutosave(for window: NSWindow) -> Bool {
        let restoredFrame = restoreFrame(for: window)
        enableAutosave(for: window)
        return restoredFrame
    }

    /// Setting the autosave name re-applies the saved frame, mapped onto
    /// whichever screen AppKit picks for a hidden window, so the frame is
    /// put back and saved after the name is set.
    @MainActor
    static func saveFrameAndEnableAutosave(for window: NSWindow) {
        let frame = window.frame
        enableAutosave(for: window)
        window.setFrame(frame, display: false)
        window.saveFrame(usingName: autosaveName)
    }
}

enum KioskWindowPresentationRequest: Equatable {
    case cursorZoom(NSPoint)
    case webAuthenticationSession

    init?(bridgeContext: [String: Any]?) {
        if bridgeContext?["kind"] as? String == "webAuthenticationSession" {
            self = .webAuthenticationSession
            return
        }
        guard let bridgeContext,
              bridgeContext["kind"] as? String == "cursorZoom",
              let anchorX = bridgeContext["anchorX"] as? NSNumber,
              let anchorY = bridgeContext["anchorY"] as? NSNumber,
              anchorX.doubleValue.isFinite,
              anchorY.doubleValue.isFinite else {
            return nil
        }
        self = .cursorZoom(NSPoint(
            x: anchorX.doubleValue,
            y: anchorY.doubleValue
        ))
    }
}

enum KioskWindowPresentationGeometry {
    static func finalFrame(
        size: NSSize,
        centeredAt anchor: NSPoint,
        constrainedTo visibleFrame: NSRect
    ) -> NSRect {
        let size = NSSize(
            width: max(1, size.width),
            height: max(1, size.height)
        )
        var origin = NSPoint(
            x: anchor.x - size.width / 2,
            y: anchor.y - size.height / 2
        )
        if size.width <= visibleFrame.width {
            origin.x = min(
                max(origin.x, visibleFrame.minX),
                visibleFrame.maxX - size.width
            )
        } else {
            origin.x = visibleFrame.minX
        }
        if size.height <= visibleFrame.height {
            origin.y = min(
                max(origin.y, visibleFrame.minY),
                visibleFrame.maxY - size.height
            )
        } else {
            origin.y = visibleFrame.minY
        }
        return NSRect(origin: origin, size: size)
    }

    /// Keeps a restored frame whose center is already on the target screen;
    /// otherwise centers it on that screen, keeping its size where it fits.
    static func frame(
        _ frame: NSRect,
        placedOnScreenFrame screenFrame: NSRect,
        visibleFrame: NSRect
    ) -> NSRect {
        if screenFrame.contains(NSPoint(x: frame.midX, y: frame.midY)) {
            return frame
        }
        return finalFrame(
            size: NSSize(
                width: min(frame.width, visibleFrame.width),
                height: min(frame.height, visibleFrame.height)
            ),
            centeredAt: NSPoint(x: visibleFrame.midX, y: visibleFrame.midY),
            constrainedTo: visibleFrame
        )
    }

    static func frame(
        size: NSSize,
        topRight: NSPoint,
        constrainedTo visibleFrame: NSRect
    ) -> NSRect {
        finalFrame(
            size: size,
            centeredAt: NSPoint(
                x: topRight.x - size.width / 2,
                y: topRight.y - size.height / 2
            ),
            constrainedTo: visibleFrame
        )
    }

    static let cascadeOffset: CGFloat = 28

    /// Shifts a new Kiosk right of the previous one; a shift past the right
    /// edge starts again at the left edge.
    static func frame(
        cascadedFrom previousFrame: NSRect,
        visibleFrame: NSRect
    ) -> NSRect {
        var frame = previousFrame.offsetBy(dx: cascadeOffset, dy: 0)
        if frame.maxX > visibleFrame.maxX {
            frame.origin.x = visibleFrame.minX
        }
        return frame
    }
}

/// Where focus goes when a Kiosk that closes or is minimized leaves Phi with
/// no window on the current macOS desktop. A Kiosk opens on the desktop the
/// user is on, also over another app's fullscreen window, so Phi can be the
/// active app there with nothing left to show: the keys the user types next
/// would reach no window. Focus then goes to the application whose window is
/// in front.
enum KioskCloseFocusHandoff {
    /// The application to activate after `kiosk` is gone, nil when Phi keeps
    /// focus: it still shows a window here, or no other application does.
    @MainActor
    static func application(afterClosing kiosk: NSWindow) -> NSRunningApplication? {
        guard leavesNoWindowHere(
            closing: kiosk,
            windows: NSApp.windows,
            isPictureInPicture: {
                ChromiumLauncher.sharedInstance().bridge?.isPictureInPictureWindow?($0)
            }
        ) else { return nil }
        let windowList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] ?? []
        let displayBounds = (kiosk.screen?.deviceDescription[
            NSDeviceDescriptionKey("NSScreenNumber")
        ] as? NSNumber).map { CGDisplayBounds($0.uint32Value) }
        return frontWindowOwner(
            in: windowList,
            on: displayBounds,
            isCandidate: { pid in
                guard pid != ProcessInfo.processInfo.processIdentifier,
                      let application = NSRunningApplication(processIdentifier: pid)
                else { return false }
                return application.activationPolicy == .regular && !application.isTerminated
            }
        ).flatMap(NSRunningApplication.init(processIdentifier:))
    }

    /// Whether Phi shows no window on the current desktop once `kiosk` is
    /// gone. The same test as `PictureInPictureOnlyDesktop`: a window counts
    /// when the user can see it here and could work in it, and a
    /// picture-in-picture window is not one to work in. Windows attached to
    /// the closing Kiosk close with it.
    @MainActor
    static func leavesNoWindowHere(
        closing kiosk: NSWindow,
        windows: [NSWindow],
        isPictureInPicture: (NSWindow) -> Bool?
    ) -> Bool {
        !windows.contains { window in
            let top = PictureInPictureOnlyDesktop.attachedTo(window)
            return top !== kiosk && window.isVisible && window.alphaValue > 0
                && !window.isMiniaturized && window.isOnActiveSpace && window.canBecomeKey
                && isPictureInPicture(top) != true
        }
    }

    /// The owner of the frontmost ordinary window in `windowList` (Quartz
    /// window information, front to back) that `isCandidate` accepts and that
    /// is on the display with `displayBounds`; any display when nil. Owners
    /// and bounds need no Screen Recording permission.
    static func frontWindowOwner(
        in windowList: [[String: Any]],
        on displayBounds: CGRect?,
        isCandidate: (pid_t) -> Bool
    ) -> pid_t? {
        for window in windowList {
            guard window[kCGWindowLayer as String] as? Int == 0,
                  window[kCGWindowAlpha as String] as? Double != 0,
                  let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                  let boundsDictionary = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDictionary),
                  displayBounds.map(bounds.intersects) != false,
                  isCandidate(pid) else { continue }
            return pid
        }
        return nil
    }
}

/// Native owner for Chromium browsers carrying the Kiosk semantic type.
final class KioskBrowserWindowController: BrowserWindowController {
    override var centeredOmniBoxHorizontalInset: CGFloat { 20 }

    private static let toolbarIdentifier = NSToolbar.Identifier("KioskBrowserToolbar")
    static let defaultContentSize = NSSize(width: 560, height: 650)
    private static let profileReplacementTimeout: TimeInterval = 1.5
    private static let profileReplacementClosePollInterval: TimeInterval = 0.5
    private static let profileReplacementHandoffDelay: TimeInterval = 0.05
    private static let profileReplacementSnapshotHoldDuration: TimeInterval = 0.08
    private static let profileReplacementSnapshotFadeDuration: TimeInterval = 0.08

    private var pendingProfileId: String?
    private weak var profileReplacementSource: KioskBrowserWindowController?
    private var profileReplacementSourceWindowId: Int?
    private var profileReplacementInheritedFrame: NSRect?
    private var profileReplacementTimeoutWorkItem: DispatchWorkItem?
    private var profileReplacementClosePollWorkItem: DispatchWorkItem?
    private var profileReplacementIsAwaitingSourceClose = false
    private var profileReplacementSourceWasKey = false
    private var profileReplacementSourceCloseObserver: NSObjectProtocol?
    private var profileReplacementSourceFullscreenObserver: NSObjectProtocol?
    private var profileReplacementTargetCloseObserver: NSObjectProtocol?
    private var trafficLightPositioner: TrafficLightPositioner?
    private var shouldCaptureKioskOpened = true

    /// Either side of a Profile switch: the closing source or its replacement.
    var isReplacingProfile: Bool {
        pendingProfileId != nil || profileReplacementSourceWindowId != nil
    }

    /// The application whose link opened this Kiosk, brought back when the
    /// Kiosk closes. Cleared once focus leaves the Kiosk, so closing returns
    /// there only if the user stayed in it.
    var returnApplication: NSRunningApplication?
    private var returnApplicationClaim: AnyCancellable?
    /// Set when this Kiosk's close must leave focus with Phi, whatever is on
    /// the current desktop.
    private var keepsFocusInPhiOnClose = false

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @MainActor
    init(window: NSWindow,
         windowId: Int,
         browserType: ChromiumBrowserType,
         profileId: String,
         presentationRequest: KioskWindowPresentationRequest? = nil,
         account: Account = AccountController.shared.account
            ?? AccountController.defaultAccount) {
        let state = KioskBrowserState(
            windowId: windowId,
            localStore: account.localStorage,
            profileId: profileId,
            isIncognito: browserType == .kioskIncognito,
            isWebAuthenticationSession: presentationRequest == .webAuthenticationSession
        )
        super.init(
            window: window,
            windowId: windowId,
            browserType: browserType,
            profileId: profileId,
            spaceId: SpaceManager.shared.currentDefaultSpaceId,
            account: account,
            browserState: state
        )
        adoptOwnWindow(content: KioskBrowserContentViewController(state: state)) {
            window.standardWindowButton(.closeButton)?.isHidden = false
            window.standardWindowButton(.miniaturizeButton)?.isHidden = false
            window.standardWindowButton(.zoomButton)?.isHidden = false
        }
        configureKioskWindow(
            window,
            presentationRequest: presentationRequest
        )
        configureKioskActions()
        if !state.isWebAuthenticationSession {
            claimReturnApplicationForFirstTab()
            observeFocusForReturnApplication(of: window)
            handFocusOnClose(of: window)
        }
    }

    /// This Kiosk's close hands focus to no other application: the page
    /// continues in a Phi window, or the close is not the user's.
    @MainActor
    func keepFocusInPhiOnClose() {
        returnApplication = nil
        keepsFocusInPhiOnClose = true
    }

    @MainActor
    func handleCommand(_ command: CommandWrapper) -> Bool {
        guard !command.isUnavailableInKiosk else { return true }
        switch command {
        case .IDC_BACK:
            browserState.focusingTab?.goBack()
            return true
        case .IDC_FORWARD:
            browserState.focusingTab?.goForward()
            return true
        case .IDC_RELOAD:
            browserState.focusingTab?.reload()
            return true
        case .IDC_RELOAD_BYPASSING_CACHE:
            browserState.focusingTab?.reloadBypassingCache()
            return true
        case .IDC_STOP:
            browserState.focusingTab?.stopLoading()
            return true
        case .IDC_FOCUS_LOCATION:
            presentCurrentTabOmniBoxCentered()
            return true
        case .PHI_KIOSK_OPEN_IN_SPACE:
            openFocusedTabInCurrentSpace()
            return true
        case .PHI_KIOSK_CHOOSE_SPACE:
            (contentViewController as? KioskBrowserContentViewController)?
                .showSpaceSelectionMenu()
            return true
        case .IDC_NEW_TAB, .IDC_NEW_TAB_TO_RIGHT, .IDC_FOCUS_SEARCH:
            presentOmniBoxCentered()
            return true
        case .IDC_CLOSE_TAB:
            ChromiumLauncher.sharedInstance().bridge?.executeCommand(
                Int32(CommandWrapper.IDC_CLOSE_WINDOW.rawValue),
                windowId: Int64(windowId)
            )
            return true
        default:
            return false
        }
    }

    override func handleTabReadyToDisplay(tabId: Int) {
        (contentViewController as? KioskBrowserContentViewController)?.handleTabReadyToDisplay(tabId: tabId)
        trafficLightPositioner?.apply()
        guard browserState.focusingTab?.guid == tabId else { return }
        captureKioskOpenedIfNeeded()
        completeProfileReplacementIfNeeded()
    }

    @MainActor
    func switchProfile(to targetProfileId: String) {
        guard targetProfileId != profileId,
              pendingProfileId == nil,
              ProfileManager.shared.userAssignableProfiles.contains(where: {
                  $0.profileId == targetProfileId
              }),
              let bridge = ChromiumLauncher.sharedInstance().bridge else {
            return
        }

        if (browserState as? KioskBrowserState)?.isWebAuthenticationSession == true {
            guard ApplicationState.shared.canOpenExternalLinksInKiosk,
                  let restart = bridge.switchAuthenticationProfile else { return }
            pendingProfileId = targetProfileId
            restart(Int64(windowId), targetProfileId) { [weak self] switched in
                guard let self else { return }
                self.pendingProfileId = nil
                if !switched, self.window?.isVisible == true {
                    OverlayToastCenter.shared.show(
                        title: NSLocalizedString(
                            "kiosk.authentication.switchFailed", value: "Couldn't switch Profile",
                            comment: "Authentication window - Shown when the selected Profile cannot open the sign-in page"
                        ),
                        in: self.browserState
                    )
                }
            }
            return
        }
        guard window?.styleMask.contains(.fullScreen) != true else { return }
        let currentURL = browserState.focusingTab?.url
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? "about:blank"
        let inheritedFrame = window?.frame
        pendingProfileId = targetProfileId

        bridge.ensureProfileLoaded(targetProfileId) { [weak self] success in
            DispatchQueue.main.async {
                guard let self,
                      self.pendingProfileId == targetProfileId,
                      ApplicationState.shared.canOpenExternalLinksInKiosk,
                      self.window?.styleMask.contains(.fullScreen) != true,
                      let bridge = ChromiumLauncher.sharedInstance().bridge,
                      BrowserWindowControllersManager.shared
                        .controller(for: self.windowId) === self else {
                    self?.pendingProfileId = nil
                    return
                }
                guard success else {
                    AppLogWarn("[Kiosk] Failed to load profile \(targetProfileId)")
                    self.pendingProfileId = nil
                    return
                }
                self.createProfileReplacement(
                    profileId: targetProfileId,
                    url: currentURL,
                    inheritedFrame: inheritedFrame,
                    bridge: bridge
                )
            }
        }
    }

    @MainActor
    private func createProfileReplacement(
        profileId targetProfileId: String,
        url: String,
        inheritedFrame: NSRect?,
        bridge: PhiChromiumBridgeProtocol
    ) {
        guard pendingProfileId == targetProfileId else { return }
        guard let result = bridge.createBrowser(
            withWindowType: browserType,
            profileId: targetProfileId,
            hidden: true
        ) else {
            AppLogWarn("[Kiosk] Failed to create replacement browser")
            pendingProfileId = nil
            return
        }

        let replacementWindowId = (result["windowId"] as? NSNumber)?.intValue
        guard let replacementWindowId,
              let replacementWindow = result["window"] as? NSWindow,
              let replacement = BrowserWindowControllersManager.shared
                .controller(for: replacementWindowId) as? KioskBrowserWindowController,
              let reportedProfileId = result["profileId"] as? String,
              let reportedWindowType = result["windowType"] as? NSNumber,
              reportedProfileId == targetProfileId,
              reportedWindowType.uintValue == browserType.rawValue,
              replacement.profileId == targetProfileId,
              replacement.browserType == browserType,
              replacement.window === replacementWindow else {
            AppLogWarn("[Kiosk] Replacement browser was not registered")
            if let replacementWindowId {
                closeChromiumWindow(replacementWindowId)
            }
            pendingProfileId = nil
            return
        }

        replacement.prepareForProfileReplacement(
            from: self,
            inheritedFrame: inheritedFrame,
            replacementWindow: replacementWindow
        )
        guard bridge.responds(
            to: #selector(
                PhiChromiumBridgeProtocol.createNewTabStrictly(
                    withUrl:windowId:focusAfterCreate:
                )
            )
        ), bridge.createNewTabStrictly(
            withUrl: url,
            windowId: Int64(replacementWindowId),
            focusAfterCreate: true
        ) else {
            AppLogWarn("[Kiosk] Strict replacement navigation is unavailable")
            replacement.abortProfileReplacement()
            return
        }
    }

    /// The hidden Browser behind the standalone launch omnibox is never a
    /// Kiosk the user opened.
    func prepareAsLaunchOmniBoxHost() {
        shouldCaptureKioskOpened = false
    }

    @MainActor
    private func prepareForProfileReplacement(
        from source: KioskBrowserWindowController,
        inheritedFrame: NSRect?,
        replacementWindow: NSWindow
    ) {
        shouldCaptureKioskOpened = false
        returnApplication = source.returnApplication
        (browserState as? KioskBrowserState)?.preferredSpaceId =
            (source.browserState as? KioskBrowserState)?.preferredSpaceId
        profileReplacementSource = source
        profileReplacementSourceWindowId = source.windowId
        profileReplacementInheritedFrame = inheritedFrame
        profileReplacementSourceWasKey = false
        if let inheritedFrame {
            replacementWindow.setFrame(inheritedFrame, display: false)
        }
        replacementWindow.alphaValue = 0
        replacementWindow.ignoresMouseEvents = true
        if let sourceWindow = source.window, sourceWindow.windowNumber > 0 {
            replacementWindow.order(.below, relativeTo: sourceWindow.windowNumber)
        } else {
            replacementWindow.orderFront(nil)
        }

        if let sourceWindow = source.window {
            profileReplacementSourceCloseObserver = NotificationCenter.default
                .addObserver(
                    forName: NSWindow.willCloseNotification,
                    object: sourceWindow,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.profileReplacementSourceWillClose()
                    }
                }
            profileReplacementSourceFullscreenObserver = NotificationCenter.default
                .addObserver(
                    forName: NSWindow.willEnterFullScreenNotification,
                    object: sourceWindow,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.abortProfileReplacement()
                    }
                }
        }
        profileReplacementTargetCloseObserver = NotificationCenter.default
            .addObserver(
                forName: NSWindow.willCloseNotification,
                object: replacementWindow,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.profileReplacementTargetDidClose()
                }
            }

        profileReplacementTimeoutWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.completeProfileReplacementIfNeeded()
        }
        profileReplacementTimeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.profileReplacementTimeout,
            execute: workItem
        )
    }

    @MainActor
    private func completeProfileReplacementIfNeeded() {
        guard profileReplacementSourceWindowId != nil,
              !profileReplacementIsAwaitingSourceClose else { return }
        guard let source = profileReplacementSource else {
            abortProfileReplacement()
            return
        }
        guard BrowserWindowControllersManager.shared
            .controller(for: source.windowId) === source,
              browserState.focusingTab != nil,
              let replacementWindow = window,
              let sourceWindow = source.window,
              sourceWindow.windowNumber > 0 else {
            abortProfileReplacement()
            return
        }

        profileReplacementTimeoutWorkItem?.cancel()
        profileReplacementTimeoutWorkItem = nil
        // Chromium detaches the source WebContents before AppKit removes its
        // window, and a hidden target can also briefly lose its remote surface
        // when promoted onscreen. Mask both gaps with the last source frame.
        let sourceContent = source.contentViewController
            as? KioskBrowserContentViewController
        let replacementContent = contentViewController
            as? KioskBrowserContentViewController
        if let snapshot = sourceContent?.captureProfileReplacementSnapshot() {
            sourceContent?.showProfileReplacementSnapshot(snapshot)
            replacementContent?.showProfileReplacementSnapshot(snapshot)
        }

        // Make the prepared replacement compositable beneath the source before
        // asking Chromium to close the source.
        profileReplacementInheritedFrame = sourceWindow.frame
        replacementWindow.setFrame(sourceWindow.frame, display: false)
        replacementWindow.ignoresMouseEvents = true
        replacementWindow.alphaValue = 1
        replacementWindow.order(
            .below,
            relativeTo: sourceWindow.windowNumber
        )
        replacementWindow.displayIfNeeded()
        // Capture focus immediately before requesting source closure. A profile
        // load or first paint may have taken long enough for the user to focus
        // another window since the replacement was prepared.
        profileReplacementSourceWasKey = sourceWindow.isKeyWindow
        profileReplacementIsAwaitingSourceClose = true
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.profileReplacementHandoffDelay
        ) { [weak self, weak source] in
            guard let self, let source,
                  self.profileReplacementIsAwaitingSourceClose,
                  self.profileReplacementSource === source else { return }
            self.scheduleProfileReplacementClosePoll()
            self.closeChromiumWindow(source.windowId)
        }
    }

    @MainActor
    private func profileReplacementSourceWillClose() {
        guard profileReplacementSourceWindowId != nil else { return }
        guard profileReplacementIsAwaitingSourceClose else {
            abortProfileReplacement()
            return
        }
        guard let replacementWindow = window else {
            abortProfileReplacement()
            return
        }

        // The target is already ordered beneath the source. Keep it opaque in
        // the same close transaction, then defer only focus and interaction so
        // AppKit teardown cannot expose an empty frame or be re-entered.
        replacementWindow.alphaValue = 1
        replacementWindow.displayIfNeeded()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.profileReplacementIsAwaitingSourceClose else {
                return
            }
            self.revealProfileReplacement()
        }
    }

    @MainActor
    private func revealProfileReplacement() {
        // A source-close notification and the close-state poll can both reach
        // this method. The first successful reveal clears the transaction; any
        // already-enqueued second callback must be an idempotent no-op.
        guard profileReplacementSourceWindowId != nil else { return }
        guard let replacementWindow = window else {
            abortProfileReplacement()
            return
        }

        profileReplacementTimeoutWorkItem?.cancel()
        profileReplacementTimeoutWorkItem = nil
        profileReplacementClosePollWorkItem?.cancel()
        profileReplacementClosePollWorkItem = nil
        removeProfileReplacementObservers()
        let source = profileReplacementSource
        let shouldBecomeKey = source?.window?.isKeyWindow == true
            || profileReplacementSourceWasKey
        profileReplacementSource = nil
        profileReplacementSourceWindowId = nil
        profileReplacementIsAwaitingSourceClose = false
        profileReplacementSourceWasKey = false
        source?.pendingProfileId = nil

        if let profileReplacementInheritedFrame {
            replacementWindow.setFrame(
                profileReplacementInheritedFrame,
                display: false
            )
        }
        profileReplacementInheritedFrame = nil
        replacementWindow.ignoresMouseEvents = false
        replacementWindow.alphaValue = 1
        if shouldBecomeKey {
            replacementWindow.makeKeyAndOrderFront(nil)
        } else {
            replacementWindow.orderFront(nil)
        }
        replacementWindow.displayIfNeeded()
        (contentViewController as? KioskBrowserContentViewController)?
            .dismissProfileReplacementSnapshot(
                after: Self.profileReplacementSnapshotHoldDuration,
                duration: Self.profileReplacementSnapshotFadeDuration
            )
        (source?.contentViewController as? KioskBrowserContentViewController)?
            .clearProfileReplacementSnapshot()
        PostHogSDK.shared.capture("kiosk_profile_changed", properties: [
            "total_profiles": ProfileManager.shared.userAssignableProfiles.count,
        ])
    }

    @MainActor
    private func scheduleProfileReplacementClosePoll() {
        profileReplacementClosePollWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.pollProfileReplacementCloseState()
        }
        profileReplacementClosePollWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.profileReplacementClosePollInterval,
            execute: workItem
        )
    }

    @MainActor
    private func pollProfileReplacementCloseState() {
        // A cancelled work item may already be executing after a successful
        // reveal. Treat the cleared transaction as terminal, not as failure.
        guard profileReplacementIsAwaitingSourceClose else { return }
        guard let sourceWindowId = profileReplacementSourceWindowId,
              let bridge = ChromiumLauncher.sharedInstance().bridge else {
            abortProfileReplacement()
            return
        }

        switch bridge.windowCloseState(forWindowId: Int64(sourceWindowId)) {
        case .gone:
            revealProfileReplacement()
        case .attemptingClose:
            scheduleProfileReplacementClosePoll()
        case .notAttempting:
            AppLogInfo("[Kiosk] Profile replacement cancelled by beforeunload")
            abortProfileReplacement()
        @unknown default:
            scheduleProfileReplacementClosePoll()
        }
    }

    @MainActor
    private func abortProfileReplacement() {
        profileReplacementTimeoutWorkItem?.cancel()
        profileReplacementTimeoutWorkItem = nil
        profileReplacementClosePollWorkItem?.cancel()
        profileReplacementClosePollWorkItem = nil
        removeProfileReplacementObservers()
        let source = profileReplacementSource
        profileReplacementSource = nil
        profileReplacementSourceWindowId = nil
        profileReplacementInheritedFrame = nil
        profileReplacementIsAwaitingSourceClose = false
        profileReplacementSourceWasKey = false
        source?.pendingProfileId = nil
        (source?.contentViewController as? KioskBrowserContentViewController)?
            .clearProfileReplacementSnapshot()
        (contentViewController as? KioskBrowserContentViewController)?
            .clearProfileReplacementSnapshot()
        window?.orderOut(nil)
        let targetWindowId = windowId
        DispatchQueue.main.async { [weak self] in
            self?.closeChromiumWindow(targetWindowId)
        }
    }

    @MainActor
    private func profileReplacementTargetDidClose() {
        guard profileReplacementSourceWindowId != nil else { return }
        profileReplacementTimeoutWorkItem?.cancel()
        profileReplacementTimeoutWorkItem = nil
        profileReplacementClosePollWorkItem?.cancel()
        profileReplacementClosePollWorkItem = nil
        removeProfileReplacementObservers()
        profileReplacementSource?.pendingProfileId = nil
        (profileReplacementSource?.contentViewController
            as? KioskBrowserContentViewController)?
            .clearProfileReplacementSnapshot()
        (contentViewController as? KioskBrowserContentViewController)?
            .clearProfileReplacementSnapshot()
        profileReplacementSource = nil
        profileReplacementSourceWindowId = nil
        profileReplacementInheritedFrame = nil
        profileReplacementIsAwaitingSourceClose = false
        profileReplacementSourceWasKey = false
    }

    private func removeProfileReplacementObservers() {
        if let profileReplacementSourceCloseObserver {
            NotificationCenter.default.removeObserver(
                profileReplacementSourceCloseObserver
            )
            self.profileReplacementSourceCloseObserver = nil
        }
        if let profileReplacementTargetCloseObserver {
            NotificationCenter.default.removeObserver(
                profileReplacementTargetCloseObserver
            )
            self.profileReplacementTargetCloseObserver = nil
        }
        if let profileReplacementSourceFullscreenObserver {
            NotificationCenter.default.removeObserver(
                profileReplacementSourceFullscreenObserver
            )
            self.profileReplacementSourceFullscreenObserver = nil
        }
    }

    private func closeChromiumWindow(_ windowId: Int) {
        ChromiumLauncher.sharedInstance().bridge?.executeCommand(
            Int32(CommandWrapper.IDC_CLOSE_WINDOW.rawValue),
            windowId: Int64(windowId)
        )
    }

    @MainActor
    private func captureKioskOpenedIfNeeded() {
        guard shouldCaptureKioskOpened else { return }
        shouldCaptureKioskOpened = false
        PostHogSDK.shared.capture("kiosk_opened")
    }

    private func configureKioskWindow(
        _ window: NSWindow,
        presentationRequest: KioskWindowPresentationRequest?
    ) {
        // Chromium creates Kiosk as a popup-backed browser, so its NSWindow
        // starts as FullScreenPrimary. If another Phi window owns the active
        // fullscreen Space, AppKit promotes a newly ordered primary window into
        // its own fullscreen Space. This controller is installed synchronously
        // from Chromium's window-created callback, before the first Show(), so
        // make Kiosk an auxiliary window while its restored frame is still
        // authoritative.
        var collectionBehavior = window.collectionBehavior
        collectionBehavior.remove(.fullScreenPrimary)
        collectionBehavior.remove(.fullScreenNone)
        collectionBehavior.insert(.fullScreenAuxiliary)
        window.collectionBehavior = collectionBehavior

        window.styleMask.insert(.fullSizeContentView)
        let toolbar = NSToolbar(identifier: Self.toolbarIdentifier)
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        toolbar.showsBaselineSeparator = false
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact
        window.minSize = NSSize(width: 560, height: 420)
        if !KioskWindowFramePersistence.restoreFrame(for: window) {
            window.setContentSize(Self.defaultContentSize)
        }

        window.backgroundColor = NSColor.windowBackgroundColor
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.animationBehavior = .none
        if presentationRequest == .webAuthenticationSession {
            window.standardWindowButton(.zoomButton)?.isEnabled = false
        } else if let zoomButton = window.standardWindowButton(.zoomButton) {
            zoomButton.target = self
            zoomButton.action = #selector(openFocusedTabInDefaultSpace(_:))
        }
        let positioner = TrafficLightPositioner(
            window: window,
            centerFromWindowTop: KioskBrowserToolbar.trafficLightCenterFromWindowTop
        )
        trafficLightPositioner = positioner
        positioner.start()

        if case let .cursorZoom(anchor) = presentationRequest {
            placeAtCursor(window, anchor: anchor)
        } else {
            placeOnPresentationScreen(window)
        }
    }

    /// Opens without a cursor anchor (external links, menu, shortcuts, URL
    /// rules) land on the screen the user acted on instead of the saved one,
    /// shifted right of a Kiosk already there so they don't stack.
    private func placeOnPresentationScreen(_ window: NSWindow) {
        if let screen = Self.presentationScreen() {
            let targetFrame: NSRect
            if let previousFrame = previousKioskFrame(on: screen) {
                targetFrame = KioskWindowPresentationGeometry.frame(
                    cascadedFrom: previousFrame,
                    visibleFrame: screen.visibleFrame
                )
            } else {
                targetFrame = KioskWindowPresentationGeometry.frame(
                    window.frame,
                    placedOnScreenFrame: screen.frame,
                    visibleFrame: screen.visibleFrame
                )
            }
            if targetFrame != window.frame {
                AppLogInfo("[Kiosk] Move window from \(window.frame) to \(targetFrame) on screen \(screen.localizedName)")
                window.setFrame(targetFrame, display: false)
            }
        }
        KioskWindowFramePersistence.saveFrameAndEnableAutosave(for: window)
    }

    /// Puts the window's top-right corner at `topRight`, kept inside that
    /// screen's visible frame.
    func alignTopRight(to topRight: NSPoint) {
        guard let window,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(topRight) })
                ?? window.screen else { return }
        let targetFrame = KioskWindowPresentationGeometry.frame(
            size: window.frame.size,
            topRight: topRight,
            constrainedTo: screen.visibleFrame
        )
        AppLogInfo("[Kiosk] Align window to \(targetFrame) on screen \(screen.localizedName)")
        window.setFrame(targetFrame, display: false)
        window.saveFrame(usingName: KioskWindowFramePersistence.autosaveName)
    }

    /// The frontmost on-screen Kiosk is the most recently opened one.
    private func previousKioskFrame(on screen: NSScreen) -> NSRect? {
        NSApp.orderedWindows.first { candidate in
            candidate !== window
                && candidate.windowController is KioskBrowserWindowController
                && candidate.isVisible
                && !candidate.isMiniaturized
                && !candidate.styleMask.contains(.fullScreen)
                && screen.frame.contains(
                    NSPoint(x: candidate.frame.midX, y: candidate.frame.midY)
                )
        }?.frame
    }

    /// A keyboard shortcut opens on the focused window's screen. Anything
    /// else follows the cursor: an external link activates Phi first, so the
    /// key window is just whichever Phi window was last focused.
    static func presentationScreen() -> NSScreen? {
        if NSApp.currentEvent?.type == .keyDown,
           let keyWindowScreen = NSApp.keyWindow?.screen {
            return keyWindowScreen
        }
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first {
            NSMouseInRect(mouseLocation, $0.frame, false)
        } ?? NSScreen.main
    }

    private func placeAtCursor(
        _ window: NSWindow,
        anchor: NSPoint
    ) {
        let screen = NSScreen.screens.first {
            $0.frame.contains(anchor)
        } ?? window.screen ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? window.frame
        let targetFrame = KioskWindowPresentationGeometry.finalFrame(
            size: window.frame.size,
            centeredAt: anchor,
            constrainedTo: visibleFrame
        )

        window.setFrame(targetFrame, display: false)
        KioskWindowFramePersistence.saveFrameAndEnableAutosave(for: window)
    }

    /// Chromium adds the first tab after creating this controller, carrying
    /// the URL of the external open that asked for the Kiosk.
    private func claimReturnApplicationForFirstTab() {
        returnApplicationClaim = browserState.$focusingTab
            .compactMap { $0 }
            .first()
            .flatMap { $0.$url.compactMap { $0 }.filter { !$0.isEmpty } }
            .first()
            .sink { [weak self] url in
                MainActor.assumeIsolated {
                    guard let self, self.returnApplication == nil,
                          self.profileReplacementSourceWindowId == nil,
                          let application = AppController.shared?
                            .claimKioskReturnApplication(forTabURL: url) else { return }
                    AppLogDebug(
                        "[ExternalLinks] Kiosk \(self.windowId) returns to "
                            + "\(application.bundleIdentifier ?? "unknown")"
                    )
                    self.returnApplication = application
                }
            }
    }

    private func observeFocusForReturnApplication(of window: NSWindow) {
        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(kioskWindowDidResignKeyForReturn(_:)),
            name: NSWindow.didResignKeyNotification, object: window
        )
        center.addObserver(
            self, selector: #selector(applicationDidResignActiveForReturn(_:)),
            name: NSApplication.didResignActiveNotification, object: nil
        )
    }

    private func handFocusOnClose(of window: NSWindow) {
        // The manager's own willClose observer runs first and drops this
        // controller, which would silence a selector observer. The block keeps
        // the controller alive until the handoff has run, then lets it go.
        var closeObserver: NSObjectProtocol?
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: nil
        ) { _ in
            if let closeObserver {
                NotificationCenter.default.removeObserver(closeObserver)
            }
            closeObserver = nil
            MainActor.assumeIsolated {
                self.handFocusToAnotherApplicationOnClose(of: window)
            }
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(kioskWindowDidMiniaturizeForFocus(_:)),
            name: NSWindow.didMiniaturizeNotification, object: window
        )
    }

    /// A minimized Kiosk leaves the desktop like a closed one. It did not
    /// finish, so the application its link came from is not brought back: only
    /// a desktop left without a Phi window hands focus on.
    @objc private func kioskWindowDidMiniaturizeForFocus(_ notification: Notification) {
        guard let window, NSApp.isActive,
              pendingProfileId == nil,
              !SpaceManager.shared.isTerminating,
              let application = KioskCloseFocusHandoff.application(afterClosing: window)
        else { return }
        AppLogDebug(
            "[ExternalLinks] Kiosk minimized; focus goes to "
                + "\(application.bundleIdentifier ?? "unknown")"
        )
        if !application.activate(from: .current, options: []) {
            AppLogWarn(
                "[ExternalLinks] Kiosk minimized; failed to activate "
                    + "\(application.bundleIdentifier ?? "unknown")"
            )
        }
    }

    /// Chromium orders a closing window out before it closes it, which also
    /// resigns key. Judge on the next turn, once AppKit has picked the new key
    /// window: only a Kiosk still on screen lost focus to another window.
    /// Bubbles and popups are child windows and keep the Kiosk focused.
    @objc private func kioskWindowDidResignKeyForReturn(_ notification: Notification) {
        guard returnApplication != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            let focusMovedToAnotherWindow = window.isVisible
                && NSApp.keyWindow.map { !Self.isWindow($0, ownedBy: window) } == true
            if window.isMiniaturized || focusMovedToAnotherWindow {
                AppLogDebug("[ExternalLinks] Kiosk return dropped: focus left the Kiosk")
                self.returnApplication = nil
            }
        }
    }

    @objc private func applicationDidResignActiveForReturn(_ notification: Notification) {
        guard returnApplication != nil else { return }
        AppLogDebug("[ExternalLinks] Kiosk return dropped: Phi resigned active")
        returnApplication = nil
    }

    /// Focus goes back to the application the link came from if the user
    /// stayed in the Kiosk. Otherwise it stays with Phi, unless this close
    /// leaves Phi no window on the current desktop: then the application in
    /// front there takes it (`KioskCloseFocusHandoff`).
    private func handFocusToAnotherApplicationOnClose(of window: NSWindow) {
        let returnApplication = self.returnApplication
        self.returnApplication = nil
        guard NSApp.isActive,
              !keepsFocusInPhiOnClose,
              pendingProfileId == nil,
              !SpaceManager.shared.isTerminating else {
            if let returnApplication {
                AppLogDebug(
                    "[ExternalLinks] Kiosk closing; no return to "
                        + "\(returnApplication.bundleIdentifier ?? "unknown") "
                        + "appActive=\(NSApp.isActive) "
                        + "switchingProfile=\(pendingProfileId != nil)"
                )
            }
            return
        }
        let target: NSRunningApplication
        if let returnApplication, !returnApplication.isTerminated {
            target = returnApplication
        } else if let application = KioskCloseFocusHandoff.application(afterClosing: window) {
            target = application
        } else {
            return
        }
        AppLogDebug(
            "[ExternalLinks] Kiosk closing; focus goes to "
                + "\(target.bundleIdentifier ?? "unknown") "
                + "source=\(target == returnApplication)"
        )
        if !target.activate(from: .current, options: []) {
            AppLogWarn(
                "[ExternalLinks] Kiosk closed; failed to activate "
                    + "\(target.bundleIdentifier ?? "unknown")"
            )
        }
    }

    private static func isWindow(_ window: NSWindow, ownedBy owner: NSWindow) -> Bool {
        var current: NSWindow? = window
        while let candidate = current {
            if candidate === owner { return true }
            current = candidate.parent ?? candidate.sheetParent
        }
        return false
    }

    @MainActor
    @objc private func openFocusedTabInDefaultSpace(_ sender: Any?) {
        guard !browserState.isIncognito,
              let tab = browserState.focusingTab else { return }
        moveTabToSpace(tab, spaceId: SpaceManager.shared.currentDefaultSpaceId)
    }

    @MainActor
    private func openFocusedTabInCurrentSpace() {
        guard !browserState.isIncognito,
              PhiPreferences.GeneralSettings.spacesFeatureEnabled.loadValue(),
              let tab = browserState.focusingTab else { return }
        let spaceManager = SpaceManager.shared
        guard let space = KioskSpaceMenuTargetResolver.primarySpace(
            in: spaceManager.spaces,
            preferredSpaceId: (browserState as? KioskBrowserState)?.preferredSpaceId,
            activeSpaceId: spaceManager.activeSpaceId
        ) else { return }
        moveTabToSpace(tab, spaceId: space.spaceId)
    }

    /// The page continues in the Space's window, which this Kiosk's close
    /// must not hand focus away from.
    @MainActor
    private func moveTabToSpace(_ tab: Tab, spaceId: String) {
        guard (browserState as? KioskBrowserState)?.isWebAuthenticationSession != true else { return }
        keepFocusInPhiOnClose()
        SpaceManager.shared.moveTab(tab, toSpaceId: spaceId)
    }

    @MainActor
    private func configureKioskActions() {
        guard let content = contentViewController as? KioskBrowserContentViewController else { return }
        let selectProfile: (String) -> Void = { [weak self] in self?.switchProfile(to: $0) }
        if (browserState as? KioskBrowserState)?.isWebAuthenticationSession == true {
            content.configureActions(onProfileSelection: selectProfile)
            return
        }
        content.configureActions(
            onProfileSelection: selectProfile,
            onSpaceSelection: { [weak self] spaceId in
                guard let self,
                      !self.browserState.isIncognito,
                      let tab = self.browserState.focusingTab else {
                    return
                }
                self.moveTabToSpace(tab, spaceId: spaceId)
            },
            onOmniBoxRequest: { [weak self] in
                self?.presentCurrentTabOmniBoxCentered()
            }
        )
    }

    @MainActor
    private func presentCurrentTabOmniBoxCentered() {
        toggleOmniBox(fromAddressBar: true)
    }

    @MainActor
    func presentOmniBoxCentered() {
        toggleOmniBox(fromAddressBar: false)
    }
}
