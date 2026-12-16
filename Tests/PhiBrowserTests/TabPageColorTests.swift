// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import XCTest
@testable import Phi

@MainActor
final class TabPageColorTests: XCTestCase {
    func testCachedColorIsAvailableImmediately() {
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://example.com")
        wrapper.pageColor = .black
        let tab = makeTab(wrapper)
        XCTAssertEqual(tab.pageColor, .black)
    }

    func testColorAndNilUpdatesArePublishedOnMainThread() {
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://example.com")
        let tab = makeTab(wrapper)
        var receivedOnMainThread = true
        let observation = tab.$pageColor.sink { _ in
            receivedOnMainThread = receivedOnMainThread && Thread.isMainThread
        }
        wrapper.pageColor = .white
        drainPageColorUpdates()
        XCTAssertEqual(tab.pageColor, .white)
        wrapper.pageColor = nil
        drainPageColorUpdates()
        XCTAssertNil(tab.pageColor)
        XCTAssertTrue(receivedOnMainThread)
        withExtendedLifetime(observation) {}
    }

    func testReplacementRejectsQueuedAndLaterUpdatesFromOldWrapper() {
        let old = PageColorTestWebContentWrapper(urlString: "https://old.example")
        let replacement = PageColorTestWebContentWrapper(urlString: "https://new.example")
        replacement.pageColor = .white
        let tab = makeTab(old)
        old.pageColor = .black
        tab.setWebContentsWrapper(wrapper: replacement)
        XCTAssertEqual(tab.pageColor, .white)
        old.pageColor = .red
        drainPageColorUpdates()
        XCTAssertEqual(tab.pageColor, .white)
    }

    func testRemovalClearsColorAndRejectsOldUpdates() {
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://example.com")
        wrapper.pageColor = .black
        let tab = makeTab(wrapper)
        tab.setWebContentsWrapper(wrapper: nil)
        XCTAssertNil(tab.pageColor)
        wrapper.pageColor = .white
        drainPageColorUpdates()
        XCTAssertNil(tab.pageColor)
    }

    func testLegacyWrapperDoesNotReadOrObservePageColor() {
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://example.com")
        wrapper.supportsPageColor = false
        let tab = makeTab(wrapper)
        XCTAssertNil(tab.pageColor)
        XCTAssertEqual(wrapper.pageColorReadCount, 0)
        XCTAssertEqual(wrapper.pageColorObservationCount, 0)
    }

    private func makeTab(_ wrapper: PageColorTestWebContentWrapper) -> Tab {
        Tab(url: wrapper.urlString, isActive: true, index: 0, webContentView: wrapper)
    }
}

@MainActor
final class TabAudioStateTests: XCTestCase {
    /// A pinned tab keeps its `Tab` after its contents close; the capture dot
    /// must go with the contents.
    func testRemovalClearsCaptureState() {
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://meet.example")
        wrapper.isCapturingVideo = true
        wrapper.isBeingMirrored = true
        let tab = makeTab(wrapper)
        XCTAssertTrue(tab.isCapturingMedia, "Precondition.")
        XCTAssertTrue(tab.isBeingSharedRemotely, "Precondition.")

        tab.setWebContentsWrapper(wrapper: nil)

        XCTAssertFalse(tab.isCapturingMedia)
        XCTAssertFalse(tab.isBeingSharedRemotely)
    }

    func testSessionMuteRemainsVisibleAfterAudibilityExpires() {
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://media.example")
        wrapper.isCurrentlyAudible = true
        let tab = makeTab(wrapper)
        var states: [Bool] = []
        let observation = tab.audioMutePublisher.sink { states.append($0) }
        wrapper.isMediaSessionMuted = true
        wrapper.isCurrentlyAudible = false
        XCTAssertFalse(tab.isCurrentlyAudible)
        XCTAssertFalse(tab.isAudioMuted)
        XCTAssertTrue(tab.isMediaSessionMuted)
        XCTAssertTrue(tab.isMuted)
        XCTAssertEqual(states, [false, true])
        wrapper.isMediaSessionMuted = false
        XCTAssertFalse(tab.isMuted)
        XCTAssertEqual(states, [false, true, false])
        withExtendedLifetime(observation) {}
    }

    func testEitherMuteSourceKeepsTheMutedIndicator() {
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://media.example")
        wrapper.isAudioMuted = true
        wrapper.isMediaSessionMuted = true
        let tab = makeTab(wrapper)
        wrapper.isAudioMuted = false
        XCTAssertTrue(tab.isMuted)
        wrapper.isAudioMuted = true
        wrapper.isMediaSessionMuted = false
        XCTAssertTrue(tab.isMuted)
        wrapper.isAudioMuted = false
        XCTAssertFalse(tab.isMuted)
    }

    func testReplacementAndRemovalClearSessionStateAndRejectOldUpdates() {
        let old = PageColorTestWebContentWrapper(urlString: "https://old.example")
        old.isMediaSessionMuted = true
        let tab = makeTab(old)
        let replacement = PageColorTestWebContentWrapper(urlString: "https://new.example")
        tab.setWebContentsWrapper(wrapper: replacement)
        XCTAssertFalse(tab.isMuted)
        old.isMediaSessionMuted = false
        old.isMediaSessionMuted = true
        XCTAssertFalse(tab.isMuted)
        replacement.isMediaSessionMuted = true
        XCTAssertTrue(tab.isMuted)
        tab.setWebContentsWrapper(wrapper: nil)
        XCTAssertFalse(tab.isMuted)
        replacement.isAudioMuted = true
        XCTAssertFalse(tab.isMuted)
    }

    func testClickUsesNativeToggleWithoutOptimisticStateChanges() {
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://media.example")
        wrapper.isMediaSessionMuted = true
        let tab = makeTab(wrapper)
        tab.toggleAudioMuted()
        XCTAssertEqual(wrapper.toggleAudioMutedCallCount, 1)
        XCTAssertTrue(wrapper.audioMuteRequests.isEmpty)
        XCTAssertTrue(tab.isMuted)
        wrapper.isMediaSessionMuted = false
        XCTAssertFalse(tab.isMuted)
    }

    func testLegacyFrameworkKeepsTabMuteBehavior() {
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://media.example")
        wrapper.supportsSessionMute = false
        wrapper.isMediaSessionMuted = true
        let tab = makeTab(wrapper)
        XCTAssertFalse(tab.isMediaSessionMuted)
        tab.toggleAudioMuted()
        XCTAssertEqual(wrapper.audioMuteRequests, [true])
        wrapper.isAudioMuted = true
        tab.toggleAudioMuted()
        XCTAssertEqual(wrapper.audioMuteRequests, [true, false])
        XCTAssertEqual(wrapper.toggleAudioMutedCallCount, 0)
    }

    private func makeTab(_ wrapper: PageColorTestWebContentWrapper) -> Tab {
        Tab(url: wrapper.urlString, isActive: true, index: 0, webContentView: wrapper)
    }
}

@MainActor
final class TabKeepLoadedTests: XCTestCase {
    private let setting = PhiPreferences.GeneralSettings.keepPinnedTabsLoaded
    private var originalSetting: Any?

    override func setUpWithError() throws {
        originalSetting = UserDefaults.standard.object(forKey: setting.rawValue)
        UserDefaults.standard.set(true, forKey: setting.rawValue)
    }

    override func tearDownWithError() throws {
        if let originalSetting {
            UserDefaults.standard.set(originalSetting, forKey: setting.rawValue)
        } else {
            UserDefaults.standard.removeObject(forKey: setting.rawValue)
        }
    }

    func testTurningTheSettingOffReleasesPinnedTabsAndTurningItOnKeepsThemAgain() {
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://mail.example")
        let tab = makeTab(wrapper)
        tab.isPinned = true
        XCTAssertEqual(wrapper.keepLoadedPushes.last, true)
        XCTAssertEqual(pushes(to: wrapper, afterSetting: false), [false])
        XCTAssertEqual(pushes(to: wrapper, afterSetting: true), [true])
    }

    func testPinningWhileTheSettingIsOffDoesNotKeepTheTabLoaded() {
        UserDefaults.standard.set(false, forKey: setting.rawValue)
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://mail.example")
        let tab = makeTab(wrapper)
        tab.isPinned = true
        XCTAssertEqual(wrapper.keepLoadedPushes.last, false)
    }

    /// The live strip tab of a restored Pinned tab is not `isPinned`; only
    /// the record bound to the same wrapper is. Turning the setting off and
    /// on must not make the live tab push its `false` over the record.
    func testSettingReachesARestoredPinnedTabThroughItsRecordOnly() {
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://chat.example")
        let liveTab = makeTab(wrapper)
        let record = Tab(url: wrapper.urlString, isActive: false, index: 0)
        record.isPinned = true
        record.setWebContentsWrapper(wrapper: wrapper)
        XCTAssertEqual(pushes(to: wrapper, afterSetting: false), [false])
        XCTAssertEqual(pushes(to: wrapper, afterSetting: true), [true])
        withExtendedLifetime(liveTab) {}
    }

    func testPinningKeepsTheTabLoadedAndUnpinningReleasesIt() {
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://mail.example")
        let tab = makeTab(wrapper)
        tab.isPinned = true
        XCTAssertEqual(wrapper.keepLoadedPushes.last, true)
        tab.isPinned = false
        XCTAssertEqual(wrapper.keepLoadedPushes.last, false)
    }

    func testNewWrapperReceivesTheCurrentValueImmediately() {
        let tab = makeTab(PageColorTestWebContentWrapper(urlString: "https://old.example"))
        tab.isPinned = true
        let replacement = PageColorTestWebContentWrapper(urlString: "https://new.example")
        tab.setWebContentsWrapper(wrapper: replacement)
        XCTAssertEqual(replacement.keepLoadedPushes, [true])
    }

    /// A pinned tab restored, opened from its saved entry or dragged into the
    /// pinned area is a live strip tab that is not `isPinned`, bound to the
    /// pinned record that is.
    func testRestoredPinnedTabIsKeptLoadedThroughItsRecordUntilUnpinned() {
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://chat.example")
        let liveTab = makeTab(wrapper)
        let record = Tab(url: wrapper.urlString, isActive: false, index: 0)
        record.isPinned = true
        record.setWebContentsWrapper(wrapper: wrapper)
        XCTAssertEqual(wrapper.keepLoadedPushes.last, true)
        // Every unpin path assigns `false` to the live tab.
        liveTab.isPinned = false
        XCTAssertEqual(wrapper.keepLoadedPushes.last, false)
    }

    func testOlderFrameworkIsNeverAsked() {
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://mail.example")
        wrapper.supportsKeepLoaded = false
        let tab = makeTab(wrapper)
        tab.isPinned = true
        XCTAssertTrue(wrapper.keepLoadedPushes.isEmpty)
    }

    private func makeTab(_ wrapper: PageColorTestWebContentWrapper) -> Tab {
        Tab(url: wrapper.urlString, isActive: true, index: 0, webContentView: wrapper)
    }

    /// Sets the Keep pinned tabs loaded setting and returns what `wrapper`
    /// received because of it.
    private func pushes(to wrapper: PageColorTestWebContentWrapper, afterSetting value: Bool) -> [Bool] {
        let before = wrapper.keepLoadedPushes.count
        UserDefaults.standard.set(value, forKey: setting.rawValue)
        drainPageColorUpdates()
        return Array(wrapper.keepLoadedPushes.dropFirst(before))
    }
}

@MainActor
func drainPageColorUpdates() {
    XCTAssertEqual(XCTWaiter.wait(for: [pageColorUpdateDrainExpectation()], timeout: 5), .completed)
}

@MainActor
func pageColorUpdateDrainExpectation() -> XCTestExpectation {
    let drained = XCTestExpectation(description: "Tab and header main-queue updates completed")
    DispatchQueue.main.async {
        DispatchQueue.main.async {
            DispatchQueue.main.async { drained.fulfill() }
        }
    }
    return drained
}

final class PageColorTestWebContentWrapper: NSObject, WebContentWrapper {
    let mediaControls: PhiMediaControls = InactiveMediaControlsStub()
    private weak var storedNativeView: NSView?
    private(set) var nativeViewReadCount = 0
    @objc dynamic var nativeView: NSView? {
        get {
            nativeViewReadCount += 1
            return storedNativeView
        }
        set { storedNativeView = newValue }
    }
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
    var supportsSessionMute = true
    var toggleAudioMutedCallCount = 0
    var audioMuteRequests: [Bool] = []
    var supportsPageColor = true
    var supportsKeepLoaded = true
    private(set) var keepLoadedPushes: [Bool] = []
    private(set) var boundTabPushes: [Bool] = []
    /// Custom value and bound-tab pushes in the order they came.
    private(set) var bindingPushLog: [String] = []
    private var storedPageColor: NSColor?
    private(set) var pageColorReadCount = 0
    private(set) var pageColorObservationCount = 0
    @objc dynamic var pageColor: NSColor? {
        get {
            pageColorReadCount += 1
            return storedPageColor
        }
        set { storedPageColor = newValue }
    }

    override func responds(to selector: Selector!) -> Bool {
        if selector == NSSelectorFromString("pageColor"), !supportsPageColor { return false }
        if selector == NSSelectorFromString("setPhiKeepLoaded:"), !supportsKeepLoaded { return false }
        if !supportsSessionMute,
           selector == NSSelectorFromString("isMediaSessionMuted")
            || selector == NSSelectorFromString("toggleAudioMuted") { return false }
        return super.responds(to: selector)
    }

    override func addObserver(_ observer: NSObject, forKeyPath keyPath: String,
                              options: NSKeyValueObservingOptions, context: UnsafeMutableRawPointer?) {
        if keyPath == "pageColor" { pageColorObservationCount += 1 }
        super.addObserver(observer, forKeyPath: keyPath, options: options, context: context)
    }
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

    private(set) var setAsActiveTabCallCount = 0
    private(set) var updatedCustomValues: [String] = []
    private(set) var updatedCustomTitles: [String] = []
    private(set) var updatedCustomIcons: [String] = []
    private(set) var closeCallCount = 0
    private(set) var restoreFocusCallCount = 0

    init(urlString: String?) {
        self.urlString = urlString
        super.init()
    }

    func close() { closeCallCount += 1 }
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
    func navigate(toURL urlString: String) { self.urlString = urlString }
    func navigateInPlace(toURL urlString: String) {}
    func setAsActiveTab() { setAsActiveTabCallCount += 1 }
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
    func updateTabCustomTitle(_ title: String) { updatedCustomTitles.append(title) }
    func updateTabCustomIcon(_ icon: String) { updatedCustomIcons.append(icon) }
    func updateTabCustomValue(_ customValue: String) {
        updatedCustomValues.append(customValue)
        bindingPushLog.append("customValue=\(customValue)")
    }
    func focus() {}
    func restoreFocus() { restoreFocusCallCount += 1 }
    func updateSecurityState(_ securityState: [AnyHashable: Any]) {}
    func updateIsPeekSurface(_ isPeekSurface: Bool) {}
    func updateIsPeekPresented(_ presented: Bool) {}
    func toggleAudioMuted() { toggleAudioMutedCallCount += 1 }
    func setAudioMuted(_ muted: Bool) { audioMuteRequests.append(muted) }
    func muteAudio() {}
    func unmuteAudio() {}
    func setPhiKeepLoaded(_ keepLoaded: Bool) { keepLoadedPushes.append(keepLoaded) }
    func setPhiBoundTab(_ bound: Bool) {
        boundTabPushes.append(bound)
        bindingPushLog.append("bound=\(bound)")
    }
}
