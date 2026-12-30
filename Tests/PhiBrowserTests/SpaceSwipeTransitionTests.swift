// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import SwiftData
import SwiftUI
import XCTest
@testable import Phi

@MainActor
final class SpaceSwipeTransitionTests: XCTestCase {
    private var account: Account!
    private var core: CoreBackedStore!
    /// The test's Space keys and the IDs that the core gave them.
    private var spaceIdsByKey: [String: String] = [:]
    private var directory: URL!
    private var manager: SpaceManager!
    private var slots: [SpaceWindowSlot] = []
    private var subscriptions = Set<AnyCancellable>()
    private var previousLayout: Any?
    private var previousBoundAccount: Any?
    private var nextWindowId = 123457000

    /// The ID that the core gave the Space of `key`; a key that was not seeded
    /// stands for itself (a Space the manager does not know).
    private func sid(_ key: String) -> String { spaceIdsByKey[key] ?? key }

    override func setUp() async throws {
        previousLayout = UserDefaults.standard.object(forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        previousBoundAccount = UserDefaults.standard.object(forKey: SpaceManager.lastBoundAccountUserIDKey)
        PhiPreferences.GeneralSettings.saveLayoutMode(.performance)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        core = try await CoreBackedStore.make()
        account = core.account
        // Seeded through the core (step T): the core gives each Space its ID.
        spaceIdsByKey = try await core.seedSpaces(["first", "second"], colorHex: "#123456", iconName: "circle")
        manager = SpaceManager(observeAccountChanges: false)
        manager.bind(to: core.account)
        try await CoreBackedStore.waitUntilShown(spaceIdsByKey.values, by: manager)
        await drain()
    }

    override func tearDown() async throws {
        subscriptions.removeAll()
        manager.discardSpacePrewarm()
        for slot in slots { slot.closeShellIfPresent() }
        slots.removeAll()
        await drain()
        manager = nil
        await core?.close()
        for url in [directory, account.userDataStorage].compactMap({ $0 }) {
            try? FileManager.default.removeItem(at: url)
        }
        account = nil
        UserDefaults.standard.set(previousLayout, forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        UserDefaults.standard.set(previousBoundAccount, forKey: SpaceManager.lastBoundAccountUserIDKey)
    }

    func testLeavingDockedCreateFormRestoresSourceThemeBeforeSwitch() async throws {
        for animated in [true, false] {
            let slot = try makeSlot(showing: "first", target: "second")
            let source = try XCTUnwrap(slot.visibleController)
            let sidebar = try XCTUnwrap(slot.shell?.split.sidebar)
            let context = source.browserState.themeContext
            let original = context.currentTheme
            sidebar.showCreateSpaceOverlay(initialProfileId: source.profileId)
            XCTAssertTrue(slot.isCreatingSpace)
            context.setTheme(Theme(id: "draft", name: "Draft", colorPalette: [:]))
            slot.activate(spaceId: "second", animated: animated, userInitiated: true)
            XCTAssertEqual(slot.isSwitchAnimationInFlight, animated)
            XCTAssertFalse(slot.isCreatingSpace)
            try await waitForSettle(slot)
            XCTAssertEqual(slot.visibleController?.spaceId, "second")
            XCTAssertFalse(slot.isCreatingSpace)
            XCTAssertEqual(context.currentTheme.id, original.id)
            XCTAssertTrue(sidebar.presentedPage?.state === slot.visibleController?.browserState)
        }
    }

    func testCaptureExcludesSharedChromeWhilePresentedSessionIsSlidingIn() async throws {
        let slot = try makeSlot(showing: "first", target: "second")
        let target = try XCTUnwrap(slot.windowController(for: "second"))
        let sidebar = try XCTUnwrap(slot.shell?.split.sidebar)
        let probe = SidebarCaptureProbe(frame: NSRect(x: 2, y: 2, width: 8, height: 8))
        sidebar.view.addSubview(probe)
        defer { probe.removeFromSuperview() }
        slot.activate(spaceId: "second", userInitiated: true)
        XCTAssertTrue(slot.isSwitchAnimationInFlight)
        XCTAssertTrue(target.isPresented)
        XCTAssertFalse(sidebar.presentedPage?.state === target.browserState)
        probe.wasDrawn = false
        XCTAssertNotNil(AgentSpaceRouter.renderWindow(of: target, webImage: nil))
        XCTAssertFalse(probe.wasDrawn)
        try await waitForSettle(slot)
        probe.wasDrawn = false
        XCTAssertNotNil(AgentSpaceRouter.renderWindow(of: target, webImage: nil))
        XCTAssertTrue(probe.wasDrawn)
    }

    private func wheel(x: Int32 = 0, y: Int32 = 0, flags: CGEventFlags = .maskShift,
                       phase: CGScrollPhase? = nil, momentum: CGMomentumScrollPhase = .none) throws -> NSEvent {
        let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line,
                                      wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0))
        cg.flags = flags
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
        cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum.rawValue))
        return try XCTUnwrap(NSEvent(cgEvent: cg))
    }

    private func centerInWindow(_ view: NSView) -> NSPoint {
        view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
    }

    func testShiftWheelOverTabListStepsInBothDirectionsWithoutWrapping() async throws {
        let slot = try makeSlot(showing: "first", target: "second")
        let window = try XCTUnwrap(slot.shell?.window)
        let page = try XCTUnwrap(slot.visibleController?.mainSplitViewController.sidebarPage)
        let point = centerInWindow(try XCTUnwrap(page.spaceSwitchBandViews.last))
        XCTAssertTrue(window.routeShiftWheelToSpaces(try wheel(y: 1), at: point))
        XCTAssertEqual(slot.activeSpaceId, "first")
        XCTAssertTrue(window.routeShiftWheelToSpaces(try wheel(y: -3), at: point))
        XCTAssertTrue(slot.isSwitchAnimationInFlight)
        XCTAssertTrue(window.routeShiftWheelToSpaces(try wheel(y: 1), at: point),
                      "Additional wheel events should be consumed while the switch settles")
        try await waitForSettle(slot)
        XCTAssertEqual(slot.activeSpaceId, "second")
        XCTAssertTrue(window.routeShiftWheelToSpaces(try wheel(x: -1), at: point))
        XCTAssertEqual(slot.activeSpaceId, "second")
        XCTAssertTrue(window.routeShiftWheelToSpaces(try wheel(x: 1), at: point))
        try await waitForSettle(slot)
        XCTAssertEqual(slot.activeSpaceId, "first")
    }

    func testShiftWheelAtEdgeKeepsTheOriginalBounce() throws {
        let slot = try makeSlot(showing: "first", target: "second")
        let window = try XCTUnwrap(slot.shell?.window)
        let page = try XCTUnwrap(slot.visibleController?.mainSplitViewController.sidebarPage)
        let list = try XCTUnwrap(page.spaceSwitchBandViews.last)
        let point = centerInWindow(list)
        XCTAssertTrue(window.routeShiftWheelToSpaces(try wheel(y: 1), at: point))
        let layer = try XCTUnwrap(list.layer)
        let bounce = try XCTUnwrap(layer.animation(forKey: "spaceSwitchEdgeBounce"))
        XCTAssertTrue(window.routeShiftWheelToSpaces(try wheel(y: 1), at: point))
        XCTAssertTrue(layer.animation(forKey: "spaceSwitchEdgeBounce") === bounce)
        XCTAssertEqual(slot.activeSpaceId, "first")
    }

    func testShiftWheelLeavesMediaCardsAloneInBothSidebars() throws {
        let slot = try makeSlot(showing: "first", target: "second")
        let window = try XCTUnwrap(slot.shell?.window)
        let split = try XCTUnwrap(slot.shell?.split)
        func checkCard(in sidebar: NSView) throws {
            let card = SidebarMediaHostingView(rootView: Text(verbatim: "Media"))
            card.frame = NSRect(x: sidebar.bounds.midX - 60, y: sidebar.bounds.midY - 20, width: 120, height: 40)
            sidebar.addSubview(card)
            let point = centerInWindow(card)
            XCTAssertFalse(window.routeShiftWheelToSpaces(try wheel(y: -1), at: point))
            XCTAssertEqual(slot.activeSpaceId, "first")
            card.removeFromSuperview()
            XCTAssertTrue(window.routeShiftWheelToSpaces(try wheel(y: 1), at: point),
                          "The same point should route to the sidebar without the card")
        }
        try checkCard(in: XCTUnwrap(split.sidebar?.view))
        split.setSidebarCollapsed(true, animated: false)
        split.floatingSidebarHost.showFloatingSidebar()
        split.view.layoutSubtreeIfNeeded()
        try checkCard(in: XCTUnwrap(split.floatingSidebarHost.floatingSidebarViewController?.view))
    }

    func testShiftWheelLeavesPageOtherModifiersGesturesAndCreationAlone() throws {
        let slot = try makeSlot(showing: "first", target: "second")
        let window = try XCTUnwrap(slot.shell?.window)
        let split = try XCTUnwrap(slot.visibleController?.mainSplitViewController)
        let point = centerInWindow(split.sidebarPage.view)
        let page = centerInWindow(split.webContentContainerViewController.view)
        XCTAssertFalse(window.routeShiftWheelToSpaces(try wheel(y: -1), at: page))
        for event in try [wheel(y: -1, flags: []), wheel(x: -1, flags: []), wheel(),
                          wheel(y: -1, flags: [.maskShift, .maskCommand]),
                          wheel(x: -1, phase: .changed), wheel(x: -1, momentum: .continuous)] {
            XCTAssertFalse(window.routeShiftWheelToSpaces(event, at: point))
        }
        let sidebar = try XCTUnwrap(slot.shell?.split.sidebar)
        sidebar.showCreateSpaceOverlay(initialProfileId: "Default")
        XCTAssertTrue(slot.isCreatingSpace)
        XCTAssertFalse(window.routeShiftWheelToSpaces(try wheel(y: -1), at: point))
        XCTAssertEqual(slot.activeSpaceId, "first")
    }

    func testShiftWheelOverFloatingSidebarSwitchesSpace() async throws {
        let slot = try makeSlot(showing: "first", target: "second")
        let window = try XCTUnwrap(slot.shell?.window)
        let split = try XCTUnwrap(slot.shell?.split)
        split.setSidebarCollapsed(true, animated: false)
        split.floatingSidebarHost.showFloatingSidebar()
        split.view.layoutSubtreeIfNeeded()
        let panel = try XCTUnwrap(split.floatingSidebarHost.floatingSidebarViewController)
        XCTAssertTrue(window.routeShiftWheelToSpaces(try wheel(y: -1), at: centerInWindow(panel.view)))
        try await waitForSettle(slot)
        XCTAssertEqual(slot.activeSpaceId, "second")
    }

    func testShiftWheelOverTraditionalTabStripSwitchesSpace() async throws {
        PhiPreferences.GeneralSettings.saveLayoutMode(.comfortable)
        let slot = try makeSlot(showing: "first", target: "second")
        let window = try XCTUnwrap(slot.shell?.window)
        let source = try XCTUnwrap(slot.visibleController)
        let strip = try XCTUnwrap(source.mainSplitViewController.webContentContainerViewController.tabStripView)
        await drain()
        window.contentView?.layoutSubtreeIfNeeded()
        // Empty titlebar space checks NSApp.currentEvent. Check that rule
        // explicitly, then route the synthetic event over a real tab.
        let event = try wheel(x: -1)
        let bar = try XCTUnwrap(strip.superview as? TabStripBarView)
        XCTAssertTrue(bar.shouldConsumeHitTest(for: event))
        let tab = try XCTUnwrap(strip.tabFrame(for: source.browserState.tabs.first, in: strip))
        let point = strip.convert(NSPoint(x: tab.midX, y: tab.midY), to: nil)
        XCTAssertTrue(window.routeShiftWheelToSpaces(event, at: point))
        try await waitForSettle(slot)
        XCTAssertEqual(slot.activeSpaceId, "second")
    }

    func testDockedPreviewTracksDistanceAndCancellationRestoresSource() async throws {
        let slot = try makeSlot(showing: sid("first"), target: sid("second"))
        let source = try XCTUnwrap(slot.visibleController)
        let target = try XCTUnwrap(slot.windowController(for: sid("second")))
        let surface = source.mainSplitViewController.sidebarPage
        let width = surface.spaceSwitchBandFrame.width - 8
        XCTAssertTrue(slot.handleSpaceSwipe(.update(distance: -width / 2, velocity: 0, began: true)))
        XCTAssertTrue(slot.isSwitchAnimationInFlight)
        XCTAssertEqual(slot.activeSpaceId, sid("first"))
        XCTAssertTrue(slot.visibleController === source)
        XCTAssertTrue(source.isPresented)
        XCTAssertFalse(target.isPresented)
        XCTAssertTrue(target.mainSplitViewController.view.isHidden, "Sidebar preview must not reveal the target page")
        let layer = try XCTUnwrap(surface.spaceSwitchBandViews.last?.layer)
        let expected = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : -width / 2
        XCTAssertEqual(layer.transform.m41, expected, accuracy: 1)
        XCTAssertNil(layer.animation(forKey: "phi.hostedBandSlide"), "Fingers down must not start a timed animation")
        await drain()
        let held = try XCTUnwrap(layer.animation(forKey: "phi.hostedBandSwipePosition") as? CABasicAnimation)
        XCTAssertEqual(try XCTUnwrap(held.fromValue as? CGFloat), expected, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(held.toValue as? CGFloat), expected, accuracy: 1,
                       "Progress must stay where the fingers stopped even when AppKit relays out the rows")
        slot.handleSpaceSwipe(.update(distance: -width / 4, velocity: 0, began: false))
        XCTAssertEqual(layer.transform.m41, expected / 2, accuracy: 1)
        slot.handleSpaceSwipe(.end(distance: -width / 4, velocity: 0, cancelled: true))
        try await waitForSettle(slot)
        XCTAssertTrue(slot.visibleController === source)
        XCTAssertEqual(layer.transform.m41, 0, accuracy: 0.01)
        XCTAssertNil(layer.animation(forKey: "phi.hostedBandSwipePosition"))
        XCTAssertTrue(target.mainSplitViewController.sidebarPage.view.isHidden)
    }

    func testReleaseCommitsOnceAfterSettling() async throws {
        let slot = try makeSlot(showing: sid("first"), target: sid("second"))
        var changes: [String?] = []
        slot.$activeSpaceId.dropFirst().sink { changes.append($0) }.store(in: &subscriptions)
        slot.handleSpaceSwipe(.update(distance: -150, velocity: 0, began: true))
        XCTAssertTrue(changes.isEmpty)
        slot.handleSpaceSwipe(.end(distance: -150, velocity: 0, cancelled: false))
        try await waitForSettle(slot)
        XCTAssertEqual(slot.visibleController?.spaceId, sid("second"))
        XCTAssertEqual(changes.compactMap { $0 }, [sid("second")])
        let target = try XCTUnwrap(slot.visibleController)
        for view in target.mainSplitViewController.sidebarPage.spaceSwitchBandViews {
            XCTAssertNil(view.layer?.animation(forKey: "phi.hostedBandSlide"), "Landing must not replay the normal switch")
            XCTAssertNil(view.layer?.animation(forKey: "phi.hostedBandSwipePosition"))
        }
        slot.handleSpaceSwipe(.consumed)
        XCTAssertEqual(changes.compactMap { $0 }, [sid("second")])
    }

    func testDockedSwipeCommitActivatesMediaWithoutAnotherLayout() async throws {
        try await assertSwipeCommitActivatesMedia(kind: .docked)
    }

    func testFloatingSwipeCommitActivatesMediaWithoutAnotherLayout() async throws {
        try await assertSwipeCommitActivatesMedia(kind: .floating)
    }

    func testEdgeResistanceNeverCommits() async throws {
        let slot = try makeSlot(showing: sid("first"), target: sid("second"))
        let source = try XCTUnwrap(slot.visibleController)
        slot.handleSpaceSwipe(.update(distance: 500, velocity: 0, began: true))
        XCTAssertTrue(slot.isSwitchAnimationInFlight)
        let layer = try XCTUnwrap(source.mainSplitViewController.sidebarPage.spaceSwitchBandViews.last?.layer)
        XCTAssertLessThan(layer.transform.m41, 60)
        slot.handleSpaceSwipe(.end(distance: 500, velocity: 2000, cancelled: false))
        try await waitForSettle(slot)
        XCTAssertTrue(slot.visibleController === source)
        XCTAssertEqual(layer.transform.m41, 0, accuracy: 0.01)
    }

    func testDirectionReversalAndWindowResizeCancelCleanly() throws {
        let slot = try makeSlot(showing: sid("first"), target: sid("second"))
        slot.handleSpaceSwipe(.update(distance: -80, velocity: 0, began: true))
        slot.handleSpaceSwipe(.update(distance: 20, velocity: 0, began: false))
        XCTAssertTrue(slot.windowController(for: sid("second"))!.mainSplitViewController.sidebarPage.view.isHidden)
        NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: slot.shell!.window)
        XCTAssertFalse(slot.isSwitchAnimationInFlight)
        XCTAssertEqual(slot.activeSpaceId, sid("first"))
    }

    func testFloatingSidebarRemainsOpenAndReturnsToSourceOnCancel() async throws {
        let slot = try makeSlot(showing: sid("first"), target: sid("second"))
        let source = try XCTUnwrap(slot.visibleController)
        let split = try XCTUnwrap(slot.shell?.split)
        split.setSidebarCollapsed(true, animated: false)
        split.floatingSidebarHost.showFloatingSidebar()
        slot.handleSpaceSwipe(.update(distance: -80, velocity: 0, began: true))
        XCTAssertTrue(slot.isSwitchAnimationInFlight)
        XCTAssertTrue(split.floatingSidebarHost.isVisible)
        slot.handleSpaceSwipe(.end(distance: -80, velocity: 0, cancelled: true))
        try await waitForSettle(slot)
        XCTAssertTrue(split.floatingSidebarHost.floatingSidebarViewController?.presentedPage
            === source.mainSplitViewController.floatingSidebarPage)
        XCTAssertTrue(split.isSidebarCollapsed)
    }

    func testTraditionalPreviewRestoresPageOnCancel() async throws {
        PhiPreferences.GeneralSettings.saveLayoutMode(.comfortable)
        let slot = try makeSlot(showing: sid("first"), target: sid("second"))
        let source = try XCTUnwrap(slot.visibleController)
        let target = try XCTUnwrap(slot.windowController(for: sid("second")))
        slot.handleSpaceSwipe(.update(distance: -100, velocity: 0, began: true))
        XCTAssertTrue(slot.isSwitchAnimationInFlight)
        XCTAssertEqual(slot.activeSpaceId, sid("first"))
        XCTAssertFalse(target.mainSplitViewController.view.isHidden)
        slot.handleSpaceSwipe(.end(distance: -100, velocity: 0, cancelled: true))
        try await waitForSettle(slot)
        XCTAssertTrue(target.mainSplitViewController.view.isHidden)
        XCTAssertFalse(source.mainSplitViewController.view.isHidden)
        XCTAssertEqual(source.mainSplitViewController.view.layer?.transform.m41 ?? 0, 0, accuracy: 0.01)
    }

    func testProgrammaticActivationCancelsPreviewBeforePresenting() throws {
        let slot = try makeSlot(showing: sid("first"), target: sid("second"))
        slot.handleSpaceSwipe(.update(distance: -80, velocity: 0, began: true))
        XCTAssertTrue(slot.isSwitchAnimationInFlight)
        slot.activate(spaceId: sid("second"), animated: false)
        XCTAssertFalse(slot.isSwitchAnimationInFlight)
        XCTAssertEqual(slot.visibleController?.spaceId, sid("second"))
        XCTAssertEqual(slot.activeSpaceId, sid("second"))
    }

    func testEvictingPreviewTargetRestoresSource() throws {
        let slot = try makeSlot(showing: sid("first"), target: sid("second"))
        slot.handleSpaceSwipe(.update(distance: -80, velocity: 0, began: true))
        XCTAssertTrue(slot.isSwitchAnimationInFlight)
        slot.evictWindow(for: sid("second"))
        XCTAssertFalse(slot.isSwitchAnimationInFlight)
        XCTAssertEqual(slot.activeSpaceId, "first")
        XCTAssertFalse(slot.visibleController!.mainSplitViewController.sidebarPage.view.isHidden)
    }

    func testGoingBackMidSlideTurnsTheDockedSlideAround() async throws {
        try await assertGoingBackTurnsTheSlideAround(floating: false)
    }

    func testGoingBackMidSlideTurnsTheFloatingSlideAround() async throws {
        try await assertGoingBackTurnsTheSlideAround(floating: true)
    }

    func testASwipeUnderTheFingersStillDropsOtherSwitches() throws {
        let slot = try makeSlot(showing: "first", target: "second")
        slot.handleSpaceSwipe(.update(distance: -80, velocity: 0, began: true))
        var dropped = false
        slot.activate(spaceId: "second", userInitiated: true, onActivationFailed: { dropped = true })
        XCTAssertTrue(dropped)
        XCTAssertEqual(slot.activeSpaceId, "first")
        XCTAssertTrue(slot.isSwitchAnimationInFlight)
    }

    func testDifferentWindowsTrackTheirOwnSwipe() throws {
        let first = try makeSlot(showing: sid("first"), target: sid("second"))
        let second = try makeSlot(showing: sid("first"), target: sid("second"))
        first.handleSpaceSwipe(.update(distance: -60, velocity: 0, began: true))
        XCTAssertTrue(first.isSwitchAnimationInFlight)
        XCTAssertFalse(second.isSwitchAnimationInFlight)
        second.handleSpaceSwipe(.update(distance: -120, velocity: 0, began: true))
        NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: first.shell!.window)
        XCTAssertFalse(first.isSwitchAnimationInFlight)
        XCTAssertTrue(second.isSwitchAnimationInFlight)
        XCTAssertEqual(second.activeSpaceId, sid("first"))
    }

    func testChipFollowsSwipeAndReversalWhileTheSourceStaysActive() throws {
        let slot = try makeSlot(showing: sid("first"), target: sid("second"))
        let strip = try makeStandaloneStrip(slot: slot)
        defer { strip.window.close() }
        let first = try strip.pipFrame(sid("first"))
        let second = try strip.pipFrame(sid("second"))
        XCTAssertEqual(try strip.chipFrame().midX, first.midX, accuracy: 0.001)
        for progress in [CGFloat(0.25), 0.5, 1, 0.5, 0] {
            strip.row.setSwipeSelection(source: sid("first"), target: sid("second"), progress: progress)
            XCTAssertEqual(try strip.chipFrame().midX - first.midX, (second.midX - first.midX) * progress,
                           accuracy: 0.001,
                           "The chip must track progress, including reversal, while the source stays active")
            XCTAssertFalse(strip.row.snapshot.isChipSliding, "A swipe moves the chip directly")
            XCTAssertEqual(slot.activeSpaceId, sid("first"))
        }
        strip.row.clearSwipeSelection()
        XCTAssertEqual(try strip.chipFrame().midX, first.midX, accuracy: 0.001)
    }

    func testSwitchSlidesTheChipOnTheRowOnScreen() throws {
        let slot = try makeSlot(showing: sid("first"), target: sid("second"))
        let strip = try makeStandaloneStrip(slot: slot)
        defer { strip.window.close() }
        slot.activate(spaceId: sid("second"), animated: false)

        XCTAssertEqual(try strip.chipFrame().midX, try strip.pipFrame(sid("second")).midX, accuracy: 0.001,
                       "The chip's model lands on the target in the turn that switches")
        XCTAssertTrue(strip.row.snapshot.isChipSliding, "Core Animation carries the travel")
    }

    func testSwitchInsideATransactionWithActionsOffLandsAtRest() throws {
        let slot = try makeSlot(showing: sid("first"), target: sid("second"))
        let strip = try makeStandaloneStrip(slot: slot)
        defer { strip.window.close() }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        slot.activate(spaceId: sid("second"), animated: false)
        CATransaction.commit()

        XCTAssertEqual(try strip.chipFrame().midX, try strip.pipFrame(sid("second")).midX, accuracy: 0.001)
        XCTAssertFalse(strip.row.snapshot.isChipSliding,
                       "A swipe landing where its preview already travelled must not replay the motion")
    }

    func testHiddenRowCatchesUpAtRestWhenShown() async throws {
        let slot = try makeSlot(showing: sid("first"), target: sid("second"))
        let strip = try makeStandaloneStrip(slot: slot)
        defer { strip.window.close() }
        let first = try strip.pipFrame(sid("first"))
        strip.container.isHidden = true
        slot.activate(spaceId: sid("second"), animated: false)
        await drain()
        XCTAssertEqual(try strip.chipFrame().midX, first.midX, accuracy: 0.001,
                       "A hidden row does no work for a switch")

        strip.container.isHidden = false
        XCTAssertEqual(try strip.chipFrame().midX, try strip.pipFrame(sid("second")).midX, accuracy: 0.001)
        XCTAssertFalse(strip.row.snapshot.isChipSliding,
                       "A row shown again must be at rest on the switch it missed, not replay it")
    }

    func testOnlyTheShownRowOfThePresentedSpaceAnswersAnIconPickerRequest() async throws {
        let slot = try makeSlot(showing: sid("first"), target: sid("second"))
        let presented = try XCTUnwrap(slot.windowController(for: sid("first")))
        let strip = try makeStandaloneStrip(slot: slot, owner: presented)
        defer { strip.window.close() }
        slot.requestIconPicker()
        XCTAssertTrue(strip.row.snapshot.hasIconPicker, "The row on screen answers the request")
        strip.container.isHidden = true
        XCTAssertFalse(strip.row.snapshot.hasIconPicker, "Hiding the row takes its picker down")

        slot.requestIconPicker()
        XCTAssertFalse(strip.row.snapshot.hasIconPicker, "A hidden row does not answer")
        strip.container.isHidden = false
        await drain()
        XCTAssertFalse(strip.row.snapshot.hasIconPicker, "A request missed while hidden must not open on reveal")

        let other = try XCTUnwrap(slot.windowController(for: sid("second")))
        let resident = try makeStandaloneStrip(slot: slot, owner: other)
        defer { resident.window.close() }
        slot.requestIconPicker()
        XCTAssertFalse(resident.row.snapshot.hasIconPicker, "Another Space's row leaves the request alone")
        strip.container.isHidden = true
    }

    func testHeldSelectionStaysOnTheSourceUntilItsOwnSwitchReleasesIt() throws {
        let slot = try makeSlot(showing: sid("first"), target: sid("second"))
        let strip = try makeStandaloneStrip(slot: slot)
        defer { strip.window.close() }
        let first = try strip.pipFrame(sid("first"))
        strip.row.holdSelection(on: sid("first"), until: sid("second"))
        slot.activate(spaceId: sid("second"), animated: false)
        XCTAssertEqual(try strip.chipFrame().midX, first.midX, accuracy: 0.001,
                       "The source stays selected while the new Space is prepared")

        strip.row.releaseHeldSelection(for: "another")
        XCTAssertEqual(try strip.chipFrame().midX, first.midX, accuracy: 0.001,
                       "Another switch cannot release this hold")

        // The band releases the hold while it sets up its own motion, with actions off.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        strip.row.releaseHeldSelection(for: sid("second"), duration: 0.15)
        CATransaction.commit()
        XCTAssertEqual(try strip.chipFrame().midX, try strip.pipFrame(sid("second")).midX, accuracy: 0.001)
        XCTAssertTrue(strip.row.snapshot.isChipSliding, "The band's clock carries the chip to the target")
    }

    func testHeldSelectionOfAFailedSwitchSettlesAtRest() throws {
        let slot = try makeSlot(showing: sid("first"), target: sid("second"))
        let strip = try makeStandaloneStrip(slot: slot)
        defer { strip.window.close() }
        strip.row.holdSelection(on: sid("first"), until: sid("second"))
        strip.row.releaseHeldSelection(for: sid("second"))

        XCTAssertEqual(try strip.chipFrame().midX, try strip.pipFrame(sid("first")).midX, accuracy: 0.001)
        XCTAssertFalse(strip.row.snapshot.isChipSliding)
        XCTAssertEqual(strip.selectedPipIds(), [sid("first")])
    }

    func testHeldSelectionForcedToSettleLandsOnTheTargetAtRest() throws {
        let slot = try makeSlot(showing: sid("first"), target: sid("second"))
        let strip = try makeStandaloneStrip(slot: slot)
        defer { strip.window.close() }
        strip.row.holdSelection(on: sid("first"), until: sid("second"))
        slot.activate(spaceId: sid("second"), animated: false)
        XCTAssertEqual(strip.selectedPipIds(), [sid("first")])
        strip.row.releaseHeldSelection(for: sid("second"))

        XCTAssertEqual(try strip.chipFrame().midX, try strip.pipFrame(sid("second")).midX, accuracy: 0.001)
        XCTAssertFalse(strip.row.snapshot.isChipSliding)
        XCTAssertEqual(strip.selectedPipIds(), [sid("second")], "Accessibility follows the chip")
    }

    private func addOverflowSpaces() {
        for id in ["third", "fourth", "fifth", "sixth"] {
            XCTAssertEqual(manager.createSpace(name: id, colorHex: "#123456", iconName: "circle",
                                               profileId: "Default", makeDefaultActive: false, spaceId: id), id)
        }
    }

    private func makeBottomStrip(slot: SpaceWindowSlot, width: CGFloat) async throws
        -> (NSWindow, SidebarSpaceSwitcherView, SpacesStripReorderView) {
        let row = SidebarSpaceSwitcherView(manager: manager, slot: slot, resolveOwnerController: { nil })
        let frame = NSRect(x: 0, y: 0, width: width, height: SpacesStripRowView.height)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = row
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderFront(nil)
        row.layoutSubtreeIfNeeded()
        await drain()
        return (window, row, try XCTUnwrap(row.subviews.first as? SpacesStripReorderView))
    }

    private func rightClick(in window: NSWindow, at point: NSPoint) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                                         timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                         eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private func movePointer(over item: NSView, in row: NSView) throws {
        let window = try XCTUnwrap(row.window)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: centerInWindow(item),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 0, pressure: 0))
        row.mouseMoved(with: event)
    }

    private func assertPipMenu(_ menu: NSMenu) throws {
        func title(_ key: String, _ fallback: String) -> String {
            Bundle.main.localizedString(forKey: key, value: fallback, table: nil)
        }
        menu.update()
        XCTAssertEqual(menu.items.map { $0.isSeparatorItem ? nil : $0.title }, [
            title("app.activeSpaceContextMenu.renameSpaceAction", "Rename Space…"),
            title("app.tabAreaMenu.changeIcon", "Change Space Icon…"),
            title("app.activeSpaceContextMenu.themeSubmenuTitle", "Edit Theme…"),
            title("app.activeSpaceContextMenu.profileSubmenuTitle", "Change Profile"),
            nil, title("common.tabAreaContextMenu.newBookmarkFolderAction", "New Folder"),
            nil, title("app.activeSpaceContextMenu.deleteSpaceAction", "Delete Space…")
        ])
        let profiles = try XCTUnwrap(menu.item(at: 3)?.submenu)
        profiles.update()
        XCTAssertEqual(profiles.items.map(\.title), ProfileManager.shared.userAssignableProfiles.map(\.displayName))
        XCTAssertTrue(menu.items.filter { !$0.isSeparatorItem }.allSatisfy(\.isEnabled))
    }

    func testHeaderPipMenuKeepsHoverOnClickedSpaceUntilClose() throws {
        let slot = try makeSlot(showing: "first", target: "second")
        let strip = try makeStandaloneStrip(slot: slot)
        defer { strip.window.close() }
        let first = try XCTUnwrap(strip.pips.first { $0.spaceId == "first" })
        let second = try XCTUnwrap(strip.pips.first { $0.spaceId == "second" })
        try movePointer(over: second, in: strip.row)
        XCTAssertTrue(second.showsHoverWash)
        let event = try rightClick(in: strip.window, at: centerInWindow(second))
        let menu = try XCTUnwrap(strip.row.menu(for: event))
        XCTAssertTrue(second.showsHoverWash)
        menu.delegate?.menuWillOpen?(menu)
        try movePointer(over: first, in: strip.row)
        XCTAssertTrue(second.showsHoverWash)
        XCTAssertEqual(strip.selectedPipIds(), ["first"])
        menu.delegate?.menuDidClose?(menu)
        XCTAssertFalse(second.showsHoverWash, "The real pointer is outside the offscreen row")
    }

    func testBottomPipMenuKeepsIconHoverAndDotExpansionUntilClose() async throws {
        let slot = try makeSlot(showing: "first", target: "second")
        addOverflowSpaces()
        for width: CGFloat in [220, 100] {
            let (window, row, viewport) = try await makeBottomStrip(slot: slot, width: width)
            defer { window.close() }
            let first = viewport.subviews[0]
            let second = viewport.subviews[1]
            let frames = viewport.subviews.map(\.frame)
            func opacities() -> [[Float]] {
                viewport.subviews.map { $0.layer?.sublayers?.map(\.opacity) ?? [] }
            }
            let resting = opacities()
            try movePointer(over: second, in: row)
            let hovered = opacities()
            XCTAssertNotEqual(resting, hovered)
            try movePointer(over: first, in: row)
            let event = try rightClick(in: window, at: centerInWindow(second))
            let menu = try XCTUnwrap(row.menu(for: event))
            menu.delegate?.menuWillOpen?(menu)
            try movePointer(over: first, in: row)
            XCTAssertEqual(opacities(), hovered)
            XCTAssertEqual(viewport.subviews.map(\.frame), frames)
            XCTAssertEqual(slot.activeSpaceId, "first")
            menu.delegate?.menuDidClose?(menu)
            XCTAssertEqual(opacities(), resting)
        }
    }

    func testHeaderPipMenuTargetsTheClickedSpaceWithoutSwitching() async throws {
        let slot = try makeSlot(showing: "first", target: "second")
        let strip = try makeStandaloneStrip(slot: slot)
        defer { strip.window.close() }
        let frame = try strip.pipFrame("second")
        let point = strip.row.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
        let event = try rightClick(in: strip.window, at: point)
        let menu = try XCTUnwrap(strip.row.menu(for: event))
        try assertPipMenu(menu)
        XCTAssertEqual(slot.activeSpaceId, "first")
        let shown = expectation(description: "The icon picker opens for the clicked pip")
        var picker: IconPicker?
        NotificationCenter.default.publisher(for: NSPopover.didShowNotification)
            .compactMap { ($0.object as? NSPopover)?.contentViewController as? NSHostingController<IconPicker> }
            .prefix(1).sink { controller in
                picker = controller.rootView
                shown.fulfill()
            }.store(in: &subscriptions)
        menu.performActionForItem(at: 1)
        await fulfillment(of: [shown], timeout: 5)
        try XCTUnwrap(picker).onSelect(.defaultSelection)
        await account.localStorage.performBackgroundWriteAndWait { _ in }
        XCTAssertEqual(manager.spaces.map(\.iconName),
                       ["circle", IconPickerSelection.defaultSelection.storageValue])
        XCTAssertEqual(slot.activeSpaceId, "first")
        strip.row.isHidden = true
        strip.row.isHidden = false
        slot.isCreatingSpace = true
        XCTAssertNil(strip.row.menu(for: event))
        menu.performActionForItem(at: 1)
        XCTAssertFalse(strip.row.snapshot.hasIconPicker, "An old menu cannot edit the read-only strip")
    }

    func testPipThemeEditorOpensAfterSwitchAndReopensInPlaceForActiveSpace() async throws {
        let slot = try makeSlot(showing: "first", target: "second")
        let target = try XCTUnwrap(slot.windowController(for: "second"))
        let strip = try makeStandaloneStrip(slot: slot)
        defer { strip.window.close() }
        let second = try XCTUnwrap(strip.pips.first { $0.spaceId == "second" })
        let (window, row, viewport) = try await makeBottomStrip(slot: slot, width: 220)
        defer { window.close() }

        func editTheme(in source: NSView, item: NSView, expectsSwitch: Bool) async throws {
            let event = try rightClick(in: XCTUnwrap(source.window), at: centerInWindow(item))
            let menu = try XCTUnwrap(source.menu(for: event))
            let shown = expectation(description: "The theme editor opens on the presented Space")
            var editor: NSWindow?
            NotificationCenter.default.publisher(for: .spaceThemeEditorDidShow)
                .compactMap { $0.object as? NSWindow }
                .prefix(1).sink { panel in
                    editor = panel
                    XCTAssertTrue(panel.parent === target.window)
                    XCTAssertTrue(slot.visibleController === target)
                    XCTAssertFalse(slot.isSwitchAnimationInFlight)
                    shown.fulfill()
                }.store(in: &subscriptions)

            menu.performActionForItem(at: 2)
            XCTAssertEqual(slot.activeSpaceId, "second")
            XCTAssertEqual(slot.isSwitchAnimationInFlight, expectsSwitch)
            await fulfillment(of: [shown], timeout: 5)
            let panel = try XCTUnwrap(editor)
            let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
            NSApp.sendEvent(escape)
            XCTAssertFalse(panel.isVisible)
        }

        try await editTheme(in: strip.row, item: second, expectsSwitch: true)
        try await editTheme(in: row, item: viewport.subviews[1], expectsSwitch: false)
    }

    func testReversingPipThemeSwitchDoesNotOpenEditorOnPreviousSpace() async throws {
        let slot = try makeSlot(showing: "first", target: "second")
        let (window, row, viewport) = try await makeBottomStrip(slot: slot, width: 220)
        defer { window.close() }
        let event = try rightClick(in: window, at: centerInWindow(viewport.subviews[1]))
        let menu = try XCTUnwrap(row.menu(for: event))
        NotificationCenter.default.publisher(for: .spaceThemeEditorDidShow)
            .sink { _ in XCTFail("An interrupted switch must not present the editor") }
            .store(in: &subscriptions)
        menu.performActionForItem(at: 2)
        XCTAssertTrue(slot.isSwitchAnimationInFlight)
        slot.activate(spaceId: "first", userInitiated: true)
        try await waitForSettle(slot)
        await drain()
        XCTAssertEqual(slot.visibleController?.spaceId, "first")
    }

    func testScrolledBottomPipMenuCreatesFolderInClickedSpaceAfterSwitch() async throws {
        let slot = try makeSlot(showing: "first", target: "second")
        let source = try XCTUnwrap(slot.visibleController?.browserState)
        let destination = try XCTUnwrap(slot.windowController(for: "second")?.browserState)
        addOverflowSpaces()
        let (window, row, viewport) = try await makeBottomStrip(slot: slot, width: 100)
        defer { window.close() }
        row.scrollWheel(with: try wheel(y: -1, flags: []))
        XCTAssertGreaterThan(slot.bottomSwitcherScrollOffset, 0)
        let event = try rightClick(in: window, at: centerInWindow(viewport.subviews[1]))
        let menu = try XCTUnwrap(row.menu(for: event))
        try assertPipMenu(menu)
        XCTAssertEqual(slot.activeSpaceId, "first")
        XCTAssertNil(row.menu(for: try rightClick(in: window, at: .zero)))
        let editing = expectation(description: "The destination sidebar starts naming the new folder")
        NotificationCenter.default.publisher(for: .bookmarkStartEditing)
            .compactMap { $0.object as? Bookmark }
            .filter { folder in destination.bookmarkManager.rootFolder.children.contains { $0 === folder } }
            .prefix(1).sink { _ in editing.fulfill() }.store(in: &subscriptions)
        menu.performActionForItem(at: 5)
        await fulfillment(of: [editing], timeout: 5)
        XCTAssertEqual(slot.visibleController?.spaceId, "second")
        XCTAssertEqual(destination.bookmarkManager.rootFolder.children.map(\.isFolder), [true])
        XCTAssertTrue(source.bookmarkManager.rootFolder.children.isEmpty)
    }

    func testStripOrderKeepsSpacesHiddenFromThisWindow() throws {
        addOverflowSpaces()
        let presented = manager.spaces.filter { $0.spaceId != "second" }
        var order = SpacesStripOrder(manager.spaces)
        XCTAssertTrue(order.move("first", over: "third"))
        XCTAssertEqual(order.displaying(presented).map(\.spaceId), ["third", "first", "fourth", "fifth", "sixth"])
        XCTAssertEqual(order.ids, ["second", "third", "first", "fourth", "fifth", "sixth"])
    }

    func testBottomStripReordersInactiveSpaceOnlyOnDrop() async throws {
        let slot = try makeSlot(showing: "first", target: "second")
        let (window, row, viewport) = try await makeBottomStrip(slot: slot, width: 220)
        defer { window.close() }
        XCTAssertFalse(viewport.acceptsFirstResponder, "The footer must leave keyboard focus in the active Space")
        let first = viewport.subviews[0]
        let second = viewport.subviews[1]
        let target = centerInWindow(first)
        let drop = SpaceStripDrop(source: viewport, location: target)
        XCTAssertTrue(row.draggingEntered(drop).isEmpty)
        viewport.onDragBegan("second")
        XCTAssertEqual(second.alphaValue, 0)
        XCTAssertEqual(row.draggingEntered(drop), .move)
        XCTAssertEqual(row.draggingUpdated(drop), .move)
        XCTAssertEqual(viewport.subviews.map { $0.accessibilityLabel() }, ["second", "first"])
        XCTAssertEqual(centerInWindow(second), target)
        XCTAssertTrue(first.isAccessibilitySelected())
        XCTAssertEqual(manager.spaces.map(\.spaceId), ["first", "second"])

        let saved = expectation(description: "The dropped order reaches the store")
        manager.$spaces.filter { $0.map(\.spaceId) == ["second", "first"] }.prefix(1)
            .sink { _ in saved.fulfill() }.store(in: &subscriptions)
        XCTAssertTrue(row.performDragOperation(drop))
        XCTAssertTrue(drop.animatesToDestination)
        XCTAssertEqual(drop.destination?.midX, row.convert(target, from: nil).x)
        viewport.onDragEnded("second", true)
        XCTAssertEqual(second.alphaValue, 1)
        await fulfillment(of: [saved], timeout: 5)
        await drain()
        XCTAssertEqual(slot.activeSpaceId, "first")
        XCTAssertEqual(manager.spaces.map(\.spaceId), ["second", "first"])
        XCTAssertEqual(centerInWindow(second), target)
    }

    func testBottomDotReorderUsesScrolledCentersAndRestoresOnCancel() async throws {
        let slot = try makeSlot(showing: "second", target: "first")
        addOverflowSpaces()
        let (window, row, viewport) = try await makeBottomStrip(slot: slot, width: 100)
        defer { window.close() }
        row.scrollWheel(with: try wheel(y: -1, flags: []))
        let original = viewport.subviews
        let frames = original.map(\.frame)
        let offset = slot.bottomSwitcherScrollOffset
        XCTAssertGreaterThan(offset, 0)
        let drop = SpaceStripDrop(source: viewport, location: centerInWindow(original[4]))
        viewport.onDragBegan("second")
        XCTAssertEqual(row.draggingEntered(drop), .move)
        XCTAssertEqual(viewport.subviews.map { $0.accessibilityLabel() },
                       ["first", "third", "fourth", "fifth", "second", "sixth"])
        XCTAssertEqual(original[1].frame, frames[4])
        XCTAssertEqual(slot.bottomSwitcherScrollOffset, offset)
        viewport.onDragEnded("second", false)
        XCTAssertEqual(viewport.subviews, original)
        XCTAssertEqual(original.map(\.frame), frames)
        XCTAssertEqual(original[1].alphaValue, 1)
        XCTAssertTrue(original[1].isAccessibilitySelected())
        XCTAssertEqual(slot.bottomSwitcherScrollOffset, offset)
        XCTAssertEqual(manager.spaces.map(\.spaceId), original.compactMap { $0.accessibilityLabel() })

        slot.isCreatingSpace = true
        viewport.onDragBegan("second")
        XCTAssertTrue(row.draggingEntered(drop).isEmpty)
        XCTAssertFalse(row.performDragOperation(drop))
        XCTAssertEqual(original[1].alphaValue, 1)
    }

    func testBottomDotsStayPutOnHoverAndClickAfterScrolling() async throws {
        let slot = try makeSlot(showing: "first", target: "second")
        addOverflowSpaces()
        let (window, row, viewport) = try await makeBottomStrip(slot: slot, width: 100)
        defer { window.close() }
        let items = viewport.subviews
        XCTAssertEqual(items.count, 6)
        let initial = items.map(\.frame)
        row.scrollWheel(with: try wheel(y: -1, flags: []))
        let scrolled = items.map(\.frame)
        XCTAssertNotEqual(scrolled, initial)
        let second = try XCTUnwrap(items.first { $0.accessibilityLabel() == "second" })
        let point = centerInWindow(second)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                             clickCount: 1, pressure: 1))
        }
        row.mouseMoved(with: try event(.mouseMoved))
        XCTAssertEqual(items.map(\.frame), scrolled)
        viewport.mouseDown(with: try event(.leftMouseDown))
        XCTAssertEqual(slot.activeSpaceId, "first")
        viewport.mouseUp(with: try event(.leftMouseUp))
        try await waitForSettle(slot)
        await drain()
        XCTAssertEqual(slot.activeSpaceId, "second")
        XCTAssertTrue(second.isAccessibilitySelected())
        XCTAssertEqual(items.map(\.frame), scrolled)
        slot.activate(spaceId: "first", animated: false)
        await drain()
        XCTAssertEqual(items.map(\.frame), initial)
    }

    func testControlRowResizeAcrossAPipBoundaryKeepsItsPosition() throws {
        let slot = try makeSlot(showing: "second", target: "first")
        addOverflowSpaces()
        let strip = try makeStandaloneStrip(slot: slot, width: 183)
        defer { strip.window.close() }
        strip.row.sitsInControlRow = true
        strip.row.scrollWheel(with: try wheel(y: -1, flags: []))
        let before = try strip.pipFrame("second")
        strip.row.setFrameSize(NSSize(width: 184, height: SpacesStripRowView.height))
        strip.row.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(abs(try strip.pipFrame("second").minX - before.minX), 1)
    }

    func testSwipeAndSelectionKeepVisiblePipsInPlaceAfterScrolling() throws {
        let slot = try makeSlot(showing: "first", target: "second")
        addOverflowSpaces()
        let strip = try makeStandaloneStrip(slot: slot, width: 184)
        defer { strip.window.close() }
        let initial = strip.row.snapshot.pipFrames
        strip.row.setSwipeSelection(source: "first", target: "fourth", progress: 0.5)
        XCTAssertEqual(strip.row.snapshot.pipFrames, initial)
        strip.row.clearSwipeSelection()
        XCTAssertEqual(strip.row.snapshot.pipFrames, initial)

        strip.row.scrollWheel(with: try wheel(y: -1, flags: []))
        let scrolled = strip.row.snapshot.pipFrames
        XCTAssertNotEqual(scrolled, initial)
        slot.activate(spaceId: "second", animated: false)
        XCTAssertEqual(strip.row.snapshot.pipFrames, scrolled)
        XCTAssertEqual(try strip.chipFrame().midX, try strip.pipFrame("second").midX, accuracy: 0.001)
        slot.activate(spaceId: "first", animated: false)
        XCTAssertEqual(strip.row.snapshot.pipFrames, initial)
    }

    func testOverflowingRowSlidesItsViewportToTheActivePip() throws {
        let slot = try makeSlot(showing: sid("first"), target: sid("second"))
        // 79pt inside the padding: two pips no longer fit beside the trailing slot.
        let strip = try makeStandaloneStrip(slot: slot, width: 95)
        defer { strip.window.close() }
        XCTAssertTrue(strip.row.snapshot.showsMoreButton)
        XCTAssertTrue(strip.row.snapshot.viewportFrame.contains(try strip.pipFrame(sid("first"))))

        slot.activate(spaceId: sid("second"), animated: false)
        let shown = strip.row.snapshot
        let second = try strip.pipFrame("second")
        XCTAssertTrue(shown.viewportFrame.contains(second), "The viewport reveals the new active pip")
        XCTAssertEqual(try strip.chipFrame().midX, second.midX, accuracy: 0.001,
                       "The chip rides the row, so an overflowing row moves it too")
        XCTAssertFalse(shown.viewportFrame.contains(try strip.pipFrame(sid("first"))),
                       "The pip before the window only peeks")
    }

    func testCreatingASpaceOpensASlotAfterTheSourceAndHidesTheChip() throws {
        let slot = try makeSlot(showing: sid("first"), target: sid("second"))
        let strip = try makeStandaloneStrip(slot: slot)
        defer { strip.window.close() }
        let first = try strip.pipFrame(sid("first"))
        let second = try strip.pipFrame(sid("second"))
        slot.isCreatingSpace = true
        XCTAssertNil(strip.row.snapshot.chipFrame, "The dashed placeholder marks the pending Space instead")
        XCTAssertEqual(try strip.pipFrame(sid("first")), first)
        XCTAssertEqual(try strip.pipFrame(sid("second")).minX, second.minX + SpacesStripRowLayout.step, accuracy: 0.001)

        slot.isCreatingSpace = false
        XCTAssertEqual(try strip.pipFrame(sid("second")), second)
        XCTAssertEqual(try strip.chipFrame().midX, first.midX, accuracy: 0.001)
    }

    private struct StandaloneStrip {
        let window: NSWindow
        let container: NSView
        let row: SpacesStripRowView

        func pipFrame(_ spaceId: String) throws -> CGRect {
            try XCTUnwrap(row.snapshot.pipFrames[spaceId])
        }

        func chipFrame() throws -> CGRect {
            try XCTUnwrap(row.snapshot.chipFrame)
        }

        var pips: [SpacesStripPipView] {
            func pips(in view: NSView) -> [SpacesStripPipView] {
                view.subviews.flatMap { ($0 as? SpacesStripPipView).map { [$0] } ?? pips(in: $0) }
            }
            return pips(in: row)
        }

        /// The pips accessibility reports as selected.
        func selectedPipIds() -> [String] {
            pips.filter { $0.isAccessibilitySelected() }.map(\.spaceId)
        }
    }

    private func makeStandaloneStrip(slot: SpaceWindowSlot, owner: SpaceSessionWindowController? = nil,
                                     width: CGFloat = 220) throws -> StandaloneStrip {
        let row = SpacesStripRowView(manager: manager, slot: slot, resolveOwnerController: { owner })
        let frame = NSRect(x: 0, y: 0, width: width, height: SpacesStripRowView.height)
        row.frame = frame
        let container = NSView(frame: frame)
        container.addSubview(row)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = container
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderFront(nil)
        container.layoutSubtreeIfNeeded()
        return StandaloneStrip(window: window, container: container, row: row)
    }

    private func assertSwipeCommitActivatesMedia(kind: SidebarMediaController.Surface.Kind) async throws {
        let key = PhiPreferences.GeneralSettings.sidebarMediaPlayerEnabled.rawValue
        let previousEnabled = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(true, forKey: key)
        defer { UserDefaults.standard.set(previousEnabled, forKey: key) }

        let slot = try makeSlot(showing: sid("first"), target: sid("second"))
        let source = try XCTUnwrap(slot.visibleController)
        let target = try XCTUnwrap(slot.windowController(for: sid("second")))
        let split = try XCTUnwrap(slot.shell?.split)
        let window = try XCTUnwrap(slot.shell?.window)
        let screen = try XCTUnwrap(NSScreen.main)
        window.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - window.frame.width / 2,
                                      y: screen.visibleFrame.midY - window.frame.height / 2))
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        window.display()
        NSApp.activate(ignoringOtherApps: true)
        let deadline = Date().addingTimeInterval(2)
        while !window.occlusionState.contains(.visible), Date() < deadline {
            while let event = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(window.occlusionState.contains(.visible))
        if kind == .floating {
            split.setSidebarCollapsed(true, animated: false)
            split.floatingSidebarHost.showFloatingSidebar()
        }
        split.view.layoutSubtreeIfNeeded()
        let media = slot.sidebarMediaController
        let sourceSurface = SidebarMediaController.Surface(session: source.browserState, kind: kind)
        let targetSurface = SidebarMediaController.Surface(session: target.browserState, kind: kind)
        media.setActive(true, on: sourceSurface)

        let surface: any SpaceSwitchBandSurface = kind == .floating
            ? source.mainSplitViewController.floatingSidebarPage
            : source.mainSplitViewController.sidebarPage
        let root = kind == .floating ? split.floatingSidebarHost.view : split.sidebarHost.view
        // Settle synchronously so a later AppKit layout cannot repair the missing activation.
        let slide = SpaceWindowSlot.HostedBandSlide(slot: slot, leaving: source,
            enteringSpaceId: target.spaceId, root: root,
            bandFrame: surface.spaceSwitchBandFrame, leavingBandViews: surface.spaceSwitchBandViews,
            leavingBandContainer: surface.spaceSwitchBandContainer, direction: .forward,
            duration: 0, interactive: true, restoreLeavingTheme: {})
        slide.start()
        slide.attachEntering(target)
        await drain()
        XCTAssertTrue(slot.visibleController === source)
        XCTAssertEqual(media.activeSurface, sourceSurface, "Preview must not activate the target's media surface")
        let distance = -surface.spaceSwitchBandFrame.width
        slide.endSwipe(distance: distance, velocity: 0, cancelled: false)
        XCTAssertTrue(slot.visibleController === target)
        XCTAssertEqual(media.activeSurface, targetSurface,
                       "Committing the preview must activate media before another layout or window event")
    }

    private func assertGoingBackTurnsTheSlideAround(floating: Bool) async throws {
        let slot = try makeSlot(showing: "first", target: "second")
        let first = try XCTUnwrap(slot.visibleController)
        let second = try XCTUnwrap(slot.windowController(for: "second"))
        let split = try XCTUnwrap(slot.shell?.split)
        if floating {
            split.setSidebarCollapsed(true, animated: false)
            split.floatingSidebarHost.showFloatingSidebar()
            split.view.layoutSubtreeIfNeeded()
        }
        func page(_ session: SpaceSessionWindowController) -> SidebarSpacePageViewController {
            floating ? session.mainSplitViewController.floatingSidebarPage
                : session.mainSplitViewController.sidebarPage
        }
        func slide(_ session: SpaceSessionWindowController) throws -> (layer: CALayer, animation: CABasicAnimation) {
            let layer = try XCTUnwrap(page(session).spaceSwitchBandViews.last?.layer)
            return (layer, try XCTUnwrap(layer.animation(forKey: "phi.hostedBandSlide") as? CABasicAnimation))
        }
        var settled: [String] = []

        slot.activate(spaceId: "second", userInitiated: true, onSwapSettled: { settled.append("second") })
        XCTAssertTrue(slot.visibleController === second)
        XCTAssertLessThan(try XCTUnwrap(slide(first).animation.toValue as? Double), 0, "the first band leaves")
        XCTAssertEqual(try XCTUnwrap(slide(second).animation.toValue as? Double), 0, "the second band arrives")
        XCTAssertEqual(settled, [])

        slot.activate(spaceId: "first", userInitiated: true, onSwapSettled: { settled.append("first") })
        XCTAssertEqual(slot.activeSpaceId, "first")
        XCTAssertTrue(slot.visibleController === first)
        XCTAssertTrue(slot.isSwitchAnimationInFlight, "the slide in flight is the one that turned around")
        XCTAssertEqual(settled, ["second"], "the switch that was interrupted is over")
        XCTAssertEqual(try XCTUnwrap(slide(first).animation.toValue as? Double), 0, "the first band comes back")
        XCTAssertEqual(try slide(first).layer.transform.m41, 0, accuracy: 0.01)
        XCTAssertGreaterThan(try XCTUnwrap(slide(second).animation.toValue as? Double), 0,
                             "the second band goes back where it came from")
        XCTAssertFalse(page(first).view.isHidden)
        XCTAssertFalse(page(second).view.isHidden, "both bands are on screen until the slide lands")

        try await waitForSettle(slot)
        XCTAssertEqual(settled, ["second", "first"])
        XCTAssertEqual(slot.activeSpaceId, "first")
        XCTAssertTrue(slot.visibleController === first)
        XCTAssertFalse(page(first).view.isHidden)
        XCTAssertTrue(page(second).view.isHidden)
        let presentedPage = floating
            ? split.floatingSidebarHost.floatingSidebarViewController?.presentedPage
            : split.sidebar?.presentedPage
        XCTAssertTrue(presentedPage === page(first))
        XCTAssertTrue(first.isPresented)
        XCTAssertFalse(second.isPresented)
        for session in [first, second] {
            let layer = try XCTUnwrap(page(session).spaceSwitchBandViews.last?.layer)
            XCTAssertNil(layer.animation(forKey: "phi.hostedBandSlide"))
            XCTAssertEqual(layer.transform.m41, 0, accuracy: 0.01)
        }
        XCTAssertFalse(first.mainSplitViewController.view.isHidden)
        XCTAssertTrue(second.mainSplitViewController.view.isHidden)
        XCTAssertEqual(second.mainSplitViewController.view.layer?.opacity, 1,
                       "a page tree that never landed must not stay transparent")
        XCTAssertEqual(first.mainSplitViewController.view.layer?.opacity ?? 1, 1)

        // The Space it backed out of is still a switch away.
        slot.activate(spaceId: "second", userInitiated: true)
        try await waitForSettle(slot)
        XCTAssertTrue(slot.visibleController === second)
        XCTAssertFalse(page(second).view.isHidden)
        XCTAssertFalse(second.mainSplitViewController.view.isHidden)
        XCTAssertEqual(second.mainSplitViewController.view.layer?.opacity, 1)
    }

    private func waitForSettle(_ slot: SpaceWindowSlot) async throws {
        let deadline = Date().addingTimeInterval(2)
        while slot.isSwitchAnimationInFlight, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(slot.isSwitchAnimationInFlight)
    }

    private func makeSlot(showing source: String, target: String? = nil) throws -> SpaceWindowSlot {
        let target = target ?? sid("first")
        let slot = manager.createSlot(initialSpaceId: source)
        slots.append(slot)
        slot.ensureShell(initialFrame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        for id in [source, target] {
            nextWindowId += 1
            let state = BrowserState(windowId: nextWindowId, localStore: account.localStorage,
                                     profileId: "Default", spaceId: id)
            state.tabs = [Tab(guid: nextWindowId, url: "https://example.test", isActive: true,
                              index: 0, title: id)]
            state.updateNormalTabs()
            let session = SpaceSessionWindowController(window: slot.shell!.window, windowId: nextWindowId,
                profileId: state.profileId, spaceId: id, account: account, slot: slot,
                browserState: state, dormant: true)
            session.hostSidebarViewInShell()
            slot.registerWindow(session, for: id)
            if id == source { slot.presentRequestedSession(session, activate: false) }
        }
        let split = try XCTUnwrap(slot.shell?.split)
        split.setSidebarGeometry(width: 240, collapsed: false)
        split.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(slot.visibleController?.spaceId, source)
        slot.shell!.window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        slot.shell!.window.orderFront(nil)
        XCTAssertTrue(manager.acceptsStoreAction())
        XCTAssertEqual(slot.presentedSpaces.map(\.spaceId), [sid("first"), sid("second")])
        XCTAssertTrue(slot.shell!.window.isVisible)
        let current = try XCTUnwrap(slot.visibleController)
        XCTAssertTrue(current.mainSplitViewController.isViewLoaded)
        if !PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional {
            let sidebar = current.mainSplitViewController.sidebarPage.view
            XCTAssertTrue(sidebar.window === slot.shell!.window)
            XCTAssertFalse(sidebar.isHiddenOrHasHiddenAncestor)
        }
        return slot
    }

    private func drain() async {
        let drained = expectation(description: "Drain UI updates")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)
    }
}

private final class SpaceStripDrop: NSObject, NSDraggingInfo {
    let draggingDestinationWindow: NSWindow?
    let draggingLocation: NSPoint
    let draggingPasteboard = NSPasteboard.withUniqueName()
    let draggingSourceOperationMask: NSDragOperation = .move
    let draggingSource: Any?
    let draggingSequenceNumber = 1
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    private(set) var destination: NSRect?

    @MainActor init(source: NSView, location: NSPoint) {
        draggingSource = source
        draggingDestinationWindow = source.window
        draggingLocation = location
    }

    func resetSpringLoading() {}
    func slideDraggedImage(to screenPoint: NSPoint) {}
    override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?,
                                classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {
        let item = NSDraggingItem(pasteboardWriter: NSPasteboardItem())
        var stop: ObjCBool = false
        block(item, 0, &stop)
        destination = item.draggingFrame
    }
}
