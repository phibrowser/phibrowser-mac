// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import class SwiftUI.NSHostingView
import XCTest
@testable import Phi

@MainActor
final class BackgroundTabToastTests: XCTestCase {
    private final class CollapsibleBrowserState: BrowserState {
        var collapsed = true
        override var sidebarCollapsed: Bool { collapsed }
    }

    private var directory: URL!
    private var store: LocalStore!
    private var state: CollapsibleBrowserState!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory)
        state = CollapsibleBrowserState(windowId: -986120, localStore: store, profileId: LocalStore.defaultProfileId)
        state.layoutMode = .performance
        state.tabs = [Tab(guid: 1, url: "https://example.test", isActive: true, index: 0)]
        state.updateNormalTabs()
        state.focuseTab(state.tabs[0])
    }

    override func tearDown() async throws {
        OverlayToastCenter.shared.clearWindow(windowId: state.windowId)
        state = nil
        try await store.closeForAccountDirectoryRemoval()
        store = nil
        try FileManager.default.removeItem(at: directory)
    }

    private func arrive(kind: NativeTabCreationKind = .linkBackground, active: Bool = false,
                        wrapper: PageColorTestWebContentWrapper? = nil) -> Tab {
        let tab = Tab(guid: state.tabs.count + 1, url: "https://example.test/link", isActive: active,
                      index: state.tabs.count, webContentView: wrapper)
        state.handleNewTabFromChromium(tab, context: NativeTabCreationContext(
            isActiveAtCreation: active, creationKind: kind, openerTabId: 1))
        return tab
    }

    func testBackgroundLinkShowsOnlyWithCollapsedVerticalSidebar() {
        for layout in LayoutMode.allCases {
            for collapsed in [false, true] {
                OverlayToastCenter.shared.clearWindow(windowId: state.windowId)
                state.layoutMode = layout
                state.collapsed = collapsed
                _ = arrive()
                let toasts = OverlayToastCenter.shared.visibleToasts(for: state.windowId)
                XCTAssertEqual(toasts.count, collapsed && !layout.isTraditional ? 1 : 0,
                               "layout=\(layout), collapsed=\(collapsed)")
                XCTAssertEqual(state.focusingTab?.guid, 1)
            }
        }
    }

    func testForegroundRestoreAndMoveDoNotShowToast() {
        for kind: NativeTabCreationKind in [.linkForeground, .restore, .moveFromOtherWindow, .unknown] {
            _ = arrive(kind: kind)
            XCTAssertTrue(OverlayToastCenter.shared.visibleToasts(for: state.windowId).isEmpty)
        }
        _ = arrive(active: true)
        XCTAssertTrue(OverlayToastCenter.shared.visibleToasts(for: state.windowId).isEmpty)
    }

    func testLatestToastRequestsChromiumActivationBeforeChangingFocus() throws {
        let firstWrapper = PageColorTestWebContentWrapper(urlString: "https://example.test/link")
        let latestWrapper = PageColorTestWebContentWrapper(urlString: "https://example.test/link")
        _ = arrive(wrapper: firstWrapper)
        let latest = arrive(wrapper: latestWrapper)
        let toasts = OverlayToastCenter.shared.visibleToasts(for: state.windowId)
        XCTAssertEqual(toasts.count, 1)
        let toast = try XCTUnwrap(toasts.first)
        XCTAssertEqual(toast.placement, .topTrailing)
        XCTAssertEqual(toast.action?.usesWholeToast, true)
        let action = try XCTUnwrap(toast.action)
        action.handler()
        XCTAssertEqual(firstWrapper.setAsActiveTabCallCount, 0)
        XCTAssertEqual(latestWrapper.setAsActiveTabCallCount, 1)
        XCTAssertEqual(state.focusingTab?.guid, 1)
        XCTAssertEqual(state.focusingTab?.url, "https://example.test")

        // Native selection follows Chromium's active-tab notification.
        state.handleChromiumActiveTabChanged(latest.guid)
        XCTAssertTrue(state.focusingTab === latest)
    }

    func testClickAfterTabRemovalDoesNotRequestActivationOrChangeFocus() throws {
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://example.test/link")
        let tab = arrive(wrapper: wrapper)
        let action = try XCTUnwrap(OverlayToastCenter.shared.visibleToasts(for: state.windowId).first?.action)
        state.tabs.removeAll { $0 === tab }
        state.updateNormalTabs()
        action.handler()
        XCTAssertEqual(wrapper.setAsActiveTabCallCount, 0)
        XCTAssertEqual(state.focusingTab?.guid, 1)
    }

}

final class OverlayToastCenterTests: XCTestCase {
    private final class PreviewTab: Tab {
        let previewView = NSView()
        override var webContentView: NSView? { previewView }
    }

    @MainActor
    func testHighlightConfirmationLivesInsideKioskAndPeekAndClearsOnContentChanges() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory)
        let state = KioskBrowserState(
            windowId: 987654, localStore: store, profileId: LocalStore.defaultProfileId, isIncognito: false)
        defer { OverlayToastCenter.shared.clearWindow(windowId: state.windowId) }
        let url = try XCTUnwrap(URL(string: "https://example.com/#:~:text=highlight"))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let kiosk = KioskBrowserContentViewController(state: state)
        window.contentViewController = kiosk
        window.contentView?.layoutSubtreeIfNeeded()

        func overlay(in view: NSView) -> OverlayToastViewController.BgView? {
            if let overlay = view as? OverlayToastViewController.BgView { return overlay }
            return view.subviews.lazy.compactMap { overlay(in: $0) }.first
        }
        func shareButton(in view: NSView) -> NSButton? {
            if let button = view as? NSButton,
               button.accessibilityIdentifier() == "overlayToast.shareButton",
               !button.isHiddenOrHasHiddenAncestor { return button }
            return view.subviews.lazy.compactMap { shareButton(in: $0) }.first
        }
        func drainUpdates() {
            let drained = expectation(description: "Toast updates delivered")
            DispatchQueue.main.async { drained.fulfill() }
            wait(for: [drained], timeout: 1)
        }

        let kioskOverlay = try XCTUnwrap(overlay(in: kiosk.view))
        let kioskModel = try XCTUnwrap(kioskOverlay.viewModel)
        OverlayToastCenter.shared.showHighlightLinkCopyConfirmation(url: url, in: state)
        drainUpdates()
        kiosk.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(kioskModel.genericToasts.first?.shareURLs, [url])
        XCTAssertEqual(kioskModel.genericToastTopOffset, 16)
        XCTAssertTrue(kioskOverlay.window === window)
        XCTAssertNotNil(shareButton(in: kioskOverlay))

        OverlayToastCenter.shared.showURLCopyConfirmation(copiedURLs: [url.absoluteString], in: state)
        drainUpdates()
        kiosk.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(kioskModel.genericToasts.first?.shareURLs, [url])
        XCTAssertNotNil(shareButton(in: kioskOverlay))

        let manager = SpaceManager(observeAccountChanges: false)
        let slot = SpaceWindowSlot(manager: manager, initialSpaceId: "peek")
        slot.ensureShell(initialFrame: window.frame)
        defer { slot.closeShellIfPresent() }
        let peekWindow = try XCTUnwrap(slot.shell?.window)
        let peekState = BrowserState(windowId: 987655, localStore: store,
                                     profileId: state.profileId, spaceId: "peek")
        let session = SpaceSessionWindowController(window: peekWindow, windowId: peekState.windowId,
            profileId: peekState.profileId, spaceId: "peek", account: store.account,
            slot: slot, browserState: peekState, dormant: true)
        slot.registerWindow(session, for: "peek")
        let content = session.mainSplitViewController.webContentContainerViewController.view
        let peek = PeekPanelController(
            browserState: peekState, parentWindow: peekWindow, anchorView: content,
            cardViewProvider: { content }, headerViewProvider: { nil }, originTracker: nil)
        defer { peek.dismiss() }
        let tab = PreviewTab(guid: 10, url: url.absoluteString, isActive: false, index: 0)
        peek.present(tab: tab, flyIn: false)
        let panel = try XCTUnwrap(content.subviews.compactMap { $0 as? PageOverlayView }.first)
        let peekOverlay = try XCTUnwrap(overlay(in: panel))
        let peekModel = try XCTUnwrap(peekOverlay.viewModel)
        XCTAssertFalse(peekModel.toastCenter === kioskModel.toastCenter)
        XCTAssertEqual(peekModel.genericToastTopOffset, 16)

        peek.showHighlightLinkCopyConfirmation(url: url, tabId: tab.guid)
        drainUpdates()
        peekWindow.contentView?.layoutSubtreeIfNeeded()
        let originalID = try XCTUnwrap(peekModel.genericToasts.first?.id)
        XCTAssertEqual(peekModel.genericToasts.first?.shareURLs, [url])
        XCTAssertNotNil(shareButton(in: peekOverlay))
        peek.showHighlightLinkCopyConfirmation(url: url, tabId: 999)
        XCTAssertEqual(peekModel.toastCenter.visibleToasts(for: peekState.windowId).first?.id, originalID)

        let nextTab = PreviewTab(guid: 11, url: url.absoluteString, isActive: false, index: 1)
        peek.present(tab: nextTab, flyIn: false)
        XCTAssertTrue(peekModel.toastCenter.visibleToasts(for: peekState.windowId).isEmpty)
        peek.showHighlightLinkCopyConfirmation(url: url, tabId: tab.guid)
        XCTAssertTrue(peekModel.toastCenter.visibleToasts(for: peekState.windowId).isEmpty)
        peek.showHighlightLinkCopyConfirmation(url: url, tabId: nextTab.guid)
        XCTAssertEqual(peekModel.toastCenter.visibleToasts(for: peekState.windowId).count, 1)
        peekModel.toastCenter.clearWindow(windowId: peekState.windowId)
        peek.showToast(id: UUID(), message: "Link copied", shareURLs: [url], duration: 4, tabId: tab.guid)
        XCTAssertTrue(peekModel.toastCenter.visibleToasts(for: peekState.windowId).isEmpty)
        peek.showToast(id: UUID(), message: "Link copied", shareURLs: [url], duration: 4, tabId: nextTab.guid)
        let linkToast = try XCTUnwrap(peekModel.toastCenter.visibleToasts(for: peekState.windowId).first)
        XCTAssertEqual(linkToast.placement, .topTrailing)
        XCTAssertEqual(linkToast.shareURLs, [url])
        drainUpdates()
        peekWindow.contentView?.layoutSubtreeIfNeeded()
        XCTAssertNotNil(shareButton(in: peekOverlay))
        let noticeID = UUID()
        XCTAssertTrue(peek.showToast(id: noticeID, message: "Image copied", shareURLs: [], duration: 4, tabId: nextTab.guid))
        peek.dismissToast(id: linkToast.id)
        XCTAssertEqual(peekModel.toastCenter.visibleToasts(for: peekState.windowId).first?.id, noticeID)
        drainUpdates()
        peekWindow.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(peekModel.genericToasts.first?.title, "Image copied")
        // The outgoing Share toast remains mounted until its removal animation finishes.
        let shareButtonRemoved = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in shareButton(in: peekOverlay) == nil }, object: nil)
        wait(for: [shareButtonRemoved], timeout: 2)
        peek.dismissToast(id: noticeID)
        XCTAssertTrue(peekModel.toastCenter.visibleToasts(for: peekState.windowId).isEmpty)
        peek.hide()
        peek.showToast(id: UUID(), message: "Link copied", shareURLs: [url], duration: 4, tabId: nextTab.guid)
        XCTAssertTrue(peekModel.toastCenter.visibleToasts(for: peekState.windowId).isEmpty)
        peek.showHighlightLinkCopyConfirmation(url: url, tabId: nextTab.guid)
        XCTAssertTrue(peekModel.toastCenter.visibleToasts(for: peekState.windowId).isEmpty)
        XCTAssertEqual(OverlayToastCenter.shared.visibleToasts(for: state.windowId).count, 1)
    }

    private final class ManualScheduler {
        private final class ScheduledAction {
            var isCancelled: Bool = false
            let action: () -> Void

            init(action: @escaping () -> Void) {
                self.action = action
            }
        }

        private var scheduledActions: [ScheduledAction] = []

        var scheduledCount: Int { scheduledActions.count }

        var pendingCount: Int {
            scheduledActions.filter { !$0.isCancelled }.count
        }

        func schedule(delay: TimeInterval, action: @escaping () -> Void) -> AnyCancellable {
            let scheduledAction = ScheduledAction(action: action)
            scheduledActions.append(scheduledAction)
            return AnyCancellable {
                scheduledAction.isCancelled = true
            }
        }

        func fireNext() {
            while !scheduledActions.isEmpty {
                let scheduledAction = scheduledActions.removeFirst()
                guard !scheduledAction.isCancelled else { continue }
                scheduledAction.action()
                return
            }
        }
    }

    @MainActor
    func testBrowserFullscreenHintButtonDismissesAndPersistsAcrossWindows() throws {
        let suite = "FullscreenHint.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let center = makeCenter(scheduler: ManualScheduler())
        let message = "To exit full screen, press and hold esc"
        let id = UUID()
        XCTAssertTrue(center.showBrowserFullscreenExitHint(
            message: message, keycap: "esc", id: id, windowId: 1, defaults: defaults))
        let toast = try XCTUnwrap(center.visibleToasts(for: 1).first)
        XCTAssertEqual(toast.id, id)
        XCTAssertEqual(toast.message, message)
        XCTAssertEqual(toast.messageKeycap, "esc")
        XCTAssertEqual(toast.placement, .topCenter)
        XCTAssertTrue(center.visibleToasts(for: 2).isEmpty)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 90),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: OverlayToastView(toast: toast, toastCenter: center))
        host.sizingOptions = []
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(host.fittingSize.height, 50, "The English hint should fit on one line")
        host.layoutSubtreeIfNeeded()

        // The hidden width probe also contains an NSButton. Only the visible
        // copy should receive a click through the hosting view.
        func actionButton(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.accessibilityIdentifier() == "overlayToast.action" {
                let center = NSPoint(x: button.bounds.midX, y: button.bounds.midY)
                if host.hitTest(button.convert(center, to: host.superview)) === button { return button }
            }
            return view.subviews.lazy.compactMap { actionButton(in: $0) }.first
        }
        let button = try XCTUnwrap(actionButton(in: host))
        XCTAssertEqual(button.title, Bundle.main.localizedString(forKey: "browser.fullscreenHint.dontShowAgain",
                                                                value: "Don't show again", table: nil))
        let rect = button.convert(button.bounds, to: host)
        XCTAssertTrue(host.bounds.contains(rect), "Button \(rect) outside host \(host.bounds)")
        button.performClick(nil)
        XCTAssertTrue(center.visibleToasts(for: 1).isEmpty)

        let next = makeCenter(scheduler: ManualScheduler())
        let reloaded = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertTrue(next.showBrowserFullscreenExitHint(
            message: message, keycap: "esc", id: UUID(), windowId: 2, defaults: reloaded))
        XCTAssertTrue(next.visibleToasts(for: 2).isEmpty)
        XCTAssertNotNil(next.show(title: "Other notice", in: .windowId(2)))
    }

    func testBrowserFullscreenHintCanReshowAfterTimeoutWithoutExtendingVisibleToast() throws {
        let suite = "FullscreenHint.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let scheduler = ManualScheduler()
        let center = makeCenter(scheduler: scheduler)
        let id = UUID()
        func requestHint() {
            XCTAssertTrue(center.showBrowserFullscreenExitHint(
                message: "To exit full screen, press and hold esc", keycap: "esc",
                id: id, windowId: 1, defaults: defaults))
        }

        requestHint()
        requestHint()
        XCTAssertEqual(scheduler.scheduledCount, 1)
        XCTAssertEqual(center.visibleToasts(for: 1).map(\.id), [id])
        scheduler.fireNext()
        XCTAssertTrue(center.visibleToasts(for: 1).isEmpty)
        requestHint()
        XCTAssertEqual(center.visibleToasts(for: 1).map(\.id), [id])
        let replacement = center.show(title: "Another toast", in: .windowId(1))
        XCTAssertFalse(center.dismiss(id: id))
        XCTAssertEqual(center.visibleToasts(for: 1).first?.id, replacement)
        requestHint()
        XCTAssertEqual(center.visibleToasts(for: 1).map(\.id), [id])
    }

    @MainActor
    func testBrowserFullscreenHintFitsLongerInstructionOnOneLine() throws {
        let suite = "FullscreenHint.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let center = makeCenter(scheduler: ManualScheduler())
        XCTAssertTrue(center.showBrowserFullscreenExitHint(
            message: "To exit full screen mode in this browser window, press and hold ⌃⌘F",
            keycap: "⌃⌘F", id: UUID(), windowId: 1, defaults: defaults))
        let toast = try XCTUnwrap(center.visibleToasts(for: 1).first)
        let host = NSHostingView(rootView: OverlayToastView(toast: toast, toastCenter: center))
        XCTAssertLessThanOrEqual(host.fittingSize.height, 50)
    }

    @MainActor
    func testContentFullscreenHintStaysAboveVideoAndOptsOutIndependently() throws {
        let suite = "ContentFullscreenHint.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: PhiPreferences.GeneralSettings.suppressBrowserFullscreenExitHint.rawValue)
        let window = NSWindow(contentRect: NSRect(x: 20, y: 40, width: 1000, height: 600),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let page = NSTextView(frame: window.contentView!.bounds)
        window.contentView?.addSubview(page)
        window.makeKeyAndOrderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(page))
        let message = "escape.example - To exit full screen, press esc"
        func present() throws -> () -> Void {
            try XCTUnwrap(ContentFullscreenHintPanel.present(
                over: window, message: message, keycap: "esc", defaults: defaults))
        }
        let hide = try present()
        let panel = try XCTUnwrap(window.childWindows?.compactMap { $0 as? ContentFullscreenHintPanel }.first)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertTrue(panel.isVisible)
        XCTAssertGreaterThan(panel.level.rawValue, NSWindow.Level.popUpMenu.rawValue)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertTrue(window.firstResponder === page)
        XCTAssertEqual(panel.frame.midX, window.frame.midX, accuracy: 1)
        XCTAssertTrue(window.frame.contains(panel.frame))
        let host = try XCTUnwrap(panel.contentView as? NSHostingView<OverlayToastView>)
        XCTAssertEqual(host.rootView.toast.message, message)
        XCTAssertEqual(host.rootView.toast.messageKeycap, "esc")
        hide()
        XCTAssertFalse(panel.isVisible)
        XCTAssertNil(panel.parent)

        let hideAgain = try present()
        let next = try XCTUnwrap(window.childWindows?.compactMap { $0 as? ContentFullscreenHintPanel }.first)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        let content = try XCTUnwrap(next.contentView)
        func visibleButton(_ view: NSView) -> NSButton? {
            if let button = view as? NSButton {
                let center = NSPoint(x: button.bounds.midX, y: button.bounds.midY)
                if content.hitTest(button.convert(center, to: content.superview)) === button { return button }
            }
            return view.subviews.lazy.compactMap { visibleButton($0) }.first
        }
        try XCTUnwrap(visibleButton(content)).performClick(nil)
        XCTAssertFalse(next.isVisible)
        XCTAssertTrue(window.firstResponder === page)
        hideAgain()
        defaults.set(false, forKey: PhiPreferences.GeneralSettings.suppressBrowserFullscreenExitHint.rawValue)
        let dismissSuppressed = try present()
        XCTAssertFalse(window.childWindows?.contains { $0 is ContentFullscreenHintPanel } == true)
        dismissSuppressed()
        XCTAssertTrue(defaults.bool(forKey: PhiPreferences.GeneralSettings.suppressContentFullscreenExitHint.rawValue))
    }

    func testBrowserFullscreenHintBridgeDeclinesMissingWindow() {
        XCTAssertTrue(PhiChromiumCoordinator.shared.responds(
            to: NSSelectorFromString("showContentFullscreenExitHint:message:keycap:")))
        XCTAssertNil(PhiChromiumCoordinator.shared.showContentFullscreenExitHint(
            -987654321, message: "example.com - Press esc", keycap: "esc"))
        XCTAssertTrue(PhiChromiumCoordinator.shared.responds(
            to: NSSelectorFromString("showBrowserFullscreenExitHint:toastId:message:keycap:")))
        XCTAssertFalse(PhiChromiumCoordinator.shared.showBrowserFullscreenExitHint(
            -987654321, toastId: UUID().uuidString, message: "Hold esc", keycap: "esc"))
    }

    func testToastCallbacksAreExposedToObjectiveC() {
        XCTAssertTrue(PhiChromiumCoordinator.shared.responds(
            to: NSSelectorFromString("showToast:windowId:toastId:message:shareURL:duration:")))
        XCTAssertTrue(PhiChromiumCoordinator.shared.responds(
            to: NSSelectorFromString("dismissToast:windowId:")))
    }

    func testExternalToastIDCannotDismissItsReplacement() throws {
        let scheduler = ManualScheduler()
        let center = makeCenter(scheduler: scheduler)
        let id = UUID()
        XCTAssertEqual(center.show(title: "Image copied", duration: 4, in: .windowId(1), id: id), id)
        let toast = try XCTUnwrap(center.visibleToasts(for: 1).first)
        XCTAssertEqual(toast.title, "Image copied")
        XCTAssertEqual(toast.duration, 4)
        XCTAssertTrue(toast.shareURLs.isEmpty)
        XCTAssertNil(toast.action)
        center.show(title: "New confirmation", in: .windowId(1))
        XCTAssertFalse(center.dismiss(id: id))
        XCTAssertEqual(center.visibleToasts(for: 1).first?.title, "New confirmation")
        XCTAssertEqual(scheduler.pendingCount, 1)
        scheduler.fireNext()
        XCTAssertTrue(center.visibleToasts(for: 1).isEmpty)
    }

    @MainActor
    func testToastBridgeDeclinesMissingWindow() {
        XCTAssertFalse(PhiChromiumCoordinator.shared.showToast(
            0, windowId: -987654321, toastId: UUID().uuidString,
            message: "Image copied", shareURL: "", duration: 4))
    }

    func testHighlightLinkCallbackIsExposedToObjectiveC() {
        // Chromium uses respondsToSelector before delivering this optional event.
        XCTAssertTrue(PhiChromiumCoordinator.shared.responds(
            to: NSSelectorFromString("linkToHighlightCopied:windowId:url:isShortLink:")))
    }

    @MainActor
    func testOverlayHitTestingReachesShareButtonAndPassesThroughEmptySpace() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory)
        let state = BrowserState(windowId: 7, localStore: store, isKioskWindow: true)
        let viewModel = OverlayToastViewModel(browserState: state)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        let root = OverlayToastViewController.BgView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        root.viewModel = viewModel
        window.contentView?.addSubview(root)
        let toast = OverlayToastItem(
            id: UUID(), title: "Link copied", message: nil, duration: 3,
            placement: .topCenter, shareURLs: [URL(string: "https://example.com/s/highlight")!]
        )
        let hostingView = NSHostingView(rootView: OverlayToastView(toast: toast))
        hostingView.frame = NSRect(x: 20, y: 120, width: 350, height: 60)
        root.addSubview(hostingView)
        hostingView.layoutSubtreeIfNeeded()

        func visibleShareButton(in view: NSView) -> NSButton? {
            if let button = view as? NSButton,
               button.accessibilityIdentifier() == "overlayToast.shareButton",
               !button.isHiddenOrHasHiddenAncestor {
                return button
            }
            return view.subviews.lazy.compactMap { visibleShareButton(in: $0) }.first
        }
        let button = try XCTUnwrap(visibleShareButton(in: hostingView))
        let buttonRect = button.convert(button.bounds, to: root)
        viewModel.hitTestFrames = [buttonRect.insetBy(dx: -10, dy: -10)]
        let localPoint = NSPoint(x: buttonRect.midX, y: buttonRect.midY)

        XCTAssertTrue(root.hitTest(root.convert(localPoint, to: root.superview)) === button)
        XCTAssertNil(root.hitTest(root.convert(NSPoint(x: 450, y: 20), to: root.superview)))

        root.setFrameOrigin(NSPoint(x: 40, y: 30))
        XCTAssertTrue(root.hitTest(root.convert(localPoint, to: root.superview)) === button)
        XCTAssertNotNil(button.target)
        XCTAssertNotNil(button.action)
    }

    func testReplacesVisibleToastForSameWindowAndPlacement() {
        let scheduler = ManualScheduler()
        let center = makeCenter(scheduler: scheduler)

        center.show(title: "First", duration: 2, placement: .topCenter, in: .windowId(1))
        center.show(title: "Second", duration: 2, placement: .topCenter, in: .windowId(1))

        XCTAssertEqual(center.visibleToasts(for: 1).map(\.title), ["Second"])
        XCTAssertEqual(scheduler.pendingCount, 1)

        scheduler.fireNext()

        XCTAssertTrue(center.visibleToasts(for: 1).isEmpty)
    }

    func testShareURLFollowsReplacementAndStaysScopedToItsWindow() throws {
        let scheduler = ManualScheduler()
        let center = makeCenter(scheduler: scheduler)
        let shortURL = try XCTUnwrap(URL(string: "https://example.com/s/highlight"))
        let fallbackURL = try XCTUnwrap(URL(string: "https://example.com/article#:~:text=Highlighted%20text"))

        center.show(title: "First link", shareURLs: [shortURL], in: .windowId(1))
        center.show(title: "Other window", shareURLs: [shortURL], in: .windowId(2))
        center.show(title: "Replacement link", shareURLs: [fallbackURL], in: .windowId(1))

        XCTAssertEqual(center.visibleToasts(for: 1).first?.shareURLs, [fallbackURL])
        XCTAssertEqual(center.visibleToasts(for: 2).first?.shareURLs, [shortURL])

        center.show(title: "Plain confirmation", in: .windowId(1))

        XCTAssertEqual(center.visibleToasts(for: 1).first?.shareURLs, [])
        XCTAssertEqual(center.visibleToasts(for: 2).first?.shareURLs, [shortURL])
    }

    func testMenuPausesOnlyItsToastAndDismissesImmediatelyAfterClosing() throws {
        let scheduler = ManualScheduler()
        let center = makeCenter(scheduler: scheduler)
        let id = try XCTUnwrap(center.show(title: "Sharing", in: .windowId(1)))
        center.show(title: "Other window", in: .windowId(2))

        center.pauseDismissal(id: id)
        scheduler.fireNext()
        scheduler.fireNext()

        XCTAssertEqual(center.visibleToasts(for: 1).first?.id, id)
        XCTAssertTrue(center.visibleToasts(for: 2).isEmpty)
        XCTAssertEqual(scheduler.pendingCount, 0)

        XCTAssertTrue(center.dismiss(id: id))
        XCTAssertTrue(center.visibleToasts(for: 1).isEmpty)
        XCTAssertEqual(scheduler.pendingCount, 0)
    }

    func testClosingMenuDoesNotDismissReplacementToastOrReviveClosedWindow() throws {
        let scheduler = ManualScheduler()
        let center = makeCenter(scheduler: scheduler)
        let oldID = try XCTUnwrap(center.show(title: "Sharing", in: .windowId(1)))
        center.pauseDismissal(id: oldID)
        let newID = try XCTUnwrap(center.show(title: "Replacement", in: .windowId(1)))

        XCTAssertFalse(center.dismiss(id: oldID))
        XCTAssertEqual(scheduler.pendingCount, 1)
        XCTAssertEqual(center.visibleToasts(for: 1).first?.id, newID)

        center.pauseDismissal(id: newID)
        center.clearWindow(windowId: 1)
        XCTAssertFalse(center.dismiss(id: newID))
        XCTAssertEqual(scheduler.pendingCount, 0)
        XCTAssertTrue(center.visibleToasts(for: 1).isEmpty)
    }

    func testIsolatesQueuesByWindow() {
        let scheduler = ManualScheduler()
        let center = makeCenter(scheduler: scheduler)

        center.show(title: "Window One", duration: 2, in: .windowId(1))
        center.show(title: "Window Two", duration: 2, in: .windowId(2))

        XCTAssertEqual(center.visibleToasts(for: 1).map(\.title), ["Window One"])
        XCTAssertEqual(center.visibleToasts(for: 2).map(\.title), ["Window Two"])

        scheduler.fireNext()

        XCTAssertTrue(center.visibleToasts(for: 1).isEmpty)
        XCTAssertEqual(center.visibleToasts(for: 2).map(\.title), ["Window Two"])
    }

    func testAllowsDifferentPlacementsInSameWindow() {
        let scheduler = ManualScheduler()
        let center = makeCenter(scheduler: scheduler)

        center.show(title: "Center", duration: 2, placement: .topCenter, in: .windowId(1))
        center.show(title: "Trailing", duration: 2, placement: .topTrailing, in: .windowId(1))

        XCTAssertEqual(center.visibleToasts(for: 1).map(\.title), ["Center", "Trailing"])
        XCTAssertEqual(scheduler.pendingCount, 2)
    }

    func testRoutesDefaultTargetToActiveWindow() {
        let scheduler = ManualScheduler()
        let center = makeCenter(
            scheduler: scheduler,
            resolver: { target in
                switch target {
                case .activeWindow:
                    return 7
                case .windowId(let windowId):
                    return windowId
                }
            }
        )

        center.show(title: "Active Window")

        XCTAssertEqual(center.visibleToasts(for: 7).map(\.title), ["Active Window"])
    }

    func testPublishesVisibleToastChanges() {
        let scheduler = ManualScheduler()
        let center = makeCenter(scheduler: scheduler)
        var publishedTitles: [[String]] = []
        let cancellable = center.visibleToastsPublisher(for: 1)
            .sink { toasts in
                publishedTitles.append(toasts.map(\.title))
            }

        center.show(title: "Published", duration: 2, in: .windowId(1))

        XCTAssertEqual(publishedTitles, [[], ["Published"]])

        scheduler.fireNext()

        XCTAssertEqual(publishedTitles, [[], ["Published"], []])
        cancellable.cancel()
    }

    func testPublishesReplacementForSameWindowAndPlacement() {
        let scheduler = ManualScheduler()
        let center = makeCenter(scheduler: scheduler)
        var publishedTitles: [[String]] = []
        let cancellable = center.visibleToastsPublisher(for: 1)
            .sink { toasts in
                publishedTitles.append(toasts.map(\.title))
            }

        center.show(title: "First", duration: 2, placement: .topCenter, in: .windowId(1))
        center.show(title: "Second", duration: 2, placement: .topCenter, in: .windowId(1))

        XCTAssertEqual(publishedTitles, [[], ["First"], ["Second"]])

        scheduler.fireNext()

        XCTAssertEqual(publishedTitles, [[], ["First"], ["Second"], []])
        cancellable.cancel()
    }

    func testGenericToastTopOffsetFollowsLayoutMode() {
        XCTAssertEqual(OverlayToastViewModel.genericToastTopOffset(for: .comfortable), CGFloat(88))
        XCTAssertEqual(OverlayToastViewModel.genericToastTopOffset(for: .performance), CGFloat(16))
        XCTAssertEqual(OverlayToastViewModel.genericToastTopOffset(for: .balanced), CGFloat(56))
    }

    private func makeCenter(
        scheduler: ManualScheduler,
        resolver: @escaping OverlayToastCenter.TargetResolver = { target in
            switch target {
            case .activeWindow:
                return nil
            case .windowId(let windowId):
                return windowId
            }
        }
    ) -> OverlayToastCenter {
        var ids = [
            UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
            UUID(uuidString: "00000000-0000-0000-0000-000000000003")!,
            UUID(uuidString: "00000000-0000-0000-0000-000000000004")!
        ]

        return OverlayToastCenter(
            targetResolver: resolver,
            scheduler: { delay, action in
                scheduler.schedule(delay: delay, action: action)
            },
            idFactory: { ids.removeFirst() }
        )
    }
}
