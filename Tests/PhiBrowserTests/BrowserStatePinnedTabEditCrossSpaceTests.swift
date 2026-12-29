// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import XCTest
import SwiftData
import Cocoa
@testable import Phi

/// Shared-scope pinned-tab edits are applied by one Space through
/// `updateTabURL`/`updateTabTitle`, and other BrowserState instances hear
/// about them through `pinnedTabsPublisher`. These tests pin down the
/// cross-Space half of the edit and the live-tab rebind after scope migration.
@MainActor
final class BrowserStatePinnedTabEditCrossSpaceTests: XCTestCase {
    /// The ID that the core gave the seeded Pin (step T).
    private var pinnedGuid = ""

    override func tearDown() async throws {
        await settleAsyncWork()
        await CoreBackedStore.closeAll()
        clearPinnedTabScopeMirrorDefaults()
    }

    func testReplaceSavedPinnedPageUndoRedo() async throws {
        let core = try await CoreBackedStore.make()
        let store = core.store
        pinnedGuid = try await core.addPin(url: "https://old.example", title: "Pinned")
        let state = BrowserState(windowId: 1, localStore: store,
                                 profileId: "Default", spaceId: "space-a")
        let pin = try XCTUnwrap(state.pinnedTabs.first)
        let window = TestUndoWindow([state])
        TestUndoWindow.install([window])
        defer { TestUndoWindow.uninstall() }
        XCTAssertNil(state.replacementPageForPinnedTab(pin))
        let title = pin.storedTitle
        bindOpenPinnedTab(pin, to: state, chromiumGuid: 101, favicon: Data())
        let wrapper = try XCTUnwrap(pin.webContentWrapper as? PinnedEditWebContentWrapperSpy)
        XCTAssertNil(state.replacementPageForPinnedTab(pin))
        wrapper.urlString = "https://new.example/path"
        XCTAssertNotNil(state.replacementPageForPinnedTab(pin))
        await state.replaceSavedURLForPinnedTab(pin)
        try await CoreBackedStore.waitUntil("the replaced URL") {
            store.pinStore.record(id: pinnedGuid)?.url == "https://new.example/path"
        }
        await settleAsyncWork()
        XCTAssertEqual(store.pinStore.record(id: pinnedGuid)?.url, "https://new.example/path")
        XCTAssertEqual(pin.storedTitle, title)
        XCTAssertTrue(wrapper.navigatedURLs.isEmpty)
        XCTAssertTrue(wrapper.inPlaceNavigatedURLs.isEmpty)
        XCTAssertTrue(wrapper.customValues.isEmpty)
        XCTAssertNil(state.replacementPageForPinnedTab(pin))
        wrapper.urlString = "https://another.example"
        wrapper.title = "another.example"
        XCTAssertNil(state.replacementPageForPinnedTab(pin)?.replacementTitle)
        wrapper.title = "New title"
        await state.replaceSavedURLForPinnedTab(pin, includingTitle: true)
        await settleAsyncWork()
        XCTAssertEqual(pin.storedTitle, "New title")
        XCTAssertEqual(window.undoHistory.undoStack.count, 2)
        for (redo, url, savedTitle) in [(false, "https://new.example/path", title),
                                        (false, "https://old.example", title),
                                        (true, "https://new.example/path", title),
                                        (true, "https://another.example", "New title")] {
            let outcome = await SpaceUndoCenter.shared.perform(redo: redo, in: window)
            XCTAssertEqual(outcome, .applied)
            await settleAsyncWork()
            XCTAssertEqual(pin.pinnedUrl, url)
            XCTAssertEqual(pin.storedTitle, savedTitle)
        }
        XCTAssertTrue(wrapper.navigatedURLs.isEmpty)
        XCTAssertTrue(wrapper.inPlaceNavigatedURLs.isEmpty)
        wrapper.urlString = "https://closed.example"
        pin.isOpenned = false
        await state.replaceSavedURLForPinnedTab(pin)
        await settleAsyncWork()
        XCTAssertEqual(store.pinStore.record(id: pinnedGuid)?.url, "https://another.example")
    }

    func testPinnedTabURLEditNavigatesOpenCopyInOtherSpace() throws {
        let store = try makeStore()
        try seedPinnedTab(in: store, url: "https://old.example")

        let editingSpace = BrowserState(windowId: 1, localStore: store,
                                        profileId: "Default", spaceId: "space-a")
        let otherSpace = BrowserState(windowId: 2, localStore: store,
                                      profileId: "Default", spaceId: "space-b")
        _ = editingSpace

        // Space B has its own live copy of the pinned tab open.
        let otherPinned = try XCTUnwrap(otherSpace.pinnedTabs.first)
        let wrapper = PinnedEditWebContentWrapperSpy(urlString: "https://old.example")
        let liveTab = Tab(guid: 99, url: "https://old.example", isActive: false,
                          index: 0, webContentView: wrapper, customGuid: pinnedGuid)
        otherSpace.tabs = [liveTab]
        otherPinned.isOpenned = true
        otherPinned.guid = liveTab.guid
        otherPinned.setWebContentsWrapper(wrapper: wrapper)

        // The edit's persistence step, as performed by the editing Space.
        try editPin(in: store, url: "https://new.example")

        try waitUntil(otherSpace, describing: "open copy navigates to the edited URL") {
            wrapper.inPlaceNavigatedURLs == ["https://new.example"]
        }
        XCTAssertTrue(wrapper.customValues.isEmpty)
        XCTAssertEqual(otherPinned.pinnedUrl, "https://new.example")
        XCTAssertEqual(otherPinned.url, "https://new.example")
    }

    func testPinnedTabURLEditRefreshesClosedCopyInOtherSpace() throws {
        let store = try makeStore()
        try seedPinnedTab(in: store, url: "https://old.example")

        let otherSpace = BrowserState(windowId: 2, localStore: store,
                                      profileId: "Default", spaceId: "space-b")
        let otherPinned = try XCTUnwrap(otherSpace.pinnedTabs.first)
        XCTAssertFalse(otherPinned.isOpenned)

        try editPin(in: store, url: "https://new.example")

        try waitUntil(otherSpace, describing: "closed copy picks up the edited URL") {
            otherPinned.pinnedUrl == "https://new.example" &&
            otherPinned.url == "https://new.example"
        }
    }

    func testPinnedTabTitleEditReachesOtherSpace() throws {
        let store = try makeStore()
        try seedPinnedTab(in: store, url: "https://old.example")

        let otherSpace = BrowserState(windowId: 2, localStore: store,
                                      profileId: "Default", spaceId: "space-b")
        let otherPinned = try XCTUnwrap(otherSpace.pinnedTabs.first)

        try editPin(in: store, title: "Renamed")

        try waitUntil(otherSpace, describing: "title edit reaches the other Space") {
            otherPinned.storedTitle == "Renamed" && otherPinned.title == "Renamed"
        }
    }

    func testPassiveFaviconSyncUpdatesCacheWithoutPersisting() {
        let tab = Tab(
            guid: 1,
            url: "https://github.com/example/actions",
            isActive: false,
            index: 0,
            faviconData: Data([0x10])
        )
        var writeBacks: [Data] = []
        tab.setFaviconSnapshotUpdater { data, _ in writeBacks.append(data) }

        tab.hydrateCachedFaviconData(Data([0x20]))

        XCTAssertEqual(tab.cachedFaviconData, Data([0x20]))
        XCTAssertTrue(writeBacks.isEmpty)
    }

    func testRebindingSameWrapperDoesNotResampleItsFavicon() {
        let wrapperFavicon = Data([0x10])
        let syncedFavicon = Data([0x20])
        let changedFavicon = Data([0x30])
        let wrapper = PinnedEditWebContentWrapperSpy(
            urlString: "https://github.com/example/actions"
        )
        wrapper.favIconData = wrapperFavicon
        let tab = Tab(
            guid: 1,
            url: wrapper.urlString,
            isActive: false,
            index: 0,
            webContentView: wrapper
        )
        var writeBacks: [Data] = []
        tab.setFaviconSnapshotUpdater { data, _ in writeBacks.append(data) }
        tab.hydrateCachedFaviconData(syncedFavicon)

        tab.setWebContentsWrapper(wrapper: wrapper)

        XCTAssertEqual(tab.cachedFaviconData, syncedFavicon)
        XCTAssertEqual(tab.liveFaviconData, wrapperFavicon)
        XCTAssertTrue(writeBacks.isEmpty)

        wrapper.favIconData = changedFavicon

        XCTAssertEqual(tab.cachedFaviconData, changedFavicon)
        XCTAssertEqual(tab.liveFaviconData, changedFavicon)
        XCTAssertEqual(writeBacks, [changedFavicon])
    }

    func testStoredTitleRemainsAuthoritativeWithoutRebindingWrapper() {
        let wrapper = PinnedEditWebContentWrapperSpy(urlString: "https://example.com")
        wrapper.title = "Page Title"
        let tab = Tab(
            guid: 1,
            url: wrapper.urlString,
            isActive: false,
            index: 0,
            webContentView: wrapper
        )

        tab.applyStoredTitle("Custom Title")
        wrapper.title = "Updated Page Title"

        XCTAssertEqual(tab.title, "Custom Title")
    }

    func testNavigatedPinnedFaviconDoesNotReplaceCanonicalSnapshot() {
        let canonicalURL = "https://www.163.com/news/article.html"
        let readerURL = "chrome-extension://\(ReaderExtensionBridge.extensionId)/reader.html#tab=1"
        let persistedFavicon = Data([0x10])
        let readerFavicon = Data([0x20])
        let navigatedFavicon = Data([0x30])
        let tab = Tab(
            guid: 1,
            url: readerURL,
            isActive: false,
            index: 0,
            faviconData: persistedFavicon
        )
        tab.guidInLocalDB = pinnedGuid
        tab.pinnedUrl = canonicalURL

        var writeBacks: [(Data, String)] = []
        tab.setFaviconSnapshotUpdater { data, sourceURLString in
            writeBacks.append((data, sourceURLString))
        }

        tab.updateProfileScopedFaviconData(
            readerFavicon,
            sourceURLString: readerURL
        )
        tab.updateCachedFaviconData(
            navigatedFavicon,
            sourceURLString: "https://example.com/other-page"
        )

        XCTAssertEqual(tab.cachedFaviconData, persistedFavicon)
        XCTAssertTrue(writeBacks.isEmpty)
    }

    func testPinnedFaviconCanonicalSourceUpdatesSnapshot() {
        let canonicalURL = "https://example.com/article"
        let persistedFavicon = Data([0x10])
        let updatedFavicon = Data([0x20])
        let tab = Tab(
            guid: 1,
            url: canonicalURL,
            isActive: false,
            index: 0,
            faviconData: persistedFavicon
        )
        tab.guidInLocalDB = pinnedGuid
        tab.pinnedUrl = canonicalURL

        var writeBacks: [(Data, String)] = []
        tab.setFaviconSnapshotUpdater { data, sourceURLString in
            writeBacks.append((data, sourceURLString))
        }

        tab.updateProfileScopedFaviconData(
            updatedFavicon,
            sourceURLString: "https://EXAMPLE.com/article#reader-position"
        )

        XCTAssertEqual(tab.cachedFaviconData, updatedFavicon)
        XCTAssertEqual(writeBacks.count, 1)
        XCTAssertEqual(writeBacks.first?.0, updatedFavicon)
        XCTAssertEqual(writeBacks.first?.1, "https://EXAMPLE.com/article#reader-position")
    }

    func testPinnedTabOriginNavigationReturnsOpenTabToOriginalURL() throws {
        let store = try makeStore()
        try seedPinnedTab(in: store, url: "https://www.google.com/")

        let state = BrowserState(windowId: 1, localStore: store,
                                 profileId: "Default", spaceId: "space-a")
        let pinnedTab = try XCTUnwrap(state.pinnedTabs.first)
        let wrapper = PinnedEditWebContentWrapperSpy(
            urlString: "https://www.google.com/search?q=1"
        )
        pinnedTab.isOpenned = true
        pinnedTab.setWebContentsWrapper(wrapper: wrapper)

        state.navigatePinnedTabToOriginalURL(pinnedTab)

        XCTAssertEqual(wrapper.inPlaceNavigatedURLs, ["https://www.google.com/"])
        XCTAssertTrue(wrapper.customValues.isEmpty)
    }

    func testPinnedTabURLEditNavigatesTheOpenTabInPlace() throws {
        let store = try makeStore()
        try seedPinnedTab(in: store, url: "https://old.example")

        let state = BrowserState(windowId: 1, localStore: store,
                                 profileId: "Default", spaceId: "space-a")
        let pinnedTab = try XCTUnwrap(state.pinnedTabs.first)
        let wrapper = PinnedEditWebContentWrapperSpy(urlString: "https://old.example")
        pinnedTab.isOpenned = true
        pinnedTab.setWebContentsWrapper(wrapper: wrapper)

        Tab.applyPinnedTabEdit(targetTab: pinnedTab, url: "https://new.example",
                               title: nil, in: state)

        XCTAssertEqual(wrapper.inPlaceNavigatedURLs, ["https://new.example"])
        XCTAssertTrue(wrapper.customValues.isEmpty)
    }

    /// Nothing writes the old binding back once the tab is on its way.
    func testUnpinningRightAfterReturningToOriginalURLLeavesTheTabUnbound() throws {
        let store = try makeStore()
        try seedPinnedTab(in: store, url: "https://www.google.com/")
        let state = BrowserState(windowId: 1, localStore: store,
                                 profileId: "Default", spaceId: "space-a")
        let pinnedTab = try XCTUnwrap(state.pinnedTabs.first)
        bindOpenPinnedTab(pinnedTab, to: state, chromiumGuid: 99, favicon: Data())
        let liveTab = try XCTUnwrap(state.tabs.first)
        let wrapper = try XCTUnwrap(liveTab.webContentWrapper as? PinnedEditWebContentWrapperSpy)
        wrapper.urlString = "https://other.example/"

        state.navigatePinnedTabToOriginalURL(pinnedTab)
        state.toggleTabPinStatus(liveTab.guid, guidInDB: pinnedGuid)
        // Long enough for a delayed write of the old binding to show up.
        RunLoop.main.run(until: Date().addingTimeInterval(0.7))

        XCTAssertEqual(wrapper.inPlaceNavigatedURLs, ["https://www.google.com/"])
        XCTAssertNil(liveTab.guidInLocalDB)
        XCTAssertEqual(wrapper.customValues, [""])
    }

    func testSavingAsBookmarkRightAfterReturningToOriginalURLKeepsTheBookmarkBinding() throws {
        let store = try makeStore()
        try seedPinnedTab(in: store, url: "https://www.google.com/")
        let state = BrowserState(windowId: 1, localStore: store,
                                 profileId: "Default", spaceId: "space-a")
        let pinnedTab = try XCTUnwrap(state.pinnedTabs.first)
        bindOpenPinnedTab(pinnedTab, to: state, chromiumGuid: 99, favicon: Data())
        let liveTab = try XCTUnwrap(state.tabs.first)
        let wrapper = try XCTUnwrap(liveTab.webContentWrapper as? PinnedEditWebContentWrapperSpy)
        wrapper.urlString = "https://other.example/"

        state.navigatePinnedTabToOriginalURL(pinnedTab)
        state.movePinnedTabOut(pinnedGuid: pinnedGuid, toBookmark: nil, index: 0)
        // Long enough for a delayed write of the old binding to show up.
        RunLoop.main.run(until: Date().addingTimeInterval(0.7))

        XCTAssertEqual(wrapper.inPlaceNavigatedURLs, ["https://www.google.com/"])
        let binding = try XCTUnwrap(liveTab.guidInLocalDB)
        XCTAssertNotEqual(binding, pinnedGuid)
        XCTAssertEqual(wrapper.customValues, [binding])
    }

    func testPinnedTabOriginNavigationDoesNothingAtOriginalURL() throws {
        let store = try makeStore()
        try seedPinnedTab(in: store, url: "https://www.google.com/")

        let state = BrowserState(windowId: 1, localStore: store,
                                 profileId: "Default", spaceId: "space-a")
        let pinnedTab = try XCTUnwrap(state.pinnedTabs.first)
        let wrapper = PinnedEditWebContentWrapperSpy(urlString: "https://www.google.com/")
        pinnedTab.isOpenned = true
        pinnedTab.setWebContentsWrapper(wrapper: wrapper)

        state.navigatePinnedTabToOriginalURL(pinnedTab)

        XCTAssertTrue(wrapper.navigatedURLs.isEmpty)
        XCTAssertTrue(wrapper.inPlaceNavigatedURLs.isEmpty)
        XCTAssertTrue(wrapper.customValues.isEmpty)
    }

    func testPinnedTabOriginNavigationDoesNothingForEquivalentWWWURL() throws {
        let store = try makeStore()
        try seedPinnedTab(in: store, url: "https://www.google.com/")

        let state = BrowserState(windowId: 1, localStore: store,
                                 profileId: "Default", spaceId: "space-a")
        let pinnedTab = try XCTUnwrap(state.pinnedTabs.first)
        let wrapper = PinnedEditWebContentWrapperSpy(urlString: "https://google.com")
        pinnedTab.isOpenned = true
        pinnedTab.setWebContentsWrapper(wrapper: wrapper)

        state.navigatePinnedTabToOriginalURL(pinnedTab)

        XCTAssertTrue(wrapper.navigatedURLs.isEmpty)
        XCTAssertTrue(wrapper.inPlaceNavigatedURLs.isEmpty)
        XCTAssertTrue(wrapper.customValues.isEmpty)
    }

    func testPinnedTabSeparationOpensCurrentURLInRoutingExemptBackgroundTabBeforeReturningToOrigin() throws {
        let store = try makeStore()
        try seedPinnedTab(in: store, url: "https://www.google.com/")

        let state = PinnedOriginRecordingBrowserState(
            windowId: 1,
            localStore: store,
            profileId: "Default",
            spaceId: "space-a"
        )
        let pinnedTab = try XCTUnwrap(state.pinnedTabs.first)
        let wrapper = PinnedEditWebContentWrapperSpy(
            urlString: "https://www.google.com/search?q=1"
        )
        pinnedTab.isOpenned = true
        pinnedTab.setWebContentsWrapper(wrapper: wrapper)
        var navigationsBeforeOpen: [String]?
        state.onOpenRoutingExemptBackgroundTab = { _ in
            navigationsBeforeOpen = wrapper.inPlaceNavigatedURLs
        }

        state.separatePinnedTabFromCurrentURL(pinnedTab)

        XCTAssertEqual(state.routingExemptBackgroundTabURLs, ["https://www.google.com/search?q=1"])
        XCTAssertTrue(state.createTabRequests.isEmpty)
        XCTAssertEqual(navigationsBeforeOpen, [])
        XCTAssertEqual(wrapper.inPlaceNavigatedURLs, ["https://www.google.com/"])
        XCTAssertTrue(wrapper.customValues.isEmpty)
    }

    func testPinnedTabSeparationDoesNothingAtOriginalURL() throws {
        let store = try makeStore()
        try seedPinnedTab(in: store, url: "https://www.google.com/")

        let state = PinnedOriginRecordingBrowserState(
            windowId: 1,
            localStore: store,
            profileId: "Default",
            spaceId: "space-a"
        )
        let pinnedTab = try XCTUnwrap(state.pinnedTabs.first)
        let wrapper = PinnedEditWebContentWrapperSpy(urlString: "https://www.google.com/")
        pinnedTab.isOpenned = true
        pinnedTab.setWebContentsWrapper(wrapper: wrapper)

        state.separatePinnedTabFromCurrentURL(pinnedTab)

        XCTAssertTrue(state.routingExemptBackgroundTabURLs.isEmpty)
        XCTAssertTrue(state.createTabRequests.isEmpty)
        XCTAssertTrue(wrapper.inPlaceNavigatedURLs.isEmpty)
    }

    private func makeStore() throws -> LocalStore {
        try CoreBackedStore.makeBlocking().store
    }

    /// One Pin of the Profile "Default" (the store's Profile scope), seeded
    /// through the core (step T); its ID is `pinnedGuid`.
    private func seedPinnedTab(in store: LocalStore, url: String) throws {
        pinnedGuid = try CoreBackedStore.backing(store).seed { core in
            try await core.addPin(url: url, title: "Pinned")
        }
    }

    /// An edit of the seeded Pin as the editing window persists it: through
    /// the core's Pin facade.
    private func editPin(in store: LocalStore, url: String? = nil, title: String? = nil) throws {
        let id = pinnedGuid
        try CoreBackedStore.backing(store).seed { core in
            try await core.pin(.edit(id: id, at: nil, PinEdit(url: url, title: title)))
        }
    }

    private func bindOpenPinnedTab(
        _ pinnedTab: Tab,
        to state: BrowserState,
        chromiumGuid: Int,
        favicon: Data
    ) {
        let wrapper = PinnedEditWebContentWrapperSpy(urlString: pinnedTab.pinnedUrl)
        wrapper.favIconData = favicon
        let liveTab = Tab(
            guid: chromiumGuid,
            url: pinnedTab.pinnedUrl,
            isActive: false,
            index: 0,
            webContentView: wrapper,
            customGuid: pinnedTab.guidInLocalDB,
            profileId: state.profileId,
            faviconData: favicon
        )
        liveTab.isPinned = true
        state.tabs = [liveTab]
        pinnedTab.isOpenned = true
        pinnedTab.guid = liveTab.guid
        pinnedTab.setWebContentsWrapper(wrapper: wrapper)
    }

    private func settleAsyncWork() async {
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    private func waitUntil(_ state: BrowserState,
                           describing expectation: String,
                           timeout: TimeInterval = 2,
                           condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTFail("Timed out waiting for: \(expectation). pinnedTabs=\(state.pinnedTabs.map { "\($0.guidInLocalDB ?? "?") url=\($0.url ?? "nil") pinnedUrl=\($0.pinnedUrl ?? "nil") open=\($0.isOpenned)" })")
    }
}

private final class PinnedOriginRecordingBrowserState: BrowserState {
    struct CreateTabRequest: Equatable {
        let url: String?
        let customGuid: String?
        let focusAfterCreate: Bool
    }

    private(set) var createTabRequests: [CreateTabRequest] = []
    private(set) var routingExemptBackgroundTabURLs: [String] = []
    var onOpenRoutingExemptBackgroundTab: ((String) -> Void)?

    override func createTab(
        _ url: String?,
        customGuid: String?,
        focusAfterCreate: Bool,
        fromPinOrBookmark: Bool
    ) {
        createTabRequests.append(
            .init(
                url: url,
                customGuid: customGuid,
                focusAfterCreate: focusAfterCreate
            )
        )
    }

    override func openBackgroundTabBypassingSpaceRouting(_ url: String) {
        routingExemptBackgroundTabURLs.append(url)
        onOpenRoutingExemptBackgroundTab?(url)
    }
}

private final class PinnedEditWebContentWrapperSpy: NSObject, WebContentWrapper {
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
    @objc dynamic var devToolsTargetId: String? = nil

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

    private(set) var navigatedURLs: [String] = []
    private(set) var customValues: [String] = []

    init(urlString: String?) {
        self.urlString = urlString
        super.init()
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
    func moveSelf(toWindow targetWindowId: Int64,
                  andAddToGroupTokenHex targetGroupTokenHex: String,
                  beforeTabId anchorTabId: Int64) {}
    func moveSelf(toWindow targetWindowId: Int64,
                  andAddToGroupTokenHex targetGroupTokenHex: String,
                  afterTabId anchorTabId: Int64) {}
    func moveSplit(toNewWindow activateNewWindow: Bool) {}
    func moveSplit(toWindow targetWindowId: Int64, at insertIndex: Int) {}
    func updateTabCustomTitle(_ title: String) {}
    func updateTabCustomIcon(_ icon: String) {}
    func updateTabCustomValue(_ customValue: String) { customValues.append(customValue) }
    func focus() {}
    func restoreFocus() {}
    func updateSecurityState(_ securityState: [AnyHashable: Any]) {}
    func updateIsPeekSurface(_ isPeekSurface: Bool) {}
    func updateIsPeekPresented(_ presented: Bool) {}
    func toggleAudioMuted() {}
    func setAudioMuted(_ muted: Bool) {}
    func muteAudio() {}
    func unmuteAudio() {}
}
