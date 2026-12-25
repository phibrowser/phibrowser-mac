// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import XCTest
@testable import Phi

/// What a window does with its live tabs when the store's Pins change. On
/// this branch the Pins are the core's (step T: seeded through the core,
/// which gives each Pin its ID). The legacy store's variant merge of a scope
/// widening and its lineage rebind are the core's now (hostless
/// `PinAdapterTests`), and the four tests that ran them on legacy rows are
/// removed (docs/phi-data-core.md, "The app-hosted tests and the core").
@MainActor
final class BrowserStatePinnedTabScopeVariantSyncTests: XCTestCase {
    override func tearDownWithError() throws {
        CoreBackedStore.closeAllBlocking()
    }

    private struct LiveBinding {
        let liveTab: Tab
        let wrapper: PinnedScopeVariantWebContentWrapperSpy
    }

    /// A sidebar item can keep an unpinned record alive after it leaves
    /// `pinnedTabs`; still bound, the record would tell Chromium to keep the
    /// unpinned tab loaded whenever the Keep pinned tabs loaded setting changes.
    func testAnUnpinnedRecordLetsGoOfTheLiveTab() throws {
        let core = try CoreBackedStore.makeBlocking()
        let pin = try core.seed { try await $0.addPin(url: "https://pin.example", title: "Pin") }
        let state = BrowserState(windowId: 1, localStore: core.store,
                                 profileId: "Default", spaceId: LocalStore.defaultSpaceId)
        try waitUntil(describing: "the Pin reaches the window") {
            state.pinnedTabs.contains { $0.guidInLocalDB == pin }
        }
        let record = try XCTUnwrap(state.pinnedTabs.first { $0.guidInLocalDB == pin })
        _ = bindLiveTab(record, to: state, chromiumGuid: 101)

        let place = PinPlace(profileId: "Default", spaceId: LocalStore.defaultSpaceId)
        try core.seed { try await $0.pin(.delete(ids: [pin], at: place)) }
        try waitUntil(describing: "the unpin reaches the window") {
            state.pinnedTabs.isEmpty
        }

        XCTAssertNil(record.webContentWrapper)
    }

    func testRemovedPinBindingsLeaveLiveSplitAccessibleAsNormalTabs() throws {
        let core = try CoreBackedStore.makeBlocking()
        let left = try core.seed { try await $0.addPin(url: "https://left.example", title: "Left") }
        let right = try core.seed { try await $0.addPin(url: "https://right.example", title: "Right") }
        let state = BrowserState(windowId: 77, localStore: core.store, profileId: "Default",
                                 spaceId: LocalStore.defaultSpaceId)
        try waitUntil(describing: "the Pins reach the window") {
            Set(state.pinnedTabs.compactMap(\.guidInLocalDB)).isSuperset(of: [left, right])
        }
        let leftBinding = bindLiveTab(try XCTUnwrap(state.pinnedTabs.first { $0.guidInLocalDB == left }),
                                      to: state, chromiumGuid: 501)
        let rightBinding = bindLiveTab(try XCTUnwrap(state.pinnedTabs.first { $0.guidInLocalDB == right }),
                                       to: state, chromiumGuid: 502)
        state.splits = [SplitGroup(id: "split", tabIds: [501, 502],
                                  layout: .horizontal, fractions: [0.5, 0.5], isPinned: true)]
        state.detachLiveTabsFromRemovedPins([left, right])
        XCTAssertEqual(state.tabs.count, 2)
        XCTAssertNil(leftBinding.liveTab.guidInLocalDB)
        XCTAssertNil(rightBinding.liveTab.guidInLocalDB)
        XCTAssertFalse(leftBinding.liveTab.isPinned)
        XCTAssertFalse(rightBinding.liveTab.isPinned)
        XCTAssertFalse(try XCTUnwrap(state.splits.first).isPinned)
        XCTAssertEqual(state.splits.first?.layout, .horizontal)
    }

    private func bindLiveTab(
        _ runtimeTab: Tab,
        to state: BrowserState,
        chromiumGuid: Int
    ) -> LiveBinding {
        let wrapper = PinnedScopeVariantWebContentWrapperSpy(
            urlString: runtimeTab.pinnedUrl ?? runtimeTab.url,
            title: runtimeTab.storedTitle
        )
        let liveTab = Tab(
            guid: chromiumGuid,
            url: runtimeTab.pinnedUrl ?? runtimeTab.url,
            isActive: false,
            index: state.tabs.count,
            title: runtimeTab.storedTitle,
            webContentView: wrapper,
            customGuid: runtimeTab.guidInLocalDB
        )
        liveTab.isPinned = true
        liveTab.pinnedLineageId = runtimeTab.pinnedLineageId
        state.tabs.append(liveTab)
        runtimeTab.isOpenned = true
        runtimeTab.guid = liveTab.guid
        runtimeTab.setWebContentsWrapper(wrapper: wrapper)
        return LiveBinding(liveTab: liveTab, wrapper: wrapper)
    }

    private func waitUntil(
        describing expectation: String,
        timeout: TimeInterval = 2,
        condition: () -> Bool
    ) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTFail("Timed out waiting for: \(expectation)")
    }
}

final class PinnedScopeVariantWebContentWrapperSpy: NSObject, WebContentWrapper {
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

    init(urlString: String?, title: String?) {
        self.urlString = urlString
        self.title = title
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
