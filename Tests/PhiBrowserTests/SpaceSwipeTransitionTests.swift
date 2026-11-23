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

    func testDockedPreviewTracksDistanceAndCancellationRestoresSource() async throws {
        let slot = try makeSlot(showing: sid("first"), target: sid("second"))
        let source = try XCTUnwrap(slot.visibleController)
        let target = try XCTUnwrap(slot.windowController(for: sid("second")))
        let surface = source.mainSplitViewController.sidebarViewController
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
        XCTAssertTrue(target.mainSplitViewController.sidebarViewController.view.isHidden)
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
        for view in target.mainSplitViewController.sidebarViewController.spaceSwitchBandViews {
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
        let layer = try XCTUnwrap(source.mainSplitViewController.sidebarViewController.spaceSwitchBandViews.last?.layer)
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
        XCTAssertTrue(slot.windowController(for: sid("second"))!.mainSplitViewController.sidebarViewController.view.isHidden)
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
        XCTAssertTrue(split.floatingSidebarHost.floatingSidebarViewController === source.mainSplitViewController.floatingSidebarContent)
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
        XCTAssertEqual(slot.activeSpaceId, sid("first"))
        XCTAssertFalse(slot.visibleController!.mainSplitViewController.sidebarViewController.view.isHidden)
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

    func testRenderedSelectionBackgroundFollowsSwipeAndReversal() async throws {
        let slot = try makeSlot(showing: sid("first"), target: sid("second"))
        let geometry = SpacesStripGeometry()
        let host = NSHostingView(rootView: SpacesStripView(manager: manager, slot: slot,
            rowHeight: 32, stripGeometry: geometry))
        host.frame = NSRect(x: 0, y: 0, width: 220, height: 32)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderFront(nil)
        defer { window.close() }

        func pixels(concealed: Bool) async throws -> NSBitmapImageRep {
            geometry.isChipConcealed = concealed
            await drain()
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return bitmap
        }
        func renderedCenter(progress: CGFloat) async throws -> CGFloat {
            geometry.swipeSelection = .init(source: sid("first"), target: sid("second"), progress: progress)
            let background = try await pixels(concealed: true)
            let selected = try await pixels(concealed: false)
            var weightedX: CGFloat = 0
            var weight: CGFloat = 0
            for y in 0..<selected.pixelsHigh {
                for x in 0..<selected.pixelsWide {
                    let a = try XCTUnwrap(background.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                    let b = try XCTUnwrap(selected.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                    let difference = abs(a.redComponent - b.redComponent)
                        + abs(a.greenComponent - b.greenComponent)
                        + abs(a.blueComponent - b.blueComponent)
                        + abs(a.alphaComponent - b.alphaComponent)
                    weightedX += CGFloat(x) * difference
                    weight += difference
                }
            }
            XCTAssertGreaterThan(weight, 1, "The selection background must produce visible pixels")
            return weightedX / max(weight, 1) * host.bounds.width / CGFloat(selected.pixelsWide)
        }
        let origin = try await renderedCenter(progress: 0)
        let first = try XCTUnwrap(geometry.pipFrames[sid("first")])
        let second = try XCTUnwrap(geometry.pipFrames[sid("second")])
        let travel = second.midX - first.midX
        for progress in [CGFloat(0.25), 0.5, 1, 0.5, 0] {
            let center = try await renderedCenter(progress: progress)
            XCTAssertEqual(center - origin, travel * progress, accuracy: 1.5,
                           "Rendered chip must track progress, including reversal, while the source stays active")
            XCTAssertEqual(slot.activeSpaceId, sid("first"))
        }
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
            ? source.mainSplitViewController.floatingSidebarContent
            : source.mainSplitViewController.sidebarViewController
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
            let session = SpaceSessionController(window: slot.shell!.window, windowId: nextWindowId,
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
            let sidebar = current.mainSplitViewController.sidebarViewController.view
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
