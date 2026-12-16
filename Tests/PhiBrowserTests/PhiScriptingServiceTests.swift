// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import XCTest
@testable import Phi

@MainActor
final class PhiScriptingServiceTests: XCTestCase {
    private final class Recorder {
        var calls: [String] = []
    }

    func testJSONSerializationPreservesUnicodeQuotesBackslashesAndMissingURL() throws {
        let longTitle = String(repeating: "中文 \\\" \\\\ ", count: 1_024)
        let tab = PhiScriptingTabSnapshot(
            id: "1",
            windowId: "2",
            spaceId: "space",
            title: longTitle,
            url: nil,
            isActive: true,
            isPinned: false
        )
        let json = PhiScriptingJSON.string(from: [
            "schemaVersion": 1,
            "ok": true,
            "tabs": [tab.jsonObject],
        ])
        let data = try XCTUnwrap(json.data(using: .utf8))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tabs = try XCTUnwrap(object["tabs"] as? [[String: Any]])

        XCTAssertEqual(tabs.first?["title"] as? String, longTitle)
        XCTAssertTrue(tabs.first?["url"] is NSNull)
    }

    func testJSONSerializationRebrandsChromeURLsForAllReturnedTabTypes() throws {
        let openedTab = PhiScriptingTabSnapshot(
            id: "tab",
            windowId: "window",
            spaceId: "space",
            title: "Settings",
            url: "chrome://settings/privacy?source=raycast",
            isActive: false,
            isPinned: false
        )
        let pinnedTab = PhiScriptingPinnedTabSnapshot(
            id: "pin",
            scope: .space,
            ownerSpaceId: "space",
            spaceIds: ["space"],
            title: "Downloads",
            url: "chrome://downloads",
            secondary: PhiScriptingSavedPaneSnapshot(
                id: "pin-secondary",
                title: "History",
                url: "chrome://history"
            )
        )
        let bookmark = PhiScriptingBookmarkSnapshot(
            id: "bookmark",
            spaceId: "space",
            title: "Example",
            url: "https://example.com",
            secondary: PhiScriptingSavedPaneSnapshot(
                id: "bookmark-secondary",
                title: "Bookmarks",
                url: "phi://bookmarks"
            )
        )

        XCTAssertEqual(openedTab.jsonObject["url"] as? String, "phi://settings/privacy?source=raycast")
        XCTAssertEqual(pinnedTab.jsonObject["url"] as? String, "phi://downloads")
        XCTAssertEqual(
            (pinnedTab.jsonObject["secondary"] as? [String: Any])?["url"] as? String,
            "phi://history"
        )
        XCTAssertEqual(bookmark.jsonObject["url"] as? String, "https://example.com")
        XCTAssertEqual(
            (bookmark.jsonObject["secondary"] as? [String: Any])?["url"] as? String,
            "phi://bookmarks"
        )
    }

    func testJSONSerializationReturnsVersionedFailureForUnsupportedValues() throws {
        let json = PhiScriptingJSON.string(from: ["unsupported": Date()])
        let data = try XCTUnwrap(json.data(using: .utf8))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let error = try XCTUnwrap(object["error"] as? [String: Any])

        XCTAssertEqual(object["schemaVersion"] as? Int, 1)
        XCTAssertEqual(object["ok"] as? Bool, false)
        XCTAssertEqual(error["code"] as? String, "serialization_failed")
    }

    func testListSpacesAndActiveSpacePreserveProfileAndOpenState() throws {
        let service = makeService(recorder: Recorder())
        let response = service.listSpaces()
        let spaces = try XCTUnwrap(response["spaces"] as? [[String: Any]])

        XCTAssertEqual(spaces.count, 2)
        XCTAssertEqual(spaces[0]["profileName"] as? String, "Personal")
        XCTAssertEqual(spaces[0]["colorHex"] as? String, "#112233")
        XCTAssertEqual(spaces[0]["iconData"] as? String, "aWNvbi1h")
        XCTAssertEqual(spaces[0]["isOpen"] as? Bool, true)
        XCTAssertEqual(spaces[1]["isActive"] as? Bool, true)

        let active = service.getActiveSpace()
        let activeSpace = try XCTUnwrap(active["space"] as? [String: Any])
        XCTAssertEqual(activeSpace["id"] as? String, "space-b")
        XCTAssertEqual(activeSpace["profileId"] as? String, "Profile 1")
    }

    func testSpaceIconDataIsTwentyPointRetinaPNG() throws {
        let encoded = try XCTUnwrap(
            PhiScriptingService.spaceIconData(for: "rectangle.stack")
        )
        let data = try XCTUnwrap(Data(base64Encoded: encoded))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))

        XCTAssertEqual(bitmap.pixelsWide, 40)
        XCTAssertEqual(bitmap.pixelsHigh, 40)
    }

    func testListTabsScopesAllCurrentAndSpaceWithoutChangingRouting() throws {
        let recorder = Recorder()
        let service = makeService(recorder: recorder)

        let all = service.listTabs(scope: .all)
        let current = service.listTabs(scope: .current)
        let space = service.listTabs(scope: .space("space-b"))

        XCTAssertEqual(tabIds(in: all), ["11", "22"])
        XCTAssertEqual(tabIds(in: current), ["22"])
        XCTAssertEqual(tabIds(in: space), ["22"])
        XCTAssertEqual(pinnedTabIds(in: all), ["pin-shared"])
        XCTAssertEqual(pinnedTabIds(in: current), ["pin-shared"])
        XCTAssertEqual(pinnedTabIds(in: space), ["pin-shared"])
        XCTAssertEqual(bookmarkIds(in: all), ["bookmark-a", "bookmark-b"])
        XCTAssertEqual(bookmarkIds(in: current), ["bookmark-b"])
        XCTAssertEqual(bookmarkIds(in: space), ["bookmark-b"])
        XCTAssertTrue(all["targetSpaceId"] is NSNull)
        XCTAssertEqual(current["targetSpaceId"] as? String, "space-b")
        XCTAssertEqual(space["targetSpaceId"] as? String, "space-b")
        XCTAssertTrue(recorder.calls.isEmpty)
    }

    func testSavedItemQueriesUseTheRequestedSpaceBoundary() {
        let recorder = Recorder()
        var dependencies = makeDependencies(recorder: recorder)
        var requestedSpaceIds: [String?] = []
        dependencies.savedItems = { targetSpaceId in
            requestedSpaceIds.append(targetSpaceId)
            return self.savedItems(
                from: self.makeSnapshot(),
                targetSpaceId: targetSpaceId
            )
        }
        let service = PhiScriptingService(dependencies: dependencies)

        _ = service.listTabs(scope: .all)
        _ = service.listTabs(scope: .current)
        _ = service.listTabs(scope: .space("space-a"))
        _ = service.openPinnedTab(
            spaceId: "space-a",
            pinnedTabId: "pin-shared"
        )
        _ = service.openBookmark(
            spaceId: "space-b",
            bookmarkId: "bookmark-b"
        )

        XCTAssertEqual(
            requestedSpaceIds,
            [nil, "space-b", "space-a", "space-a", "space-b"]
        )
    }

    func testCurrentScopeIncludesEveryOpenWindowForTheActiveSpace() {
        let recorder = Recorder()
        var dependencies = makeDependencies(recorder: recorder)
        dependencies.snapshot = {
            let snapshot = self.makeSnapshot()
            let extraTab = PhiScriptingTabSnapshot(
                id: "33",
                windowId: "300",
                spaceId: "space-b",
                title: "Third",
                url: "https://third.example",
                isActive: false,
                isPinned: false
            )
            return PhiScriptingSnapshot(
                spaces: snapshot.spaces,
                windows: snapshot.windows + [
                    PhiScriptingWindowSnapshot(
                        id: "300",
                        spaceId: "space-b",
                        tabs: [extraTab]
                    ),
                ],
                pinnedTabs: snapshot.pinnedTabs,
                bookmarks: snapshot.bookmarks,
                activeWindowId: snapshot.activeWindowId
            )
        }
        let service = PhiScriptingService(dependencies: dependencies)

        XCTAssertEqual(
            tabIds(in: service.listTabs(scope: .current)),
            ["22", "33"]
        )
    }

    func testTabMutationRequiresMatchingWindowAndTabPair() {
        let recorder = Recorder()
        let service = makeService(recorder: recorder)

        let stale = service.closeTab(windowId: "100", tabId: "22")
        let valid = service.closeTab(windowId: "200", tabId: "22")

        XCTAssertEqual(errorCode(in: stale), "tab_not_found")
        XCTAssertEqual(valid["ok"] as? Bool, true)
        XCTAssertEqual(recorder.calls, ["close:200:22"])
    }

    func testPageAndSplitActionsRouteMatchingWindowAndTabPair() {
        let recorder = Recorder()
        let service = makeService(recorder: recorder)

        let forceReload = service.forceReloadTab(windowId: "200", tabId: "22")
        let addSplit = service.addSplitView(windowId: "200", tabId: "22")

        XCTAssertEqual(forceReload["ok"] as? Bool, true)
        XCTAssertEqual(forceReload["outcome"] as? String, "completed")
        XCTAssertEqual(addSplit["ok"] as? Bool, true)
        XCTAssertEqual(addSplit["outcome"] as? String, "completed")
        XCTAssertEqual(recorder.calls, [
            "force-reload:200:22",
            "add-split:200:22",
        ])
    }

    func testActivateWindowRequiresAListedSystemWindow() {
        let recorder = Recorder()
        let service = makeService(recorder: recorder)

        let stale = service.activateWindow(systemWindowId: 999)
        let valid = service.activateWindow(systemWindowId: 503)

        XCTAssertEqual(errorCode(in: stale), "window_not_found")
        XCTAssertEqual(valid["ok"] as? Bool, true)
        XCTAssertEqual(recorder.calls, ["activate-window:503"])
    }

    func testAddSplitViewRefusesAFullSplitWithAKnownCodeAndReason() throws {
        let recorder = Recorder()
        var dependencies = makeDependencies(recorder: recorder)
        dependencies.snapshot = {
            let snapshot = self.makeSnapshot()
            let fullPane = PhiScriptingTabSnapshot(
                id: "33",
                windowId: "100",
                spaceId: "space-a",
                title: "Pane",
                url: "https://pane.example",
                isActive: false,
                isPinned: false,
                split: PhiScriptingTabSplitSnapshot(id: "split", title: nil, paneIndex: 3, paneCount: 4)
            )
            let joinablePane = PhiScriptingTabSnapshot(
                id: "44",
                windowId: "100",
                spaceId: "space-a",
                title: "Pane",
                url: "https://pane.example",
                isActive: false,
                isPinned: false,
                split: PhiScriptingTabSplitSnapshot(id: "other", title: nil, paneIndex: 0, paneCount: 3)
            )
            return PhiScriptingSnapshot(
                spaces: snapshot.spaces,
                windows: [
                    PhiScriptingWindowSnapshot(id: "100", spaceId: "space-a", tabs: [fullPane, joinablePane]),
                ],
                activeWindowId: "100"
            )
        }
        let service = PhiScriptingService(dependencies: dependencies)

        let full = service.addSplitView(windowId: "100", tabId: "33")
        let joinable = service.addSplitView(windowId: "100", tabId: "44")

        let error = try XCTUnwrap(full["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "operation_failed")
        XCTAssertEqual(error["reason"] as? String, "split_full")
        XCTAssertEqual(joinable["ok"] as? Bool, true)
        XCTAssertEqual(recorder.calls, ["add-split:100:44"])
    }

    func testTabJSONCarriesSplitAndGroupOrNull() {
        let plain = PhiScriptingTabSnapshot(
            id: "1",
            windowId: "2",
            spaceId: "space",
            title: "Plain",
            url: nil,
            isActive: false,
            isPinned: false
        )
        let pane = PhiScriptingTabSnapshot(
            id: "3",
            windowId: "2",
            spaceId: "space",
            title: "Pane",
            url: nil,
            isActive: true,
            isPinned: false,
            split: PhiScriptingTabSplitSnapshot(id: "split", title: "Research", paneIndex: 2, paneCount: 3),
            group: PhiScriptingTabGroupSnapshot(id: "group", title: nil)
        )

        XCTAssertTrue(plain.jsonObject["split"] is NSNull)
        XCTAssertTrue(plain.jsonObject["group"] is NSNull)
        let split = pane.jsonObject["split"] as? [String: Any]
        XCTAssertEqual(split?["id"] as? String, "split")
        XCTAssertEqual(split?["title"] as? String, "Research")
        XCTAssertEqual(split?["paneIndex"] as? Int, 2)
        XCTAssertEqual(split?["paneCount"] as? Int, 3)
        let group = pane.jsonObject["group"] as? [String: Any]
        XCTAssertEqual(group?["id"] as? String, "group")
        XCTAssertTrue(group?["title"] is NSNull)
    }

    func testSavedItemPanesListEveryPaneAndKeepSecondary() {
        let pane = { (id: String) in
            PhiScriptingSavedPaneSnapshot(id: id, title: id, url: "https://\(id).example")
        }
        let solo = PhiScriptingPinnedTabSnapshot(
            id: "pin",
            scope: .space,
            ownerSpaceId: "space",
            spaceIds: ["space"],
            title: "Pin",
            url: "https://pin.example",
            secondary: nil
        )
        let wide = PhiScriptingBookmarkSnapshot(
            id: "bookmark",
            spaceId: "space",
            title: "Bookmark",
            url: "https://bookmark.example",
            secondary: pane("second"),
            extraPanes: [pane("third"), pane("fourth")],
            folderPath: ["Work", "Docs"]
        )

        let soloPanes = solo.jsonObject["panes"] as? [[String: Any]] ?? []
        XCTAssertEqual(soloPanes.compactMap { $0["id"] as? String }, ["pin"])
        let widePanes = wide.jsonObject["panes"] as? [[String: Any]] ?? []
        XCTAssertEqual(widePanes.compactMap { $0["id"] as? String }, ["bookmark", "second", "third", "fourth"])
        XCTAssertEqual((wide.jsonObject["secondary"] as? [String: Any])?["id"] as? String, "second")
        XCTAssertEqual(wide.jsonObject["folderPath"] as? [String], ["Work", "Docs"])
    }

    func testPinnedSplitGroupingFollowsPaneListsAndPartnerLinks() {
        typealias Row = PhiScriptingPinnedSplitGrouping.Row
        let rows = [
            Row(guid: "solo", partnerGuid: nil, paneGuids: []),
            Row(guid: "a", partnerGuid: nil, paneGuids: ["a", "b", "c"]),
            // A member whose own list was never written still joins.
            Row(guid: "b", partnerGuid: nil, paneGuids: []),
            Row(guid: "c", partnerGuid: nil, paneGuids: ["a", "b", "c"]),
            Row(guid: "pair-1", partnerGuid: "pair-2", paneGuids: []),
            Row(guid: "pair-2", partnerGuid: "pair-1", paneGuids: []),
            // Only the second half of this pair kept its link.
            Row(guid: "half-1", partnerGuid: nil, paneGuids: []),
            Row(guid: "half-2", partnerGuid: "half-1", paneGuids: []),
            // A link to a row that is not here leaves the pin on its own.
            Row(guid: "dangling", partnerGuid: "missing", paneGuids: []),
        ]

        XCTAssertEqual(
            PhiScriptingPinnedSplitGrouping.items(rows),
            [[0], [1, 2, 3], [4, 5], [6, 7], [8]]
        )
    }

    func testSavedItemActionsRequireMatchingSpaceAndOpaqueIdentifier() {
        let recorder = Recorder()
        let service = makeService(recorder: recorder)

        let stalePin = service.openPinnedTab(
            spaceId: "space-a",
            pinnedTabId: "missing"
        )
        let staleBookmark = service.openBookmark(
            spaceId: "space-b",
            bookmarkId: "bookmark-a"
        )
        let pin = service.openPinnedTab(
            spaceId: "space-a",
            pinnedTabId: "pin-shared"
        )
        let bookmark = service.openBookmark(
            spaceId: "space-a",
            bookmarkId: "bookmark-a"
        )

        XCTAssertEqual(errorCode(in: stalePin), "tab_not_found")
        XCTAssertEqual(errorCode(in: staleBookmark), "tab_not_found")
        XCTAssertEqual(pin["ok"] as? Bool, true)
        XCTAssertEqual(bookmark["ok"] as? Bool, true)
        XCTAssertEqual(recorder.calls, [
            "open-pin:space-a:pin-shared",
            "open-bookmark:space-a:bookmark-a",
        ])
    }

    func testClosedSpaceReturnsSuccessfulEmptyTabList() throws {
        let recorder = Recorder()
        var dependencies = makeDependencies(recorder: recorder)
        dependencies.snapshot = {
            let snapshot = self.makeSnapshot()
            let closedSpace = PhiScriptingSpaceSnapshot(
                id: "space-closed",
                title: "Closed",
                profileId: "Default",
                profileName: "Personal",
                colorHex: "#778899",
                iconData: nil,
                isActive: false,
                isOpen: false
            )
            return PhiScriptingSnapshot(
                spaces: snapshot.spaces + [closedSpace],
                windows: snapshot.windows,
                pinnedTabs: [
                    PhiScriptingPinnedTabSnapshot(
                        id: "pin-closed",
                        scope: .space,
                        ownerSpaceId: "space-closed",
                        spaceIds: ["space-closed"],
                        title: "Closed Pin",
                        url: "https://pin-closed.example",
                        secondary: nil
                    ),
                ],
                bookmarks: [
                    PhiScriptingBookmarkSnapshot(
                        id: "bookmark-closed",
                        spaceId: "space-closed",
                        title: "Closed Bookmark",
                        url: "https://bookmark-closed.example",
                        secondary: nil
                    ),
                ],
                activeWindowId: snapshot.activeWindowId
            )
        }
        let closedSnapshot = dependencies.snapshot
        dependencies.savedItems = { targetSpaceId in
            let snapshot = closedSnapshot()
            return self.savedItems(
                from: snapshot,
                targetSpaceId: targetSpaceId
            )
        }
        let service = PhiScriptingService(dependencies: dependencies)
        let response = service.listTabs(scope: .space("space-closed"))

        XCTAssertEqual(response["ok"] as? Bool, true)
        XCTAssertEqual(try XCTUnwrap(response["tabs"] as? [[String: Any]]).count, 0)
        XCTAssertEqual(pinnedTabIds(in: response), ["pin-closed"])
        XCTAssertEqual(bookmarkIds(in: response), ["bookmark-closed"])
        XCTAssertTrue(recorder.calls.isEmpty)
    }

    func testActivationAndOpenTabRouteOpaqueIdentifiersUnchanged() {
        let recorder = Recorder()
        let service = makeService(recorder: recorder)

        _ = service.activateSpace(spaceId: "space-b")
        _ = service.activateTab(windowId: "200", tabId: "22")
        _ = service.openTab(address: "quoted \"query\" \\ value", spaceId: "space-a")

        XCTAssertEqual(recorder.calls, [
            "space:space-b",
            "activate:200:22",
            "open:quoted \"query\" \\ value:space-a",
        ])
    }

    func testWindowAndSpaceCommandsRouteAllCreationRequests() {
        let recorder = Recorder()
        let service = makeService(recorder: recorder)

        let normal = newWindowResponse(service)
        let incognito = service.newIncognitoWindow()
        let kiosk = service.newKioskWindow(url: " https://example.com/path ")
        let aboutKiosk = service.newKioskWindow(url: "about:blank")
        let fileKiosk = service.newKioskWindow(url: "file:///tmp/example.html")
        let internalKiosk = service.newKioskWindow(url: "phi://version")
        let domainKiosk = service.newKioskWindow(url: "google.com")
        let searchKiosk = service.newKioskWindow(url: "kiosk browser")
        let omittedURLKiosk = service.newKioskWindow(url: nil)
        let blankURLKiosk = service.newKioskWindow(url: " \n ")
        let incognitoSpace = service.newIncognitoSpace()

        XCTAssertEqual(normal["ok"] as? Bool, true)
        XCTAssertEqual(normal["outcome"] as? String, "completed")
        XCTAssertEqual(normal["systemWindowId"] as? Int, 9001)
        XCTAssertEqual(incognito["ok"] as? Bool, true)
        XCTAssertEqual(kiosk["ok"] as? Bool, true)
        XCTAssertEqual(kiosk["outcome"] as? String, "completed")
        XCTAssertEqual(aboutKiosk["ok"] as? Bool, true)
        XCTAssertEqual(fileKiosk["ok"] as? Bool, true)
        XCTAssertEqual(internalKiosk["ok"] as? Bool, true)
        XCTAssertEqual(domainKiosk["ok"] as? Bool, true)
        XCTAssertEqual(searchKiosk["ok"] as? Bool, true)
        XCTAssertEqual(omittedURLKiosk["ok"] as? Bool, true)
        XCTAssertEqual(blankURLKiosk["ok"] as? Bool, true)
        XCTAssertEqual(incognitoSpace["ok"] as? Bool, true)
        XCTAssertEqual(incognitoSpace["outcome"] as? String, "accepted")
        XCTAssertEqual(recorder.calls, [
            "window:normal:default:none",
            "window:incognito",
            "kiosk:https://example.com/path",
            "kiosk:about:blank",
            "kiosk:file:///tmp/example.html",
            "kiosk:chrome://version",
            "kiosk:https://google.com",
            "kiosk:https://www.google.com/search?q=kiosk browser",
            "kiosk:about:blank",
            "kiosk:about:blank",
            "incognito-space",
        ])
    }

    func testIncognitoSpaceCreationIsBlockedWhileLazyRestoreDropsActivations() {
        XCTAssertFalse(PhiScriptingService.shouldBlockIncognitoSpaceCreation(
            isSessionRestoreInFlight: true,
            isLazyReopenArmed: false
        ))
        XCTAssertFalse(PhiScriptingService.shouldBlockIncognitoSpaceCreation(
            isSessionRestoreInFlight: false,
            isLazyReopenArmed: true
        ))
        XCTAssertTrue(PhiScriptingService.shouldBlockIncognitoSpaceCreation(
            isSessionRestoreInFlight: true,
            isLazyReopenArmed: true
        ))
    }

    func testInvalidScopeAndStaleSpaceReturnStableErrorCodes() throws {
        XCTAssertThrowsError(try PhiScriptingTabScope(scope: "space", spaceId: nil))
        XCTAssertThrowsError(try PhiScriptingTabScope(scope: "unexpected", spaceId: nil))

        let recorder = Recorder()
        let service = makeService(recorder: recorder)
        let list = service.listTabs(scope: .space("missing"))
        let activate = service.activateSpace(spaceId: "missing")

        XCTAssertEqual(errorCode(in: list), "space_not_found")
        XCTAssertEqual(errorCode(in: activate), "space_not_found")
        XCTAssertTrue(recorder.calls.isEmpty)
    }

    func testBlankArgumentsReturnInvalidArgumentWithoutInvokingDependencies() {
        let recorder = Recorder()
        let service = makeService(recorder: recorder)
        let responses = [
            service.activateSpace(spaceId: " \n "),
            service.activateTab(windowId: nil, tabId: "22"),
            service.closeTab(windowId: "100", tabId: "\t"),
            service.reloadTab(windowId: "", tabId: "11"),
            service.forceReloadTab(windowId: "100", tabId: " "),
            service.addSplitView(windowId: nil, tabId: "11"),
            service.openPinnedTab(spaceId: "space-a", pinnedTabId: " "),
            service.openBookmark(spaceId: nil, bookmarkId: "bookmark-a"),
            service.openTab(address: " \n", spaceId: "space-a"),
        ]

        XCTAssertEqual(responses.compactMap(errorCode), Array(repeating: "invalid_argument", count: responses.count))
        XCTAssertTrue(recorder.calls.isEmpty)
    }

    func testDependencyFailuresReturnOperationFailedForEveryMutation() {
        let recorder = Recorder()
        var dependencies = makeDependencies(recorder: recorder)
        dependencies.activateSpace = { _ in .failed }
        dependencies.activateWindow = { _ in .failed }
        dependencies.activateTab = { _, _ in .failed }
        dependencies.closeTab = { _, _ in .failed }
        dependencies.reloadTab = { _, _ in .failed }
        dependencies.forceReloadTab = { _, _ in .failed }
        dependencies.addSplitView = { _, _ in .failed }
        dependencies.openPinnedTab = { _, _ in .failed }
        dependencies.openBookmark = { _, _ in .failed }
        dependencies.openTab = { _, _, _ in .failed }
        dependencies.createWindow = { _, _, _ in .failed }
        dependencies.createIncognitoWindow = { .failed }
        dependencies.createKioskWindow = { _ in .failed }
        dependencies.createIncognitoSpace = { .failed }
        let service = PhiScriptingService(dependencies: dependencies)
        let responses = [
            service.activateSpace(spaceId: "space-a"),
            service.activateWindow(systemWindowId: 501),
            service.activateTab(windowId: "100", tabId: "11"),
            service.closeTab(windowId: "100", tabId: "11"),
            service.reloadTab(windowId: "100", tabId: "11"),
            service.forceReloadTab(windowId: "100", tabId: "11"),
            service.addSplitView(windowId: "100", tabId: "11"),
            service.openPinnedTab(spaceId: "space-a", pinnedTabId: "pin-shared"),
            service.openBookmark(spaceId: "space-a", bookmarkId: "bookmark-a"),
            service.openTab(address: "https://example.com", spaceId: "space-a"),
            newWindowResponse(service),
            service.newIncognitoWindow(),
            service.newKioskWindow(url: nil),
            service.newIncognitoSpace(),
        ]

        XCTAssertEqual(responses.compactMap(errorCode), Array(repeating: "operation_failed", count: responses.count))
        XCTAssertTrue(recorder.calls.isEmpty)
    }

    func testNoWindowAndNoActiveWindowAreDistinct() {
        let recorder = Recorder()
        var dependencies = makeDependencies(recorder: recorder)
        dependencies.snapshot = {
            PhiScriptingSnapshot(
                spaces: self.makeSnapshot().spaces,
                windows: [],
                activeWindowId: nil
            )
        }
        let noWindowService = PhiScriptingService(dependencies: dependencies)
        let allWithoutWindows = noWindowService.listTabs(scope: .all)
        XCTAssertEqual(allWithoutWindows["ok"] as? Bool, true)
        XCTAssertEqual(tabIds(in: allWithoutWindows), [])
        XCTAssertEqual(errorCode(in: noWindowService.activateSpace(spaceId: "space-a")), "no_windows")

        dependencies.snapshot = {
            let snapshot = self.makeSnapshot()
            return PhiScriptingSnapshot(
                spaces: snapshot.spaces,
                windows: snapshot.windows,
                activeWindowId: nil
            )
        }
        let noActiveService = PhiScriptingService(dependencies: dependencies)
        XCTAssertEqual(errorCode(in: noActiveService.listTabs(scope: .current)), "no_active_window")
    }

    func testOpenTabDelegatesWhenNoBrowserWindowIsOpen() {
        let recorder = Recorder()
        var dependencies = makeDependencies(recorder: recorder)
        dependencies.snapshot = {
            PhiScriptingSnapshot(
                spaces: self.makeSnapshot().spaces,
                windows: [],
                activeWindowId: nil
            )
        }
        let service = PhiScriptingService(dependencies: dependencies)

        let response = service.openTab(
            address: "https://example.com/history",
            spaceId: nil
        )

        XCTAssertEqual(response["ok"] as? Bool, true)
        XCTAssertEqual(response["outcome"] as? String, "completed")
        XCTAssertEqual(recorder.calls, ["open:https://example.com/history:current"])
    }

    func testActiveSpaceUsesTheActiveWindowInsteadOfAStaleSpaceFlag() throws {
        let recorder = Recorder()
        var dependencies = makeDependencies(recorder: recorder)
        dependencies.snapshot = {
            let snapshot = self.makeSnapshot()
            return PhiScriptingSnapshot(
                spaces: snapshot.spaces.map {
                    PhiScriptingSpaceSnapshot(
                        id: $0.id,
                        title: $0.title,
                        profileId: $0.profileId,
                        profileName: $0.profileName,
                        colorHex: $0.colorHex,
                        iconData: $0.iconData,
                        isActive: $0.id == "space-a",
                        isOpen: $0.isOpen
                    )
                },
                windows: snapshot.windows,
                activeWindowId: snapshot.activeWindowId
            )
        }
        let service = PhiScriptingService(dependencies: dependencies)
        let response = service.getActiveSpace()
        let activeSpace = try XCTUnwrap(response["space"] as? [String: Any])

        XCTAssertEqual(activeSpace["id"] as? String, "space-b")
        XCTAssertTrue(recorder.calls.isEmpty)
    }

    func testActiveSpaceReturnsNoActiveWindowWhenNoEligibleWindowIsFocused() {
        let recorder = Recorder()
        var dependencies = makeDependencies(recorder: recorder)
        dependencies.snapshot = {
            let snapshot = self.makeSnapshot()
            return PhiScriptingSnapshot(
                spaces: snapshot.spaces,
                windows: snapshot.windows,
                activeWindowId: nil
            )
        }
        let service = PhiScriptingService(dependencies: dependencies)

        XCTAssertEqual(errorCode(in: service.getActiveSpace()), "no_active_window")
        XCTAssertTrue(recorder.calls.isEmpty)
    }

    func testSavedItemRoutingPrefersTheFocusedSlot() {
        XCTAssertEqual(
            PhiScriptingSlotRouting.preferredSlot(
                focusedSlot: "focused",
                slots: ["target-host", "focused"],
                containsTargetSpace: { $0 == "target-host" }
            ),
            "focused"
        )
        XCTAssertEqual(
            PhiScriptingSlotRouting.preferredSlot(
                focusedSlot: nil,
                slots: ["other", "target-host"],
                containsTargetSpace: { $0 == "target-host" }
            ),
            "target-host"
        )
    }

    func testListWindowsAndTabsShareSystemWindowNumbers() throws {
        let service = makeService(recorder: Recorder())

        let windows = try XCTUnwrap(service.listWindows()["windows"] as? [[String: Any]])
        XCTAssertEqual(windows.compactMap { $0["systemWindowId"] as? Int }, [502, 501, 503])
        XCTAssertEqual(windows.first?["windowIds"] as? [String], ["200"])
        XCTAssertEqual(windows.first?["isActive"] as? Bool, true)
        XCTAssertTrue(windows.last?["activeSpaceId"] is NSNull)
        let bounds = try XCTUnwrap(windows.first?["bounds"] as? [String: Any])
        XCTAssertEqual(bounds["x"] as? Double, 10)
        XCTAssertEqual(bounds["y"] as? Double, 20)
        XCTAssertEqual(bounds["width"] as? Double, 1200)
        XCTAssertEqual(bounds["height"] as? Double, 800)

        let tabs = try XCTUnwrap(service.listTabs(scope: .all)["tabs"] as? [[String: Any]])
        XCTAssertEqual(tabs.compactMap { $0["systemWindowId"] as? Int }, [501, 502])
    }

    func testOpenTabRoutesToTheNamedSystemWindow() {
        let recorder = Recorder()
        let service = makeService(recorder: recorder)

        let routed = service.openTab(address: "https://a.example", spaceId: nil, systemWindowId: 502)
        let withSpace = service.openTab(address: "https://b.example", spaceId: "space-a", systemWindowId: 503)
        let missing = service.openTab(address: "https://c.example", spaceId: nil, systemWindowId: 999)
        let incognitoOnly = service.openTab(address: "https://d.example", spaceId: nil, systemWindowId: 503)

        XCTAssertEqual(routed["ok"] as? Bool, true)
        XCTAssertEqual(withSpace["ok"] as? Bool, true)
        XCTAssertEqual(errorCode(in: missing), "window_not_found")
        XCTAssertEqual(errorCode(in: incognitoOnly), "invalid_argument")
        XCTAssertEqual(recorder.calls, [
            "open:https://a.example:current:window-502",
            "open:https://b.example:space-a:window-503",
        ])
    }

    func testExplicitWindowOverridesSpaceRoutingForOneOpen() async throws {
        let dataDirectory = try XCTUnwrap(FileSystemUtils.launchUserDataDirectory)
        let temporaryRoot = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        try XCTSkipUnless(URL(fileURLWithPath: dataDirectory).resolvingSymlinksInPath().path.hasPrefix(temporaryRoot + "/"))
        let bridge = try XCTUnwrap(ChromiumLauncher.sharedInstance().bridge)
        func makeWindow() throws -> Int {
            let browser = try XCTUnwrap(bridge.createBrowser(withWindowType: .normal, profileId: nil, hidden: true))
            return try XCTUnwrap(browser["windowId"] as? NSNumber).intValue
        }
        let destination = try makeWindow()
        defer { bridge.executeCommand(Int32(CommandWrapper.IDC_CLOSE_WINDOW.rawValue), windowId: Int64(destination)) }
        let source = try makeWindow()
        defer { bridge.executeCommand(Int32(CommandWrapper.IDC_CLOSE_WINDOW.rawValue), windowId: Int64(source)) }

        // Install a rule in Chromium only. The old strict create call is the
        // control: it inserts into the source but the navigation is rerouted.
        let target = UUID().uuidString
        bridge.setSpaceRoutingTable(
            [["targetSpaceId": target, "host": "127.0.0.1", "sortOrder": 0]],
            spaceWindowMap: [target: NSNumber(value: destination)]
        )
        defer { SpaceManager.shared.pushRoutingTableToChromium() }
        let urls = ["http://127.0.0.1:65534/explicit-window", "https://127.0.0.1:65534/explicit-window"]
        let control = "http://127.0.0.1:65534/ordinary"
        for url in urls {
            XCTAssertTrue(PhiScriptingDependencies.createLiveTabStrictly(url, windowId: source))
        }
        XCTAssertTrue(bridge.createNewTabStrictly(withUrl: control, windowId: Int64(source), focusAfterCreate: true))

        let provider = SearchTabsChromiumProvider()
        var tabs = provider.snapshot(windowId: source).openTabs
        for _ in 0..<100 {
            if tabs.contains(where: { $0.url == control && $0.windowId == destination }),
               urls.allSatisfy({ url in tabs.contains { $0.url == url && $0.windowId == source } }) { break }
            try await Task.sleep(for: .milliseconds(25))
            tabs = provider.snapshot(windowId: source).openTabs
        }
        for url in urls {
            XCTAssertEqual(tabs.filter { $0.url == url }.map(\.windowId), [Int64(source)], url)
        }
        XCTAssertEqual(tabs.filter { $0.url == control }.map(\.windowId), [Int64(destination)])
    }

    func testCreateWindowReportsTheNewSystemWindowNumber() {
        let recorder = Recorder()
        var dependencies = makeDependencies(recorder: recorder)
        let service = PhiScriptingService(dependencies: dependencies)

        let ready = newWindowResponse(service, spaceId: "space-b", address: "https://example.com")
        XCTAssertEqual(ready["outcome"] as? String, "completed")
        XCTAssertEqual(ready["systemWindowId"] as? Int, 9001)
        XCTAssertEqual(recorder.calls, ["window:normal:space-b:https://example.com"])

        XCTAssertEqual(errorCode(in: newWindowResponse(service, spaceId: "missing")), "space_not_found")
        XCTAssertEqual(recorder.calls.count, 1)

        dependencies.createWindow = { _, _, completion in
            completion(.pending)
            return .accepted
        }
        let pending = newWindowResponse(PhiScriptingService(dependencies: dependencies))
        XCTAssertEqual(pending["ok"] as? Bool, true)
        XCTAssertEqual(pending["outcome"] as? String, "accepted")
        XCTAssertTrue(pending["systemWindowId"] is NSNull)

        dependencies.createWindow = { _, _, completion in
            completion(.failed)
            return .accepted
        }
        let failed = newWindowResponse(PhiScriptingService(dependencies: dependencies))
        XCTAssertEqual(errorCode(in: failed), "operation_failed")
    }

    func testAcceptedMutationIsNotReportedAsCompleted() {
        let recorder = Recorder()
        var dependencies = makeDependencies(recorder: recorder)
        dependencies.activateSpace = { _ in .accepted }
        let service = PhiScriptingService(dependencies: dependencies)

        let response = service.activateSpace(spaceId: "space-a")

        XCTAssertEqual(response["ok"] as? Bool, true)
        XCTAssertEqual(response["outcome"] as? String, "accepted")
    }

    func testVersionResponseIncludesAPIVersionAndBundleValues() {
        let service = makeService(recorder: Recorder())
        let response = service.getVersion()

        XCTAssertEqual(response["apiVersion"] as? Int, 3)
        XCTAssertEqual(response["version"] as? String, "1.2.3")
        XCTAssertEqual(response["build"] as? String, "456")
    }

    func testChromiumDataDirectoryResponseUsesTheCurrentApplicationPath() {
        let service = makeService(recorder: Recorder())
        let response = service.getChromiumDataDirectory()

        XCTAssertEqual(response["schemaVersion"] as? Int, 1)
        XCTAssertEqual(response["ok"] as? Bool, true)
        XCTAssertEqual(
            response["chromiumDataDirectory"] as? String,
            "/Users/test/Library/Application Support/com.phibrowser.Mac"
        )
    }

    func testRaycastClientContextProducesPrivacyMinimalAttributionProperties() throws {
        let invocationId = "34A33E4B-B86E-4077-9C4A-A08BCF876472"
        let rawContext = """
        {
          "schemaVersion": 1,
          "clientId": "raycast",
          "clientCommand": "search-tabs",
          "clientAction": "activate-tab",
          "invocationId": "\(invocationId)"
        }
        """

        let context = try XCTUnwrap(PhiScriptingClientContext.parse(rawContext))
        XCTAssertEqual(context.clientCommand, "search-tabs")
        XCTAssertEqual(context.clientAction, "activate-tab")
        XCTAssertEqual(context.invocationId, invocationId.lowercased())

        let properties = PhiScriptingAnalytics.properties(
            clientContext: rawContext,
            scriptingCommand: "activate_tab",
            succeeded: true,
            operationOutcome: .accepted
        )
        XCTAssertEqual(properties["source_client"] as? String, "raycast")
        XCTAssertEqual(properties["client_command"] as? String, "search-tabs")
        XCTAssertEqual(properties["client_action"] as? String, "activate-tab")
        XCTAssertEqual(properties["scripting_command"] as? String, "activate_tab")
        XCTAssertEqual(properties["succeeded"] as? Bool, true)
        XCTAssertEqual(properties["operation_outcome"] as? String, "accepted")
        XCTAssertEqual(Set(properties.keys), Set([
            "client_action",
            "client_command",
            "operation_outcome",
            "scripting_command",
            "source_client",
            "succeeded",
        ]))
    }

    func testRaycastCreationCommandsAreAcceptedClientContextValues() throws {
        for command in ["new-kiosk-window", "new-incognito-space", "search-windows"] {
            let rawContext = """
            {
              "schemaVersion": 1,
              "clientId": "raycast",
              "clientCommand": "\(command)",
              "invocationId": "34A33E4B-B86E-4077-9C4A-A08BCF876472"
            }
            """

            let context = try XCTUnwrap(PhiScriptingClientContext.parse(rawContext))
            XCTAssertEqual(context.clientCommand, command)
        }
    }

    func testClientContextRejectsInvalidAttributionAndBoundsPropertyCardinality() {
        let validInvocationId = "34A33E4B-B86E-4077-9C4A-A08BCF876472"
        let unknownValues = """
        {
          "schemaVersion": 1,
          "clientId": "raycast",
          "clientCommand": "attacker-controlled-command",
          "clientAction": "attacker-controlled-action",
          "invocationId": "\(validInvocationId)"
        }
        """
        let normalized = PhiScriptingClientContext.parse(unknownValues)
        XCTAssertEqual(normalized?.clientCommand, "unknown")
        XCTAssertEqual(normalized?.clientAction, "unknown")

        let invalidContexts = [
            nil,
            "not json",
            """
            {
              "schemaVersion": 1,
              "clientId": "another-client",
              "clientCommand": "search-tabs",
              "invocationId": "\(validInvocationId)"
            }
            """,
            """
            {
              "schemaVersion": 1,
              "clientId": "raycast",
              "clientCommand": "search-tabs",
              "invocationId": "not-a-uuid"
            }
            """,
            String(repeating: "x", count: 1_025),
        ]

        for invalidContext in invalidContexts {
            let properties = PhiScriptingAnalytics.properties(
                clientContext: invalidContext,
                scriptingCommand: "list_tabs",
                succeeded: false,
                operationOutcome: .failed
            )
            XCTAssertEqual(properties["source_client"] as? String, "other")
            XCTAssertNil(properties["client_command"])
            XCTAssertNil(properties["client_action"])
        }
    }

    func testVersionCommandIsExcludedFromScriptingAnalytics() {
        XCTAssertFalse(PhiScriptingAnalytics.shouldCapture(scriptingCommand: "get_version"))
        XCTAssertTrue(PhiScriptingAnalytics.shouldCapture(scriptingCommand: "list_spaces"))
    }

    func testAppBundleExposesScriptingDefinition() throws {
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "NSAppleScriptEnabled") as? Bool, true)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "OSAScriptingDefinition") as? String, "Phi.sdef")

        let definitionURL = try XCTUnwrap(Bundle.main.url(forResource: "Phi", withExtension: "sdef"))
        let definition = try String(contentsOf: definitionURL, encoding: .utf8)
        XCTAssertTrue(definition.contains("<command name=\"get scripting version\""))
        XCTAssertTrue(definition.contains("<command name=\"get chromium data directory\""))
        XCTAssertTrue(definition.contains("<command name=\"create phi window\""))
        XCTAssertTrue(definition.contains("<command name=\"list windows\""))
        XCTAssertTrue(definition.contains("<command name=\"activate phi window\""))
        XCTAssertTrue(definition.contains("<parameter name=\"system window id\" code=\"SWID\" type=\"integer\" optional=\"yes\""))
        XCTAssertTrue(definition.contains("<command name=\"create phi incognito window\""))
        XCTAssertTrue(definition.contains("<command name=\"create phi kiosk window\""))
        XCTAssertTrue(definition.contains("<command name=\"create phi incognito space\""))
        XCTAssertTrue(definition.contains("<parameter name=\"url\" code=\"KURL\" type=\"text\" optional=\"yes\""))
        XCTAssertTrue(definition.contains("<command name=\"force reload tab\""))
        XCTAssertTrue(definition.contains("<command name=\"add split view\""))
        XCTAssertTrue(definition.contains("<command name=\"open pinned tab\""))
        XCTAssertTrue(definition.contains("<command name=\"open bookmark\""))
        let phiSuite = try XCTUnwrap(
            definition.components(separatedBy: "<suite name=\"Phi Suite\"").last?
                .components(separatedBy: "</suite>").first
        )
        let commandCount = phiSuite.components(separatedBy: "<command name=").count - 1
        let clientContextCount = phiSuite.components(separatedBy: "<parameter name=\"client context\"").count - 1
        XCTAssertEqual(clientContextCount, commandCount)

        XCTAssertTrue(definition.contains("<command name=\"count\" code=\"corecnte\""))
        XCTAssertTrue(definition.contains("<command name=\"exists\" code=\"coredoex\""))
        XCTAssertTrue(definition.contains("<class name=\"application\" code=\"capp\""))
        XCTAssertTrue(definition.contains("<cocoa key=\"\(PhiScriptingObjectRules.applicationWindowsKey)\"/>"))
        XCTAssertTrue(definition.contains("<class name=\"window\" code=\"cwin\""))
        XCTAssertTrue(definition.contains("<cocoa class=\"PhiScriptingWindow\"/>"))
        XCTAssertTrue(definition.contains("<class name=\"tab\" code=\"CrTb\""))
        XCTAssertTrue(definition.contains("<property name=\"id\" code=\"ID  \" type=\"text\" access=\"r\" description=\"The unique identifier of the tab"))
        XCTAssertTrue(definition.contains("<cocoa class=\"PhiScriptingTab\"/>"))
        XCTAssertTrue(definition.contains("<property name=\"active tab\" code=\"acTa\" type=\"tab\""))
        XCTAssertTrue(definition.contains("<property name=\"active tab index\" code=\"acTI\" type=\"integer\""))
        XCTAssertTrue(definition.contains("<property name=\"URL\" code=\"URL \" type=\"text\""))
        XCTAssertTrue(definition.contains("<property name=\"loading\" code=\"ldng\" type=\"boolean\""))
        XCTAssertTrue(definition.contains("<property name=\"bounds\" code=\"pbnd\" type=\"rectangle\""))
        XCTAssertTrue(definition.contains("<property name=\"mode\" code=\"mode\" type=\"text\""))
        XCTAssertEqual(NSClassFromString("PhiScriptingWindow").map(NSStringFromClass), "PhiScriptingWindow")
        XCTAssertEqual(NSClassFromString("PhiScriptingTab").map(NSStringFromClass), "PhiScriptingTab")
        XCTAssertTrue(PhiApplication.instancesRespond(to: NSSelectorFromString("valueInScriptingWindowsWithUniqueID:")))
        XCTAssertTrue(PhiScriptingWindow.instancesRespond(to: NSSelectorFromString("valueInTabsWithUniqueID:")))
        XCTAssertTrue(PhiScriptingTab.instancesRespond(to: NSSelectorFromString("URL")))

        XCTAssertTrue(definition.contains("<command name=\"make\" code=\"corecrel\""))
        XCTAssertTrue(definition.contains("<cocoa class=\"PhiScriptCreateCommand\"/>"))
        XCTAssertTrue(definition.contains("<command name=\"close\" code=\"coreclos\""))
        XCTAssertTrue(definition.contains("<command name=\"reload\" code=\"CrSuRlod\""))
        XCTAssertTrue(definition.contains("<command name=\"go back\" code=\"CrSuBack\""))
        XCTAssertTrue(definition.contains("<command name=\"go forward\" code=\"CrSuFwd \""))
        XCTAssertTrue(definition.contains("<command name=\"stop\" code=\"CrSustop\""))
        XCTAssertTrue(definition.contains("<property name=\"bounds\" code=\"pbnd\" type=\"rectangle\" description="))
        XCTAssertTrue(definition.contains("<property name=\"minimized\" code=\"pmnd\" type=\"boolean\" description="))
        XCTAssertTrue(definition.contains("<property name=\"zoomed\" code=\"pzum\" type=\"boolean\" description="))
        XCTAssertTrue(definition.contains("<property name=\"active tab index\" code=\"acTI\" type=\"integer\" description="))
        XCTAssertTrue(definition.contains("<property name=\"URL\" code=\"URL \" type=\"text\" description="))
        XCTAssertTrue(definition.contains("<property name=\"visible\" code=\"pvis\" type=\"boolean\" access=\"r\""))
        XCTAssertTrue(definition.contains("<property name=\"mode\" code=\"mode\" type=\"text\" access=\"r\""))
        let createCommandClass: AnyClass = try XCTUnwrap(NSClassFromString("PhiScriptCreateCommand"))
        XCTAssertTrue(createCommandClass.isSubclass(of: NSCreateCommand.self))
        for selector in [
            "setBoundsAsQDRect:",
            "setIsMiniaturized:",
            "setIsZoomed:",
            "setActiveTabIndex:",
            "handlesCloseScriptCommand:",
        ] {
            XCTAssertTrue(PhiScriptingWindow.instancesRespond(to: NSSelectorFromString(selector)), selector)
        }
        for selector in [
            "setURL:",
            "handlesReloadScriptCommand:",
            "handlesGoBackScriptCommand:",
            "handlesGoForwardScriptCommand:",
            "handlesStopScriptCommand:",
            "handlesCloseScriptCommand:",
        ] {
            XCTAssertTrue(PhiScriptingTab.instancesRespond(to: NSSelectorFromString(selector)), selector)
        }
    }

    func testCloseAndReloadCompileWithChromeAndRaycastSyntax() throws {
        let appPath = Bundle.main.bundlePath
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        for verb in ["close", "reload"] {
            for command in [
                "\(verb) tab 1 of window 1",
                "\(verb) tab id \"456\" of window id 123",
                "\(verb) tab window id \"123\" tab id \"456\" client context \"{}\"",
            ] {
                // Compile against the test host's dictionary without sending any Apple events.
                let script = try XCTUnwrap(NSAppleScript(source: "tell application \"\(appPath)\" to \(command)"))
                var error: NSDictionary?
                XCTAssertTrue(script.compileAndReturnError(&error), "\(command): \(String(describing: error))")
            }
        }
    }

    func testScriptingBoundsSetterInvertsTheTopLeftConversion() throws {
        let frame = CGRect(x: -1920, y: 1200, width: 800, height: 600)
        let topLeft = PhiScriptingObjectRules.topLeftOriginRect(frame, primaryScreenMaxY: 1080)
        let scripted = try XCTUnwrap(
            PhiScriptingObjectRules.topLeftRect(
                fromScriptBounds: PhiScriptingObjectRules.quickDrawRectData(topLeft)
            )
        )
        XCTAssertEqual(scripted, topLeft)
        XCTAssertEqual(PhiScriptingObjectRules.appKitFrame(fromTopLeftRect: scripted, primaryScreenMaxY: 1080), frame)

        // AppleScript lists are {left, top, right, bottom}.
        XCTAssertEqual(
            PhiScriptingObjectRules.topLeftRect(fromScriptBounds: [100, 117, 1300, 917] as [Any]),
            CGRect(x: 100, y: 117, width: 1200, height: 800)
        )
        XCTAssertEqual(
            PhiScriptingObjectRules.appKitFrame(
                fromTopLeftRect: CGRect(x: 100, y: 117, width: 1200, height: 800),
                primaryScreenMaxY: 1117
            ),
            CGRect(x: 100, y: 200, width: 1200, height: 800)
        )
    }

    func testScriptingBoundsSetterRejectsMalformedAndEmptyRects() {
        XCTAssertNil(PhiScriptingObjectRules.topLeftRect(fromScriptBounds: nil))
        XCTAssertNil(PhiScriptingObjectRules.topLeftRect(fromScriptBounds: Data([0, 1, 2])))
        XCTAssertNil(PhiScriptingObjectRules.topLeftRect(fromScriptBounds: [0, 0, 100] as [Any]))
        XCTAssertNil(PhiScriptingObjectRules.topLeftRect(fromScriptBounds: [0, 0, "wide", 100] as [Any]))
        // Right edge left of the left edge, and a zero-height rect.
        XCTAssertNil(PhiScriptingObjectRules.topLeftRect(fromScriptBounds: [500, 0, 100, 400] as [Any]))
        XCTAssertNil(PhiScriptingObjectRules.topLeftRect(fromScriptBounds: [0, 300, 800, 300] as [Any]))
    }

    func testScriptingFrameGrowsToTheMinimumSizeKeepingItsTopLeftCorner() {
        let frame = CGRect(x: 40, y: 500, width: 100, height: 50)
        let grown = PhiScriptingObjectRules.frame(frame, grownTo: CGSize(width: 600, height: 400))
        XCTAssertEqual(grown, CGRect(x: 40, y: 150, width: 600, height: 400))
        XCTAssertEqual(grown.maxY, frame.maxY)

        let large = CGRect(x: 0, y: 0, width: 1200, height: 900)
        XCTAssertEqual(PhiScriptingObjectRules.frame(large, grownTo: CGSize(width: 600, height: 400)), large)
    }

    func testScriptingTabIndexMustNameAnExistingTab() {
        XCTAssertEqual(PhiScriptingObjectRules.tabPosition(forScriptIndex: 1, tabCount: 3), 0)
        XCTAssertEqual(PhiScriptingObjectRules.tabPosition(forScriptIndex: 3, tabCount: 3), 2)
        XCTAssertNil(PhiScriptingObjectRules.tabPosition(forScriptIndex: 0, tabCount: 3))
        XCTAssertNil(PhiScriptingObjectRules.tabPosition(forScriptIndex: 4, tabCount: 3))
        XCTAssertNil(PhiScriptingObjectRules.tabPosition(forScriptIndex: -1, tabCount: 3))
        XCTAssertNil(PhiScriptingObjectRules.tabPosition(forScriptIndex: 1, tabCount: 0))
    }

    func testScriptingURLsAreReadLikeTheAddressBarAndRejectJavaScript() {
        XCTAssertEqual(
            try PhiScriptingObjectRules.navigationURL(forScriptValue: " https://example.com/a ").get(),
            "https://example.com/a"
        )
        XCTAssertEqual(try PhiScriptingObjectRules.navigationURL(forScriptValue: "example.com").get(), "https://example.com")
        XCTAssertEqual(try PhiScriptingObjectRules.navigationURL(forScriptValue: "phi://settings").get(), "chrome://settings")
        XCTAssertEqual(
            try PhiScriptingObjectRules.navigationURL(forScriptValue: "phi browser").get(),
            URLProcessor.processUserInput("phi browser")
        )
        XCTAssertEqual(PhiScriptingObjectRules.navigationURL(forScriptValue: "  "), .failure(.invalidURL))
        XCTAssertEqual(PhiScriptingObjectRules.navigationURL(forScriptValue: nil), .failure(.invalidURL))
        XCTAssertEqual(PhiScriptingObjectRules.navigationURL(forScriptValue: NSNumber(value: 5)), .failure(.invalidURL))
        XCTAssertEqual(
            PhiScriptingObjectRules.navigationURL(forScriptValue: "JavaScript:alert(document.title)"),
            .failure(.javaScriptURL)
        )
    }

    func testScriptingNewWindowsAreNormalOnly() {
        XCTAssertNil(PhiScriptingObjectRules.windowModeError(forScriptValue: nil))
        XCTAssertNil(PhiScriptingObjectRules.windowModeError(forScriptValue: " Normal "))
        XCTAssertEqual(PhiScriptingObjectRules.windowModeError(forScriptValue: "incognito"), .incognitoWindowUnsupported)
        XCTAssertEqual(PhiScriptingObjectRules.windowModeError(forScriptValue: "guest"), .invalidMode)
        XCTAssertEqual(PhiScriptingObjectRules.windowModeError(forScriptValue: NSNumber(value: 1)), .invalidMode)
    }

    func testScriptingMadeTabIsTheFocusedNewTabOrTheOnlyNewTab() {
        XCTAssertEqual(PhiScriptingObjectRules.createdTabId(before: [1, 2], after: [1, 2, 3], focusedTabId: 2), 3)
        XCTAssertEqual(PhiScriptingObjectRules.createdTabId(before: [1, 2], after: [1, 4, 2, 3], focusedTabId: 4), 4)
        XCTAssertNil(PhiScriptingObjectRules.createdTabId(before: [1, 2], after: [1, 4, 2, 3], focusedTabId: 1))
        XCTAssertNil(PhiScriptingObjectRules.createdTabId(before: [1, 2], after: [1, 2], focusedTabId: 1))
        // A tab that closed meanwhile does not hide the new one.
        XCTAssertEqual(PhiScriptingObjectRules.createdTabId(before: [1, 2], after: [2, 5], focusedTabId: nil), 5)
    }

    func testScriptingBooleansAndErrorsMatchChrome() {
        XCTAssertEqual(PhiScriptingObjectRules.boolValue(fromScriptValue: NSNumber(value: true)), true)
        XCTAssertEqual(PhiScriptingObjectRules.boolValue(fromScriptValue: NSNumber(value: false)), false)
        XCTAssertNil(PhiScriptingObjectRules.boolValue(fromScriptValue: "yes"))
        XCTAssertNil(PhiScriptingObjectRules.boolValue(fromScriptValue: nil))

        // Chrome's AppleScript::Error values.
        XCTAssertEqual(PhiScriptingObjectError.invalidURL.number, 5)
        XCTAssertEqual(PhiScriptingObjectError.invalidMode.number, 8)
        XCTAssertEqual(PhiScriptingObjectError.invalidTabIndex.number, 9)
        XCTAssertEqual(PhiScriptingObjectError.javaScriptURL.number, 12)
        XCTAssertEqual(PhiScriptingObjectError.windowClosed.number, -1728)
        XCTAssertEqual(PhiScriptingObjectError.tabClosed.number, -1728)
        XCTAssertEqual(PhiScriptingObjectError.operationFailed.message, PhiScriptingError.operationFailed.message)
    }

    func testScriptingWindowBoundsUseTopLeftOriginQuickDrawRect() throws {
        let frame = CGRect(x: 100, y: 200, width: 1200, height: 800)
        let rect = PhiScriptingObjectRules.topLeftOriginRect(frame, primaryScreenMaxY: 1117)
        XCTAssertEqual(rect, CGRect(x: 100, y: 117, width: 1200, height: 800))

        // Rect order is top, left, bottom, right.
        XCTAssertEqual(quickDrawValues(PhiScriptingObjectRules.quickDrawRectData(rect)), [117, 100, 917, 1300])

        let secondaryDisplay = PhiScriptingObjectRules.topLeftOriginRect(
            CGRect(x: -1920.4, y: 1200, width: 800, height: 600),
            primaryScreenMaxY: 1080
        )
        XCTAssertEqual(quickDrawValues(PhiScriptingObjectRules.quickDrawRectData(secondaryDisplay)), [-720, -1920, -120, -1120])

        let oversized = CGRect(x: 0, y: 0, width: 40_000, height: 40_000)
        XCTAssertEqual(quickDrawValues(PhiScriptingObjectRules.quickDrawRectData(oversized)), [0, 0, Int16.max, Int16.max])
    }

    func testScriptingWindowModeAndNameKeepIncognitoSpacesPrivate() {
        XCTAssertEqual(PhiScriptingObjectRules.windowMode(displayedSpaceId: "space-a"), .normal)
        XCTAssertEqual(PhiScriptingObjectRules.windowMode(displayedSpaceId: nil), .normal)
        XCTAssertEqual(
            PhiScriptingObjectRules.windowMode(displayedSpaceId: SpaceManager.incognitoSpaceIdPrefix + ".1"),
            .incognito
        )
        XCTAssertEqual(PhiScriptingObjectRules.windowMode(displayedSpaceId: "space.incognito").rawValue, "incognito")

        let userSpaceIds: Set<String> = ["space-a", "space-b"]
        let incognitoSpaceId = SpaceManager.incognitoSpaceIdPrefix + ".1"
        XCTAssertEqual(
            PhiScriptingObjectRules.windowName(
                title: "Inbox", activeSpaceId: "space-a", presentedSpaceId: "space-a", userSpaceIds: userSpaceIds
            ),
            "Inbox"
        )
        XCTAssertEqual(
            PhiScriptingObjectRules.windowName(
                title: "Private page", activeSpaceId: incognitoSpaceId, presentedSpaceId: incognitoSpaceId,
                userSpaceIds: userSpaceIds
            ),
            PhiScriptingObjectRules.neutralWindowName
        )
        // Switching from an Incognito Space before the target session is presented.
        XCTAssertEqual(
            PhiScriptingObjectRules.windowName(
                title: "Private page", activeSpaceId: "space-a", presentedSpaceId: incognitoSpaceId,
                userSpaceIds: userSpaceIds
            ),
            PhiScriptingObjectRules.neutralWindowName
        )
        XCTAssertEqual(
            PhiScriptingObjectRules.windowName(
                title: "Private page", activeSpaceId: "space-a", presentedSpaceId: nil, userSpaceIds: userSpaceIds
            ),
            PhiScriptingObjectRules.neutralWindowName
        )
    }

    func testScriptingActiveTabIndexIsOneBasedAndMissingForUnknownTabs() {
        XCTAssertEqual(PhiScriptingObjectRules.activeTabIndex(tabIds: [11, 22, 33], activeTabId: 11), 1)
        XCTAssertEqual(PhiScriptingObjectRules.activeTabIndex(tabIds: [11, 22, 33], activeTabId: 33), 3)
        XCTAssertNil(PhiScriptingObjectRules.activeTabIndex(tabIds: [11, 22, 33], activeTabId: 44))
        XCTAssertNil(PhiScriptingObjectRules.activeTabIndex(tabIds: [11], activeTabId: nil))
        XCTAssertNil(PhiScriptingObjectRules.activeTabIndex(tabIds: [], activeTabId: 11))
    }

    func testScriptingUniqueIDsAcceptNumbersAndText() {
        XCTAssertEqual(PhiScriptingObjectRules.integerUniqueID(NSNumber(value: 12345)), 12345)
        XCTAssertEqual(PhiScriptingObjectRules.integerUniqueID(" 12345 "), 12345)
        XCTAssertNil(PhiScriptingObjectRules.integerUniqueID(NSNumber(value: 1.5)))
        XCTAssertNil(PhiScriptingObjectRules.integerUniqueID("window"))
        XCTAssertNil(PhiScriptingObjectRules.integerUniqueID(Date()))
    }

    func testScriptingWindowsAreOrderedFrontToBackWithUnorderedWindowsLast() {
        let ordered = PhiScriptingObjectRules.frontToBack(
            [501, 502, 503, 504],
            windowNumber: { $0 },
            orderedWindowNumbers: [900, 503, 501, 901]
        )
        XCTAssertEqual(ordered.prefix(2), [503, 501])
        XCTAssertEqual(Set(ordered.suffix(2)), [502, 504])
    }

    private func quickDrawValues(_ data: Data) -> [Int16] {
        data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    }

    private func makeService(recorder: Recorder) -> PhiScriptingService {
        PhiScriptingService(dependencies: makeDependencies(recorder: recorder))
    }

    private func makeDependencies(recorder: Recorder) -> PhiScriptingDependencies {
        PhiScriptingDependencies(
            snapshot: makeSnapshot,
            savedItems: { targetSpaceId in
                self.savedItems(
                    from: self.makeSnapshot(),
                    targetSpaceId: targetSpaceId
                )
            },
            activateSpace: {
                recorder.calls.append("space:\($0)")
                return .completed
            },
            activateWindow: {
                recorder.calls.append("activate-window:\($0)")
                return .completed
            },
            activateTab: {
                recorder.calls.append("activate:\($0):\($1)")
                return .completed
            },
            closeTab: {
                recorder.calls.append("close:\($0):\($1)")
                return .completed
            },
            reloadTab: {
                recorder.calls.append("reload:\($0):\($1)")
                return .completed
            },
            forceReloadTab: {
                recorder.calls.append("force-reload:\($0):\($1)")
                return .completed
            },
            addSplitView: {
                recorder.calls.append("add-split:\($0):\($1)")
                return .completed
            },
            openPinnedTab: {
                recorder.calls.append("open-pin:\($0):\($1)")
                return .completed
            },
            openBookmark: {
                recorder.calls.append("open-bookmark:\($0):\($1)")
                return .completed
            },
            openTab: { address, spaceId, systemWindowId in
                let window = systemWindowId.map { ":window-\($0)" } ?? ""
                recorder.calls.append("open:\(address):\(spaceId ?? "current")\(window)")
                return .completed
            },
            createWindow: { spaceId, address, completion in
                recorder.calls.append("window:normal:\(spaceId ?? "default"):\(address ?? "none")")
                completion(.ready(systemWindowId: 9001))
                return .accepted
            },
            createIncognitoWindow: {
                recorder.calls.append("window:incognito")
                return .completed
            },
            createKioskWindow: {
                recorder.calls.append("kiosk:\($0)")
                return .completed
            },
            createIncognitoSpace: {
                recorder.calls.append("incognito-space")
                return .accepted
            },
            applicationVersion: { ("1.2.3", "456") },
            chromiumDataDirectory: {
                "/Users/test/Library/Application Support/com.phibrowser.Mac"
            }
        )
    }

    private func makeSnapshot() -> PhiScriptingSnapshot {
        let spaces = [
            PhiScriptingSpaceSnapshot(
                id: "space-a",
                title: "Work",
                profileId: "Default",
                profileName: "Personal",
                colorHex: "#112233",
                iconData: "aWNvbi1h",
                isActive: false,
                isOpen: true
            ),
            PhiScriptingSpaceSnapshot(
                id: "space-b",
                title: "工作",
                profileId: "Profile 1",
                profileName: "Work",
                colorHex: "#445566",
                iconData: "aWNvbi1i",
                isActive: true,
                isOpen: true
            ),
        ]
        let firstTab = PhiScriptingTabSnapshot(
            id: "11",
            windowId: "100",
            spaceId: "space-a",
            title: "First",
            url: "https://first.example",
            isActive: true,
            isPinned: false,
            systemWindowId: 501
        )
        let secondTab = PhiScriptingTabSnapshot(
            id: "22",
            windowId: "200",
            spaceId: "space-b",
            title: "Second",
            url: nil,
            isActive: true,
            isPinned: true,
            systemWindowId: 502
        )
        let sharedPin = PhiScriptingPinnedTabSnapshot(
            id: "pin-shared",
            scope: .profile,
            ownerSpaceId: nil,
            spaceIds: ["space-a", "space-b"],
            title: "Shared Pin",
            url: "https://pin.example",
            secondary: nil
        )
        let bookmarks = [
            PhiScriptingBookmarkSnapshot(
                id: "bookmark-a",
                spaceId: "space-a",
                title: "Bookmark A",
                url: "https://bookmark-a.example",
                secondary: nil
            ),
            PhiScriptingBookmarkSnapshot(
                id: "bookmark-b",
                spaceId: "space-b",
                title: "Bookmark B",
                url: "https://bookmark-b.example",
                secondary: nil
            ),
        ]
        return PhiScriptingSnapshot(
            spaces: spaces,
            windows: [
                PhiScriptingWindowSnapshot(id: "100", spaceId: "space-a", tabs: [firstTab], systemWindowId: 501),
                PhiScriptingWindowSnapshot(id: "200", spaceId: "space-b", tabs: [secondTab], systemWindowId: 502),
            ],
            systemWindows: [
                makeSystemWindow(id: 502, activeSpaceId: "space-b", sessions: ["space-b": "200"], isActive: true),
                makeSystemWindow(id: 501, activeSpaceId: "space-a", sessions: ["space-a": "100"]),
                makeSystemWindow(id: 503, activeSpaceId: nil, sessions: [:]),
            ],
            pinnedTabs: [sharedPin],
            bookmarks: bookmarks,
            activeWindowId: "200"
        )
    }

    private func makeSystemWindow(
        id: Int,
        activeSpaceId: String?,
        sessions: [String: String],
        isActive: Bool = false
    ) -> PhiScriptingSystemWindowSnapshot {
        let spaceIds = sessions.keys.sorted()
        return PhiScriptingSystemWindowSnapshot(
            systemWindowId: id,
            title: "Window \(id)",
            bounds: CGRect(x: 10, y: 20, width: 1200, height: 800),
            isActive: isActive,
            isFullScreen: false,
            isMiniaturized: false,
            activeSpaceId: activeSpaceId,
            spaceIds: spaceIds,
            sessionWindowIds: spaceIds.compactMap { sessions[$0] }
        )
    }

    private func newWindowResponse(
        _ service: PhiScriptingService,
        spaceId: String? = nil,
        address: String? = nil
    ) -> [String: Any] {
        var responses: [[String: Any]] = []
        service.newWindow(spaceId: spaceId, address: address) { responses.append($0) }
        XCTAssertEqual(responses.count, 1)
        return responses.first ?? [:]
    }

    private func tabIds(in response: [String: Any]) -> [String] {
        (response["tabs"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    }

    private func pinnedTabIds(in response: [String: Any]) -> [String] {
        (response["pinnedTabs"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    }

    private func bookmarkIds(in response: [String: Any]) -> [String] {
        (response["bookmarks"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    }

    private func savedItems(
        from snapshot: PhiScriptingSnapshot,
        targetSpaceId: String?
    ) -> PhiScriptingSavedItemsSnapshot {
        PhiScriptingSavedItemsSnapshot(
            pinnedTabs: snapshot.pinnedTabs.filter { pin in
                targetSpaceId.map { pin.spaceIds.contains($0) } ?? true
            },
            bookmarks: snapshot.bookmarks.filter { bookmark in
                targetSpaceId.map { bookmark.spaceId == $0 } ?? true
            }
        )
    }

    private func errorCode(in response: [String: Any]) -> String? {
        (response["error"] as? [String: Any])?["code"] as? String
    }
}
