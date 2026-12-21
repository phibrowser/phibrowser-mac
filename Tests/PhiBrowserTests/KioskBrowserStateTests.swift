// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import SwiftUI
import XCTest
@testable import Phi

@MainActor
final class KioskBrowserStateTests: XCTestCase {
    func testKioskKeepsPurePaletteAcrossSpaceAndGlobalThemeChanges() throws {
        let state = try makeState()
        let context = state.themeContext
        let originalTheme = context.currentTheme
        XCTAssertEqual(originalTheme.id, Theme.pure.id)
        XCTAssertFalse(context.mirrorsSharedTheme)

        let red = Theme(id: "kiosk-test-red", name: "Red",
                        colorPalette: [.windowOverlayBackground: ColorPair(.red)])
        context.setTheme(red)
        context.spaceThemeResolver = { red }
        ThemeManager.shared.themePublisher.send(red)
        drainThemeUpdates()

        XCTAssertTrue(context.currentTheme === originalTheme)
        for appearance in [Appearance.light, .dark] {
            XCTAssertEqual(
                ThemedColor.contentOverlayBackground.resolve(theme: context.currentTheme, appearance: appearance),
                ThemedColor.contentOverlayBackground.resolve(theme: .pure, appearance: appearance)
            )
        }
    }

    func testKioskPurePaletteFollowsAppAppearance() throws {
        let manager = ThemeManager.shared
        let originalChoice = manager.userAppearanceChoice
        defer { manager.userAppearanceChoice = originalChoice }
        let state = try makeState()

        for choice in [UserAppearanceChoice.light, .dark, .system] {
            manager.userAppearanceChoice = choice
            drainThemeUpdates()
            XCTAssertEqual(state.themeContext.userAppearanceChoice, choice)
            XCTAssertEqual(state.themeContext.currentAppearance, manager.currentAppearance)
            XCTAssertEqual(state.themeContext.currentTheme.id, Theme.pure.id)
        }
    }

    func testIncognitoKioskUsesPurePaletteAndKeepsDarkAppearance() throws {
        let state = try makeState(isIncognito: true)
        XCTAssertEqual(state.themeContext.currentTheme.id, Theme.pure.id)
        XCTAssertEqual(state.themeContext.currentAppearance, .dark)
        XCTAssertFalse(state.themeContext.mirrorsSharedAppearance)
    }

    private func drainThemeUpdates() {
        let drained = expectation(description: "Kiosk theme updates delivered")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 1)
    }

    func testKioskLinkDefaults() {
        XCTAssertFalse(
            PhiPreferences.GeneralSettings.openExternalLinksInKiosk.defaultValue
        )
        XCTAssertTrue(
            PhiPreferences.GeneralSettings.openKioskOnCommandOptionClick.defaultValue
        )
    }

    func testSpaceMenuPrimaryTargetPrefersActiveThenDefaultSpace() {
        let defaultSpace = Space(
            spaceId: LocalStore.defaultSpaceId,
            profileId: "profile",
            name: "Default",
            colorHex: "#000000",
            iconName: "rectangle.stack",
            sortOrder: 0
        )
        let activeSpace = Space(
            spaceId: "active-space",
            profileId: "profile",
            name: "Active",
            colorHex: "#FFFFFF",
            iconName: "circle",
            sortOrder: 1
        )
        let spaces = [defaultSpace, activeSpace]

        XCTAssertEqual(
            KioskSpaceMenuTargetResolver.primarySpace(
                in: spaces,
                activeSpaceId: activeSpace.spaceId
            )?.spaceId,
            activeSpace.spaceId
        )
        XCTAssertEqual(
            KioskSpaceMenuTargetResolver.primarySpace(
                in: spaces,
                activeSpaceId: "missing-space"
            )?.spaceId,
            defaultSpace.spaceId
        )
        XCTAssertEqual(
            KioskSpaceMenuTargetResolver.primarySpace(
                in: [activeSpace],
                activeSpaceId: nil
            )?.spaceId,
            activeSpace.spaceId
        )
    }

    func testSpaceMenuPrefersURLRuleTargetWhenSpacesShareProfile() {
        let activeSpace = Space(
            spaceId: "active-space",
            profileId: LocalStore.defaultProfileId,
            name: "Active",
            colorHex: "#000000",
            iconName: "circle",
            sortOrder: 0
        )
        let ruleSpace = Space(
            spaceId: "rule-space",
            profileId: LocalStore.defaultProfileId,
            name: "Rule Target",
            colorHex: "#FFFFFF",
            iconName: "rectangle.stack",
            sortOrder: 1
        )

        for activeSpaceId in [activeSpace.spaceId, "another-active-space"] {
            XCTAssertEqual(
                KioskSpaceMenuTargetResolver.primarySpace(
                    in: [activeSpace, ruleSpace],
                    preferredSpaceId: ruleSpace.spaceId,
                    activeSpaceId: activeSpaceId
                )?.spaceId,
                ruleSpace.spaceId
            )
        }
        XCTAssertEqual(
            KioskSpaceMenuTargetResolver.primarySpace(
                in: [activeSpace],
                preferredSpaceId: ruleSpace.spaceId,
                activeSpaceId: activeSpace.spaceId
            )?.spaceId,
            activeSpace.spaceId
        )
        XCTAssertNil(
            KioskSpaceMenuTargetResolver.primarySpace(
                in: [],
                preferredSpaceId: ruleSpace.spaceId,
                activeSpaceId: activeSpace.spaceId
            )
        )
    }

    func testPreferredSpacePublishesWithoutChangingSpaceMembership() throws {
        let state = try makeState()
        let otherState = try makeState()
        let originalSpaceId = state.spaceId
        let activeSpaceId = SpaceManager.shared.activeSpaceId
        var publishedSpaceIds: [String?] = []
        let observation = state.$preferredSpaceId.sink {
            publishedSpaceIds.append($0)
        }
        defer { observation.cancel() }

        state.preferredSpaceId = "rule-space"

        XCTAssertEqual(publishedSpaceIds, [nil, "rule-space"])
        XCTAssertEqual(state.preferredSpaceId, "rule-space")
        XCTAssertNil(otherState.preferredSpaceId)
        XCTAssertEqual(state.spaceId, originalSpaceId)
        XCTAssertFalse(state.participatesInSpaces)
        XCTAssertEqual(SpaceManager.shared.activeSpaceId, activeSpaceId)
    }

    private var temporaryDirectories: [URL] = []

    override func tearDownWithError() throws {
        for directory in temporaryDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        temporaryDirectories.removeAll()
        try super.tearDownWithError()
    }

    func testWireValuesAreAppendOnly() {
        XCTAssertEqual(ChromiumBrowserType.kiosk.rawValue, 11)
        XCTAssertEqual(ChromiumBrowserType.kioskIncognito.rawValue, 12)
    }

    func testStateIsIsolatedAndPreservesReportedProfile() throws {
        let state = try makeState(profileId: "Profile 2")

        XCTAssertTrue(state.isKioskWindow)
        XCTAssertFalse(state.participatesInSpaces)
        XCTAssertEqual(state.profileId, "Profile 2")
        XCTAssertTrue(state.pinnedTabs.isEmpty)
    }

    func testKioskPlaceholderDoesNotCountAsDefaultSpaceMembership() {
        XCTAssertFalse(SpaceManager.sourceAlreadyBelongsToTargetSpace(
            participatesInSpaces: false,
            sourceSpaceId: LocalStore.defaultSpaceId,
            targetSpaceId: LocalStore.defaultSpaceId
        ))
        XCTAssertTrue(SpaceManager.sourceAlreadyBelongsToTargetSpace(
            participatesInSpaces: true,
            sourceSpaceId: LocalStore.defaultSpaceId,
            targetSpaceId: LocalStore.defaultSpaceId
        ))
    }

    func testKioskUsesURLHandoffWhenDestinationRequiresSpaceSwitch() {
        XCTAssertFalse(SpaceManager.kioskTransferRequiresURLHandoff(
            isKioskWindow: true,
            activeSpaceId: "active-space",
            targetSpaceId: "active-space"
        ))
        XCTAssertTrue(SpaceManager.kioskTransferRequiresURLHandoff(
            isKioskWindow: true,
            activeSpaceId: "active-space",
            targetSpaceId: "other-space"
        ))
        XCTAssertFalse(SpaceManager.kioskTransferRequiresURLHandoff(
            isKioskWindow: false,
            activeSpaceId: "active-space",
            targetSpaceId: "other-space"
        ))
    }

    func testKioskWebURLHandoffBypassesSpaceRouting() {
        XCTAssertTrue(SpaceManager.kioskURLHandoffNeedsRoutingBypass("https://example.com/path"))
        XCTAssertTrue(SpaceManager.kioskURLHandoffNeedsRoutingBypass("HTTP://example.com"))
        XCTAssertFalse(SpaceManager.kioskURLHandoffNeedsRoutingBypass("chrome://newtab"))
        XCTAssertFalse(SpaceManager.kioskURLHandoffNeedsRoutingBypass(""))
    }

    func testFirstChromiumTabBecomesFocusedContent() throws {
        let state = try makeState()
        let tab = Tab(
            guid: 42,
            url: "https://example.com",
            isActive: false,
            index: 0,
            title: "Example",
            windowId: state.windowId
        )

        state.handleNewTabFromChromium(tab)

        XCTAssertEqual(state.tabs.map(\.guid), [42])
        XCTAssertEqual(state.normalTabs.map(\.guid), [42])
        XCTAssertTrue(state.focusingTab === tab)
        XCTAssertTrue(tab.isActive)
        XCTAssertEqual(tab.profileId, state.profileId)
    }

    func testChromiumCloseRemovesFocusedContent() throws {
        let state = try makeState()
        let tab = Tab(
            guid: 42,
            url: "https://example.com",
            isActive: false,
            index: 0
        )
        state.handleNewTabFromChromium(tab)

        state.closeTab(tab.guid)

        XCTAssertTrue(state.tabs.isEmpty)
        XCTAssertNil(state.focusingTab)
    }

    func testAddressFieldIsReadOnlyAndRequestsOmniBoxOnClick() throws {
        let state = try makeState()
        let wrapper = KioskTestWebContentWrapper(urlString: "https://old.example")
        let tab = Tab(
            guid: 42,
            url: "https://old.example",
            isActive: false,
            index: 0,
            webContentView: wrapper,
            windowId: state.windowId
        )
        state.handleNewTabFromChromium(tab)
        let controller = KioskBrowserContentViewController(state: state)
        var omniBoxRequestCount = 0
        controller.configureActions(
            onProfileSelection: { _ in },
            onSpaceSelection: { _ in },
            onOmniBoxRequest: {
                omniBoxRequestCount += 1
            }
        )
        _ = controller.view
        let addressField = try XCTUnwrap(findTextField(in: controller.view))
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))

        addressField.mouseDown(with: event)

        XCTAssertFalse(addressField.isEditable)
        XCTAssertFalse(addressField.isSelectable)
        XCTAssertFalse(addressField.stringValue.isEmpty)
        XCTAssertEqual(omniBoxRequestCount, 1)
        XCTAssertTrue(wrapper.navigatedURLs.isEmpty)
        XCTAssertTrue(wrapper.inPlaceNavigatedURLs.isEmpty)
    }

    func testAddressFieldHidesAboutBlank() throws {
        let state = try makeState()
        let tab = Tab(
            guid: 42,
            url: "about:blank",
            isActive: false,
            index: 0,
            windowId: state.windowId
        )
        state.handleNewTabFromChromium(tab)
        let controller = KioskBrowserContentViewController(state: state)
        _ = controller.view

        let addressField = try XCTUnwrap(findTextField(in: controller.view))

        XCTAssertEqual(addressField.stringValue, "")
    }

    func testCopyURLButtonUsesThemeAwareHosting() throws {
        let toolbar = KioskBrowserToolbar(state: try makeState())

        XCTAssertTrue(containsThemedHostingView(in: toolbar))
    }

    func testBackButtonTracksFocusedTabNavigationState() throws {
        let state = try makeState()
        let wrapper = KioskTestWebContentWrapper(urlString: "https://example.com")
        let tab = Tab(
            guid: 42,
            url: "https://example.com",
            isActive: false,
            index: 0,
            webContentView: wrapper,
            windowId: state.windowId
        )
        state.handleNewTabFromChromium(tab)
        let controller = KioskBrowserContentViewController(state: state)
        _ = controller.view

        XCTAssertFalse(controller.isBackButtonVisibleForTesting)

        wrapper.canGoBack = true
        let navigationStateUpdated = expectation(
            description: "Back navigation state updated"
        )
        DispatchQueue.main.async {
            navigationStateUpdated.fulfill()
        }
        wait(for: [navigationStateUpdated], timeout: 1)

        XCTAssertTrue(controller.isBackButtonVisibleForTesting)

        wrapper.canGoBack = false
        let navigationStateReset = expectation(
            description: "Back navigation state reset"
        )
        DispatchQueue.main.async {
            navigationStateReset.fulfill()
        }
        wait(for: [navigationStateReset], timeout: 1)

        XCTAssertFalse(controller.isBackButtonVisibleForTesting)
    }

    func testKioskWindowRestoresAndAutosavesSharedFrame() throws {
        let autosaveName = KioskWindowFramePersistence.autosaveName
        NSWindow.removeFrame(usingName: autosaveName)
        defer { NSWindow.removeFrame(usingName: autosaveName) }

        let visibleFrame = try XCTUnwrap(NSScreen.main?.visibleFrame)
        let savedFrame = NSRect(
            x: visibleFrame.minX + 40,
            y: visibleFrame.minY + 40,
            width: min(780, visibleFrame.width - 80),
            height: min(620, visibleFrame.height - 80)
        )
        let sourceWindow = makeWindow(frame: savedFrame)
        let persistedFrame = sourceWindow.frame
        sourceWindow.saveFrame(usingName: autosaveName)

        let restoredWindow = makeWindow(
            frame: NSRect(x: 0, y: 0, width: 640, height: 480)
        )
        XCTAssertTrue(
            KioskWindowFramePersistence.restoreFrameAndEnableAutosave(
                for: restoredWindow
            )
        )

        XCTAssertEqual(restoredWindow.frame.origin.x, persistedFrame.origin.x)
        XCTAssertEqual(restoredWindow.frame.origin.y, persistedFrame.origin.y)
        XCTAssertEqual(restoredWindow.frame.width, persistedFrame.width)
        XCTAssertEqual(restoredWindow.frame.height, persistedFrame.height)
        XCTAssertEqual(restoredWindow.frameAutosaveName, autosaveName)
    }

    func testKioskCursorPresentationParsesBridgeContext() throws {
        let request = try XCTUnwrap(
            KioskWindowPresentationRequest(
                bridgeContext: [
                    "kind": "cursorZoom",
                    "anchorX": NSNumber(value: -240.5),
                    "anchorY": NSNumber(value: 720.25),
                ]
            )
        )

        XCTAssertEqual(request, .cursorZoom(NSPoint(x: -240.5, y: 720.25)))
        XCTAssertNil(
            KioskWindowPresentationRequest(
                bridgeContext: [
                    "kind": "unsupported",
                    "anchorX": 100,
                    "anchorY": 200,
                ]
            )
        )
    }

    func testAuthenticationKioskShowsProfileMenuBesideReadOnlyOrigin() throws {
        XCTAssertEqual(KioskWindowPresentationRequest(bridgeContext: ["kind": "webAuthenticationSession"]),
                       .webAuthenticationSession)
        let toolbar = KioskBrowserToolbar(state: try makeState(isWebAuthenticationSession: true))
        XCTAssertTrue(toolbar.subviews.contains { $0.identifier?.rawValue == "authenticationProfileMenu" })
        let info = TabSecurityInfo(dictionary: ["url": "blob:https://login.example.test:8443/id",
                                                "committedOrigin": "https://login.example.test:8443"])
        toolbar.updateAddress(with: nil, committedOrigin: info.locationOrigin)
        let field = try XCTUnwrap(findTextField(in: toolbar))
        XCTAssertEqual(field.stringValue, "https://login.example.test:8443")
        XCTAssertFalse(field.isEditable)
        toolbar.updateCanGoBack(true)
        XCTAssertTrue(toolbar.addressBarAnchorView === field)
        toolbar.configureActions(onProfileSelection: { _ in XCTFail("Unexpected profile switch") },
                                 onSpaceSelection: { _ in XCTFail("Unexpected Space switch") },
                                 onOmniBoxRequest: { XCTFail("Authentication location must be read-only") })
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero,
                                                     modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                     context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        field.mouseDown(with: click)
        toolbar.updateAddress(with: "data:text/html,opaque", committedOrigin: "null")
        XCTAssertEqual(field.stringValue, "null")
        let pending = TabSecurityInfo(dictionary: ["url": "https://pending.example.test"])
        XCTAssertNil(pending.locationOrigin)
        toolbar.updateAddress(with: "https://pending.example.test", committedOrigin: pending.locationOrigin)
        XCTAssertEqual(field.stringValue, "")
    }

    func testAuthenticationKioskConsumesLocationAndNewTabCommands() throws {
        let state = try makeState()
        let window = makeWindow(frame: NSRect(x: 0, y: 0, width: 640, height: 640))
        let controller = KioskBrowserWindowController(
            window: window,
            windowId: state.windowId,
            browserType: .kioskIncognito,
            profileId: state.profileId,
            presentationRequest: .webAuthenticationSession,
            account: state.localStore.account
        )
        defer {
            window.close()
            withExtendedLifetime(controller) {}
        }
        XCTAssertTrue(controller.browserState.isIncognito)
        XCTAssertTrue(controller.handleCommand(.IDC_FOCUS_LOCATION))
        XCTAssertTrue(controller.handleCommand(.IDC_NEW_TAB))
        XCTAssertNil(controller.omniBoxContainerViewController)
        XCTAssertTrue(controller.browserState.tabs.isEmpty)
    }

    func testAuthenticationAskInitiallySelectsTheRuleTarget() throws {
        let items = ["personal", "work"].map { id in
            SpaceChooserItem(id: id, name: id, iconName: "circle", isCurrent: id == "personal",
                             startsSection: false, themeColor: .gray, textColor: .primary)
        }
        XCTAssertEqual(SpaceChooserView.initialSelection(in: items, defaultSpaceId: "work"), "work")
        XCTAssertEqual(SpaceChooserView.initialSelection(in: items, defaultSpaceId: "removed"), "personal")
    }

    func testAuthenticationReadinessCancellationReleasesOnlyItsRequest() throws {
        let coordinator = PhiChromiumCoordinator()
        let manager = SpaceManager.makeForTesting(boundTo: nil)
        let first = UUID()
        let second = UUID()
        weak var firstReceipt: NSObject?
        weak var secondReceipt: NSObject?
        do {
            let one = NSObject()
            let two = NSObject()
            firstReceipt = one
            secondReceipt = two
            coordinator.waitForAuthenticationReadiness(requestID: first, manager: manager) { [one] _ in
                XCTFail("Unbound request completed: \(one)")
            }
            coordinator.waitForAuthenticationReadiness(requestID: second, manager: manager) { [two] _ in
                XCTFail("Unbound request completed: \(two)")
            }
        }
        XCTAssertNotNil(firstReceipt)
        coordinator.cancelAuthenticationKioskSelection(first)
        XCTAssertNil(firstReceipt)
        XCTAssertNotNil(secondReceipt)
        coordinator.cancelAuthenticationKioskSelection(second)
        XCTAssertNil(secondReceipt)
    }

    func testAuthenticationReadinessExpires() throws {
        let coordinator = PhiChromiumCoordinator()
        let manager = SpaceManager.makeForTesting(boundTo: nil)
        let expired = expectation(description: "Readiness deadline")
        coordinator.waitForAuthenticationReadiness(requestID: UUID(), manager: manager,
                                                  timeout: .milliseconds(10)) { ready in
            XCTAssertFalse(ready)
            expired.fulfill()
        }
        wait(for: [expired], timeout: 2)
    }

    func testAuthenticationChooserRestoresMinimizedHost() throws {
        let coordinator = PhiChromiumCoordinator()
        let state = try makeState()
        let window = makeWindow(frame: NSRect(x: 120, y: 120, width: 640, height: 640))
        let host = BrowserWindowControllersManager.shared.createWindowController(
            window: window, windowId: state.windowId, browserType: .kiosk,
            profileId: state.profileId, account: state.localStore.account)
        let request = UUID()
        defer {
            coordinator.cancelAuthenticationKioskSelection(request)
            window.close()
        }
        window.makeKeyAndOrderFront(nil)
        let minimized = expectation(forNotification: NSWindow.didMiniaturizeNotification, object: window)
        window.miniaturize(nil)
        wait(for: [minimized], timeout: 3)
        XCTAssertTrue(window.isMiniaturized)
        let restored = expectation(forNotification: NSWindow.didDeminiaturizeNotification, object: window)
        let url = try XCTUnwrap(URL(string: "https://user:password@login.test/sign-in?code=test"))
        coordinator.presentAuthenticationChooser(candidates: [host], requestURL: url,
                                                 defaultSpaceId: SpaceManager.kioskRuleTargetId,
                                                 requestID: request) { _ in XCTFail("Unexpected choice") }
        wait(for: [restored], timeout: 3)
        XCTAssertFalse(window.isMiniaturized)
        let overlay = try XCTUnwrap(window.childWindows?.first { $0 is SpaceChooserOverlayWindow && $0.isVisible })
        let hosting = try XCTUnwrap(overlay.contentView as? NSHostingView<SpaceChooserView>)
        XCTAssertEqual(hosting.rootView.authenticationHost, "login.test")
        XCTAssertFalse(hosting.rootView.isStandalone)
        XCTAssertFalse(overlay.isOpaque)
        XCTAssertFalse(overlay.hasShadow)
    }

    func testWindowlessAuthenticationChooserSurvivesQueuedCancellation() throws {
        let coordinator = PhiChromiumCoordinator()
        let first = UUID()
        let second = UUID()
        let third = UUID()
        let fourth = UUID()
        defer {
            [first, second, third, fourth].forEach { coordinator.cancelAuthenticationKioskSelection($0) }
        }
        func visibleChoosers() -> [SpaceChooserOverlayWindow] {
            NSApp.windows.compactMap { $0 as? SpaceChooserOverlayWindow }.filter { $0.isVisible && $0.parent == nil }
        }
        let target = SpaceManager.kioskRuleTargetId
        var choices: [String?] = []
        for (index, id) in [first, second, third, fourth].enumerated() {
            let url = try XCTUnwrap(URL(string: "https://u:p@site-\(index).test/login?secret=value"))
            coordinator.presentAuthenticationChooser(candidates: [], requestURL: url, defaultSpaceId: target, requestID: id) {
                XCTAssertEqual(id, $0 == nil ? third : fourth)
                choices.append($0)
            }
        }
        XCTAssertEqual(visibleChoosers().count, 1)
        let original = try XCTUnwrap(visibleChoosers().first)
        XCTAssertEqual(original.level, .floating)
        XCTAssertTrue(original.styleMask.contains(.closable))
        XCTAssertFalse(original.title.isEmpty)
        XCTAssertTrue(original.isOpaque)
        XCTAssertTrue(original.hasShadow)
        let initialView = try XCTUnwrap(original.contentView as? NSHostingView<SpaceChooserView>)
        XCTAssertTrue(initialView.rootView.isStandalone)
        XCTAssertEqual(initialView.rootView.authenticationHost, "site-0.test")
        coordinator.cancelAuthenticationKioskSelection(second)
        XCTAssertTrue(visibleChoosers().first === original)
        coordinator.cancelAuthenticationKioskSelection(first)
        let next = try XCTUnwrap(visibleChoosers().first)
        XCTAssertFalse(next === original)
        let hosting = try XCTUnwrap(next.contentView as? NSHostingView<SpaceChooserView>)
        XCTAssertEqual(hosting.rootView.authenticationHost, "site-2.test")
        next.performClose(nil)
        let last = try XCTUnwrap(visibleChoosers().first)
        let lastHosting = try XCTUnwrap(last.contentView as? NSHostingView<SpaceChooserView>)
        XCTAssertEqual(lastHosting.rootView.authenticationHost, "site-3.test")
        lastHosting.rootView.onChoose(target)
        XCTAssertEqual(choices, [nil, target])
        XCTAssertTrue(visibleChoosers().isEmpty)
    }

    func testOnlyHostedChooserDismissesOnMarginClick() throws {
        let window = makeWindow(frame: NSRect(x: 120, y: 120, width: 360, height: 240))
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        NSApp.activate(ignoringOtherApps: true)
        defer { window.close() }
        let item = SpaceChooserItem(id: "work", name: "Work", iconName: "briefcase", isCurrent: false,
                                    startsSection: false, themeColor: .gray, textColor: .primary)
        var choices: [String?] = []
        for standalone in [false, true] {
            let view = SpaceChooserView(items: [item], defaultSpaceId: item.id, boxBackground: .gray,
                                        isStandalone: standalone, authenticationHost: "login.test") { choices.append($0) }
            window.contentView = NSHostingView(rootView: view)
            try clickChooserMargin(in: window)
            XCTAssertEqual(choices, standalone ? [] : [nil])
            choices.removeAll()
        }
    }

    private func clickChooserMargin(in window: NSWindow) throws {
        let content = try XCTUnwrap(window.contentView)
        window.makeKeyAndOrderFront(nil)
        let deadline = Date().addingTimeInterval(1)
        while !window.isKeyWindow, Date() < deadline {
            if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01),
                                          inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
        }
        try XCTSkipUnless(window.isKeyWindow, "The window needs an active desktop to receive mouse gestures")
        content.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let location = content.convert(NSPoint(x: 5, y: content.bounds.midY), to: nil)
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location,
                                                        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                        windowNumber: window.windowNumber, context: nil,
                                                        eventNumber: 1, clickCount: 1, pressure: 1))
            NSApp.sendEvent(event)
        }
        drainThemeUpdates()
    }

    func testReboundAuthenticationKioskKeepsReadOnlyCommands() throws {
        let state = try makeState()
        let destination = try makeState()
        let window = makeWindow(frame: NSRect(x: 0, y: 0, width: 640, height: 640))
        let registry = BrowserWindowControllersManager.shared
        let old = registry.createWindowController(
            window: window, windowId: state.windowId, browserType: .kiosk,
            profileId: state.profileId, account: state.localStore.account,
            presentationRequest: .webAuthenticationSession)
        defer { window.close() }
        registry.rebindWindowControllerForTesting(old, to: destination.localStore.account, migrationReceipt: nil)
        let replacement = try XCTUnwrap(registry.controller(for: state.windowId) as? KioskBrowserWindowController)
        XCTAssertFalse(replacement === old)
        XCTAssertEqual((replacement.browserState as? KioskBrowserState)?.isWebAuthenticationSession, true)
        XCTAssertTrue(replacement.handleCommand(.IDC_FOCUS_LOCATION))
        XCTAssertNil(replacement.omniBoxContainerViewController)
    }

    func testKioskCursorPresentationCentersAndConstrainsFinalFrame() {
        let visibleFrame = NSRect(x: 0, y: 0, width: 1_600, height: 1_000)
        let size = NSSize(width: 800, height: 600)

        let centeredFrame = KioskWindowPresentationGeometry.finalFrame(
            size: size,
            centeredAt: NSPoint(x: 800, y: 500),
            constrainedTo: visibleFrame
        )
        XCTAssertEqual(centeredFrame, NSRect(x: 400, y: 200, width: 800, height: 600))

        let edgeFrame = KioskWindowPresentationGeometry.finalFrame(
            size: size,
            centeredAt: NSPoint(x: 50, y: 950),
            constrainedTo: visibleFrame
        )
        XCTAssertEqual(edgeFrame, NSRect(x: 0, y: 400, width: 800, height: 600))
    }

    func testKioskFrameMovesOnlyWhenOffTargetScreen() {
        let screenFrame = NSRect(x: 1_440, y: 0, width: 1_920, height: 1_080)
        let visibleFrame = NSRect(x: 1_440, y: 0, width: 1_920, height: 1_055)

        let onScreenFrame = NSRect(x: 1_600, y: 100, width: 900, height: 640)
        XCTAssertEqual(
            KioskWindowPresentationGeometry.frame(
                onScreenFrame,
                placedOnScreenFrame: screenFrame,
                visibleFrame: visibleFrame
            ),
            onScreenFrame
        )

        let offScreenFrame = NSRect(x: 100, y: 100, width: 900, height: 640)
        XCTAssertEqual(
            KioskWindowPresentationGeometry.frame(
                offScreenFrame,
                placedOnScreenFrame: screenFrame,
                visibleFrame: visibleFrame
            ),
            NSRect(x: 1_950, y: 207.5, width: 900, height: 640)
        )

        let oversizedFrame = NSRect(x: 0, y: 0, width: 2_400, height: 1_400)
        XCTAssertEqual(
            KioskWindowPresentationGeometry.frame(
                oversizedFrame,
                placedOnScreenFrame: screenFrame,
                visibleFrame: visibleFrame
            ),
            visibleFrame
        )
    }

    func testKioskCascadesRightOfPreviousKiosk() {
        let visibleFrame = NSRect(x: 1_440, y: 0, width: 1_920, height: 1_055)
        let offset = KioskWindowPresentationGeometry.cascadeOffset

        let previousFrame = NSRect(x: 1_600, y: 100, width: 900, height: 640)
        XCTAssertEqual(
            KioskWindowPresentationGeometry.frame(
                cascadedFrom: previousFrame,
                visibleFrame: visibleFrame
            ),
            NSRect(x: 1_600 + offset, y: 100, width: 900, height: 640)
        )

        let rightEdgeFrame = NSRect(
            x: visibleFrame.maxX - 900, y: 100, width: 900, height: 640
        )
        XCTAssertEqual(
            KioskWindowPresentationGeometry.frame(
                cascadedFrom: rightEdgeFrame,
                visibleFrame: visibleFrame
            ),
            NSRect(x: 1_440, y: 100, width: 900, height: 640)
        )
    }

    func testKioskZoomButtonUsesDefaultSpaceAction() throws {
        let state = try makeState()
        let window = makeWindow(
            frame: NSRect(x: 0, y: 0, width: 900, height: 640)
        )
        let controller = KioskBrowserWindowController(
            window: window,
            windowId: state.windowId,
            browserType: .kiosk,
            profileId: state.profileId,
            account: state.localStore.account
        )
        defer {
            window.close()
            withExtendedLifetime(controller) {}
        }

        let zoomButton = try XCTUnwrap(
            window.standardWindowButton(.zoomButton)
        )
        XCTAssertTrue(zoomButton.target === controller)
        XCTAssertEqual(
            zoomButton.action,
            NSSelectorFromString("openFocusedTabInDefaultSpace:")
        )
    }

    func testKioskWindowWithoutSavedFrameUsesDefaultSize() throws {
        let autosaveName = KioskWindowFramePersistence.autosaveName
        NSWindow.removeFrame(usingName: autosaveName)
        defer { NSWindow.removeFrame(usingName: autosaveName) }

        let state = try makeState()
        let window = makeWindow(
            frame: NSRect(x: 0, y: 0, width: 900, height: 640)
        )
        let controller = KioskBrowserWindowController(
            window: window,
            windowId: state.windowId,
            browserType: .kiosk,
            profileId: state.profileId,
            account: state.localStore.account
        )
        defer {
            window.close()
            withExtendedLifetime(controller) {}
        }

        XCTAssertEqual(
            window.contentRect(forFrameRect: window.frame).size,
            KioskBrowserWindowController.defaultContentSize
        )
    }

    func testKioskWindowRemainsWindowedInExistingFullscreenSpace() throws {
        let state = try makeState()
        let window = makeWindow(
            frame: NSRect(x: 0, y: 0, width: 900, height: 640)
        )
        window.collectionBehavior = [
            .managed,
            .participatesInCycle,
            .fullScreenPrimary,
        ]
        let controller = KioskBrowserWindowController(
            window: window,
            windowId: state.windowId,
            browserType: .kiosk,
            profileId: state.profileId,
            account: state.localStore.account
        )
        defer {
            window.close()
            withExtendedLifetime(controller) {}
        }

        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenAuxiliary))
        XCTAssertFalse(window.collectionBehavior.contains(.fullScreenPrimary))
        XCTAssertFalse(window.collectionBehavior.contains(.fullScreenNone))
        XCTAssertTrue(window.collectionBehavior.contains(.managed))
        XCTAssertTrue(window.collectionBehavior.contains(.participatesInCycle))
    }

    func testKioskOmniBoxIsCentered() throws {
        let state = try makeState()
        let window = makeWindow(
            frame: NSRect(x: 0, y: 0, width: 640, height: 640)
        )
        let controller = KioskBrowserWindowController(
            window: window,
            windowId: state.windowId,
            browserType: .kiosk,
            profileId: state.profileId,
            account: state.localStore.account
        )
        defer {
            window.close()
            withExtendedLifetime(controller) {}
        }

        window.makeKeyAndOrderFront(nil)
        controller.presentOmniBoxCentered()

        let omniBoxContainer = try XCTUnwrap(
            controller.omniBoxContainerViewController
        )
        XCTAssertFalse(omniBoxContainer.isAnchoredToAddressBarForTesting)

        let frameUpdated = expectation(description: "Omnibox frame updated")
        DispatchQueue.main.async {
            let containerBounds = omniBoxContainer.view.bounds
            let omniBoxFrame = omniBoxContainer.omniBoxController?.view.frame
                ?? .zero
            XCTAssertEqual(
                omniBoxFrame.midX,
                containerBounds.midX,
                accuracy: 0.5
            )
            XCTAssertGreaterThanOrEqual(omniBoxFrame.minX, 20)
            XCTAssertGreaterThanOrEqual(
                containerBounds.maxX - omniBoxFrame.maxX,
                20
            )
            frameUpdated.fulfill()
        }
        wait(for: [frameUpdated], timeout: 1)
    }

    func testKioskAddressClickPrefillsPhiBrandedURL() throws {
        let state = try makeState()
        let window = makeWindow(
            frame: NSRect(x: 0, y: 0, width: 640, height: 640)
        )
        let controller = KioskBrowserWindowController(
            window: window,
            windowId: state.windowId,
            browserType: .kiosk,
            profileId: state.profileId,
            account: state.localStore.account
        )
        defer {
            window.close()
            withExtendedLifetime(controller) {}
        }
        controller.browserState.handleNewTabFromChromium(Tab(
            guid: 42,
            url: "chrome://settings/privacy",
            isActive: false,
            index: 0,
            windowId: state.windowId
        ))
        let contentController = try XCTUnwrap(
            controller.contentViewController as? KioskBrowserContentViewController
        )
        let addressField = try XCTUnwrap(
            contentController.addressBarAnchorView.subviews
                .compactMap { $0 as? NSTextField }
                .first
        )
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))

        addressField.mouseDown(with: event)

        let omniBoxView = try XCTUnwrap(
            controller.omniBoxContainerViewController?.omniBoxController?.view
        )
        XCTAssertEqual(
            findTextField(in: omniBoxView)?.stringValue,
            "phi://settings/privacy"
        )
    }

    func testKioskFocusLocationPrefillsPhiBrandedURL() throws {
        let state = try makeState()
        let window = makeWindow(
            frame: NSRect(x: 0, y: 0, width: 640, height: 640)
        )
        let controller = KioskBrowserWindowController(
            window: window,
            windowId: state.windowId,
            browserType: .kiosk,
            profileId: state.profileId,
            account: state.localStore.account
        )
        defer {
            window.close()
            withExtendedLifetime(controller) {}
        }
        controller.browserState.handleNewTabFromChromium(Tab(
            guid: 42,
            url: "chrome://settings/privacy",
            isActive: false,
            index: 0,
            windowId: state.windowId
        ))

        XCTAssertTrue(controller.handleCommand(.IDC_FOCUS_LOCATION))

        let omniBoxView = try XCTUnwrap(
            controller.omniBoxContainerViewController?.omniBoxController?.view
        )
        XCTAssertEqual(
            findTextField(in: omniBoxView)?.stringValue,
            "phi://settings/privacy"
        )
    }

    func testToolbarControlsShareTrafficLightCenterLine() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
            styleMask: [
                .titled,
                .closable,
                .miniaturizable,
                .resizable,
                .fullSizeContentView,
            ],
            backing: .buffered,
            defer: false
        )
        window.toolbar = NSToolbar(
            identifier: NSToolbar.Identifier("KioskBrowserToolbarTest")
        )
        window.toolbarStyle = .unifiedCompact
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden

        let contentView = try XCTUnwrap(window.contentView)
        let trafficLightButtons = try [
            NSWindow.ButtonType.closeButton,
            .miniaturizeButton,
            .zoomButton,
        ].map { buttonType in
            try XCTUnwrap(window.standardWindowButton(buttonType))
        }
        let originalButtonFrames = trafficLightButtons.map(\.frame)
        let titlebarContainer = try XCTUnwrap(
            trafficLightButtons[0].superview?.superview
        )
        let originalTitlebarContainerFrame = titlebarContainer.frame

        let positioner = TrafficLightPositioner(
            window: window,
            centerFromWindowTop: KioskBrowserToolbar.trafficLightCenterFromWindowTop
        )
        positioner.start()

        func assertTrafficLightsAreOnToolbarCenterLine() throws {
            for button in trafficLightButtons {
                let titlebarView = try XCTUnwrap(button.superview)
                let centerY = titlebarView.convert(
                    NSPoint(x: button.frame.midX, y: button.frame.midY),
                    to: nil
                ).y
                XCTAssertEqual(
                    contentView.bounds.maxY - centerY,
                    KioskBrowserToolbar.preferredHeight / 2,
                    accuracy: 0.5
                )
            }
            XCTAssertEqual(
                titlebarContainer.frame.height,
                KioskBrowserToolbar.preferredHeight,
                accuracy: 0.5
            )
        }

        try assertTrafficLightsAreOnToolbarCenterLine()
        XCTAssertEqual(
            titlebarContainer.frame.maxY,
            originalTitlebarContainerFrame.maxY,
            accuracy: 0.5
        )

        for (button, frame) in zip(trafficLightButtons, originalButtonFrames) {
            button.frame = frame
        }
        try assertTrafficLightsAreOnToolbarCenterLine()

        titlebarContainer.frame = originalTitlebarContainerFrame
        try assertTrafficLightsAreOnToolbarCenterLine()

        let toolbar = KioskBrowserToolbar(state: try makeState())
        toolbar.frame = NSRect(
            x: 0,
            y: contentView.bounds.maxY - KioskBrowserToolbar.preferredHeight,
            width: contentView.bounds.width,
            height: KioskBrowserToolbar.preferredHeight
        )
        contentView.addSubview(toolbar)

        toolbar.layoutSubtreeIfNeeded()

        let closeButton = trafficLightButtons[0]
        let trafficLightCenterY = toolbar.convert(
            NSPoint(x: closeButton.bounds.midX, y: closeButton.bounds.midY),
            from: closeButton
        ).y
        XCTAssertEqual(toolbar.controlCenterYsForTesting.count, 3)
        for centerY in toolbar.controlCenterYsForTesting {
            XCTAssertEqual(
                centerY,
                toolbar.bounds.midY,
                accuracy: 0.5
            )
            XCTAssertEqual(
                centerY,
                trafficLightCenterY,
                accuracy: 0.5
            )
        }
        positioner.stop(restoringPlacement: false)
    }

    private func makeWindow(frame: NSRect) -> NSWindow {
        NSWindow(
            contentRect: frame,
            styleMask: [
                .titled,
                .closable,
                .miniaturizable,
                .resizable,
            ],
            backing: .buffered,
            defer: false
        )
    }

    func testKioskStateDrivesExistingOmniBoxController() throws {
        let state = try makeState()
        let tab = Tab(
            guid: 42,
            url: "https://example.com",
            isActive: false,
            index: 0,
            windowId: state.windowId
        )
        state.handleNewTabFromChromium(tab)
        let container = OmniBoxContainerViewController(browserState: state)
        let omniBox = try XCTUnwrap(container.omniBoxController)

        omniBox.updateStatus(with: tab, suppressAutomaticSearch: true)

        XCTAssertTrue(omniBox.openningFromCurrenTab)
    }

    func testKioskOmniBoxHidesAboutBlankFromInput() throws {
        let state = try makeState()
        let tab = Tab(
            guid: 42,
            url: "about:blank",
            isActive: false,
            index: 0,
            windowId: state.windowId
        )
        state.handleNewTabFromChromium(tab)
        let viewModel = OmniBoxViewModel(windowState: state)
        viewModel.updateInputText("previous value")

        viewModel.updateStatus(with: tab, suppressAutomaticSearch: true)

        XCTAssertEqual(viewModel.state.inputText, "")
        XCTAssertTrue(viewModel.opennedFromCurrentTab)
    }

    func testKioskOmniBoxHidesSwitchToTabHint() throws {
        let state = try makeState()
        let container = OmniBoxContainerViewController(browserState: state)
        let omniBox = try XCTUnwrap(container.omniBoxController)
        let suggestion = OmniBoxSuggestion(
            type: .url,
            title: "Example",
            url: "https://example.com",
            index: 0,
            stringToFill: "https://example.com",
            swapContentsAndDescription: false,
            hasTabMatch: true
        )
        let kioskCell = OmniBoxSuggestionCellView(
            suggestion: suggestion,
            index: 0,
            showsSwitchToTabHint: omniBox.showsSwitchToTabHintForTesting
        )
        let regularCell = OmniBoxSuggestionCellView(
            suggestion: suggestion,
            index: 0,
            showsSwitchToTabHint: true
        )

        XCTAssertFalse(omniBox.showsSwitchToTabHintForTesting)
        XCTAssertTrue(kioskCell.isSwitchToTabViewHiddenForTesting)
        XCTAssertFalse(regularCell.isSwitchToTabViewHiddenForTesting)
    }

    func testKioskOmniBoxMountsInTheWindowAndLeavesOnDismissal() throws {
        let state = try makeState()
        let window = makeWindow(
            frame: NSRect(x: 0, y: 0, width: 640, height: 480)
        )
        let controller = BrowserWindowController(
            window: window,
            windowId: state.windowId,
            browserType: .kiosk,
            profileId: state.profileId,
            spaceId: state.spaceId,
            account: state.localStore.account,
            browserState: state
        )
        controller.adoptOwnWindow(content: KioskBrowserContentViewController(state: state))
        defer {
            window.close()
            withExtendedLifetime(controller) {}
        }

        window.makeKeyAndOrderFront(nil)
        controller.toggleOmniBox(fromAddressBar: false)

        // A view of the window, never a window of its own: that would lift
        // the omnibox out of the window's stacking and key ownership.
        XCTAssertTrue(controller.omnibackgroundView.window === window)
        XCTAssertTrue((window.childWindows ?? []).isEmpty)

        controller.omniBoxContainerViewController?.hideOmniBox()

        // A dismissed omnibox leaves nothing over the window.
        XCTAssertNil(controller.omnibackgroundView.superview)
    }

    func testExtensionSidePanelMountsAndDetachesSynchronously() throws {
        let state = try makeState()
        let controller = KioskBrowserContentViewController(state: state)
        _ = controller.view
        let nativeView = NSView()
        let wrapper = KioskTestWebContentWrapper(urlString: nil)
        wrapper.nativeView = nativeView
        let panel = BrowserState.ExtensionSidePanelState(
            extensionId: "test-extension",
            displayName: "Test Extension",
            iconPNG: nil,
            wrapper: wrapper
        )

        state.updateExtensionSidePanel(panel)

        let panelView = try XCTUnwrap(
            controller.extensionSidePanelViewForTesting
        )
        XCTAssertTrue(nativeView.superview === panelView.contentHostView)

        state.updateExtensionSidePanel(nil)

        XCTAssertNil(controller.extensionSidePanelViewForTesting)
        XCTAssertNil(nativeView.superview)
    }

    private func makeState(
        profileId: String = LocalStore.defaultProfileId,
        isIncognito: Bool = false,
        isWebAuthenticationSession: Bool = false
    ) throws -> KioskBrowserState {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        temporaryDirectories.append(directory)
        let account = Account(userID: UUID().uuidString)
        let store = LocalStore(
            account: account,
            storeDirectoryURL: directory,
            presentsCompatibilityAlerts: false
        )
        return KioskBrowserState(
            windowId: 73,
            localStore: store,
            profileId: profileId,
            isIncognito: isIncognito,
            isWebAuthenticationSession: isWebAuthenticationSession
        )
    }

    private func findTextField(in view: NSView) -> NSTextField? {
        if let textField = view as? NSTextField {
            return textField
        }
        for subview in view.subviews {
            if let textField = findTextField(in: subview) {
                return textField
            }
        }
        return nil
    }

    private func containsThemedHostingView(in view: NSView) -> Bool {
        if view is ThemedHostingView {
            return true
        }
        return view.subviews.contains(where: containsThemedHostingView)
    }
}

private final class KioskTestWebContentWrapper: NSObject, WebContentWrapper {
    let mediaControls: PhiMediaControls = InactiveMediaControlsStub()
    @objc dynamic weak var nativeView: NSView?
    @objc dynamic var isLoading = false
    @objc dynamic var loadingState = PhiTabLoadingState(rawValue: 0)!
    @objc dynamic var isFocused = false
    @objc dynamic var loadProgress: CGFloat = 1
    @objc dynamic var favIconURL: String?
    @objc dynamic var favIconData: Data?
    @objc dynamic var favIconRevision = 0
    @objc dynamic var canGoBack = false
    @objc dynamic var canGoForward = false
    @objc dynamic var title: String?
    @objc dynamic var urlString: String?
    @objc dynamic var securityInfo: [String: Any]?
    @objc dynamic var isCurrentlyAudible = false
    @objc dynamic var isAudioMuted = false
    @objc dynamic var isMediaSessionMuted = false
    @objc dynamic var isCapturingAudio = false
    @objc dynamic var isCapturingVideo = false
    @objc dynamic var isCapturingWindow = false
    @objc dynamic var isCapturingDisplay = false
    @objc dynamic var isCapturingTab = false
    @objc dynamic var isBeingMirrored = false
    @objc dynamic var isSharingScreen = false
    @objc dynamic var isInContentFullscreen = false
    @objc dynamic var isDiscarded = false
    @objc dynamic var isUnloaded = false
    @objc dynamic var isDistillable = false
    @objc dynamic var pageColor: NSColor?
    @objc dynamic var devToolsTargetId: String?

    private(set) var navigatedURLs: [String] = []

    init(urlString: String?) {
        self.urlString = urlString
        super.init()
    }

    func checkPageLacksDarkAppearance(completion: @escaping (Bool) -> Void) {
        completion(false)
    }

    func checkPageIsDarkened(completion: @escaping (Bool) -> Void) {
        completion(false)
    }

    func requestAccessibilityTreeSnapshot(
        withMinimumPages minimumPages: Int,
        timeoutMs: Int,
        completion: @escaping ([String: Any]?) -> Void
    ) {
        completion(nil)
    }

    func close() {}
    func reload() {}
    func reloadBypassingCache() {}
    func goBack() {}
    func goForward() {}
    func goBackInNewTab(foreground: Bool) {}
    func goForwardInNewTab(foreground: Bool) {}
    func reloadClearingCache() {}
    var isDevToolsOpen: Bool { false }
    func navigationHistoryEntries(forward: Bool) -> [any PhiNavigationHistoryEntry] { [] }
    func goToNavigationHistoryEntry(uniqueId: Int) {}
    func goToNavigationHistoryEntryInNewTab(uniqueId: Int, foreground: Bool) {}
    func stopLoading() {}
    func navigate(toURL urlString: String) {
        navigatedURLs.append(urlString)
        self.urlString = urlString
    }
    private(set) var inPlaceNavigatedURLs: [String] = []
    func navigateInPlace(toURL urlString: String) {
        inPlaceNavigatedURLs.append(urlString)
        self.urlString = urlString
    }
    func setAsActiveTab() {}
    func moveSelf(to newIndex: Int, selectAfterMove: Bool) {}
    func moveSelf(toNewWindow activateNewWindow: Bool) {}
    func moveSelf(toWindow targetWindowId: Int64, at insertIndex: Int) {}
    func moveSelf(
        toWindow targetWindowId: Int64,
        andAddToGroupTokenHex targetGroupTokenHex: String,
        beforeTabId anchorTabId: Int64
    ) {}
    func moveSelf(
        toWindow targetWindowId: Int64,
        andAddToGroupTokenHex targetGroupTokenHex: String,
        afterTabId anchorTabId: Int64
    ) {}
    func moveSplit(toNewWindow activateNewWindow: Bool) {}
    func moveSplit(toWindow targetWindowId: Int64, at insertIndex: Int) {}
    func updateTabCustomTitle(_ title: String) {}
    func updateTabCustomIcon(_ icon: String) {}
    func updateTabCustomValue(_ customValue: String) {}
    func updateIsPeekSurface(_ isPeekSurface: Bool) {}
    func updateIsPeekPresented(_ presented: Bool) {}
    func focus() {}
    func restoreFocus() {}
    func updateSecurityState(_ securityState: [AnyHashable: Any]) {}
    func toggleAudioMuted() {}
    func setAudioMuted(_ muted: Bool) {}
    func muteAudio() {}
    func unmuteAudio() {}
}
