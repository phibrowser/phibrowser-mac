// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import XCTest
@testable import Phi

/// Dev's tests of tab and Pin icons (`3ecf19f3`, `7572e282`), on the
/// core-backed fixture of the data core's integration branch: bookmarks are
/// seeded through the core, and a Pin's icon is read from the Pin facade,
/// where the core keeps it on this device (docs/phi-data-core.md, "The merge
/// of the Mac dev line at `ea473d12`").
@MainActor
final class SpaceUndoTabIconTests: XCTestCase {
    private let icon = IconPickerSelection.phiIcon(id: "star").storageValue
    private var core: CoreBackedStore!
    private var store: LocalStore!
    private var state: BrowserState!
    private var undoWindow: TestUndoWindow!

    override func setUp() async throws {
        core = try await CoreBackedStore.make()
        store = core.store
        // No Chromium Browser has this id; bridge requests reach no real tabs.
        state = BrowserState(windowId: -982641, localStore: store, profileId: LocalStore.defaultProfileId,
                             spaceId: LocalStore.defaultSpaceId)
        state.tabs = (1...3).map { Tab(guid: $0, url: "https://e\($0).example", isActive: false, index: $0 - 1) }
        state.updateNormalTabs()
        undoWindow = TestUndoWindow([state])
        TestUndoWindow.install([undoWindow])
    }

    override func tearDown() async throws {
        TestUndoWindow.uninstall()
        undoWindow = nil
        state = nil
        await core?.close()
        store = nil
    }

    private var undoTitle: String? { SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow) }

    private func perform(redo: Bool) async {
        await SpaceUndoCenter.shared.perform(redo: redo, in: undoWindow)
    }

    private func tab(_ id: Int) throws -> Tab {
        try XCTUnwrap(state.tabs.first { $0.guid == id })
    }

    private func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    /// A pinned record "pin" whose page is open as tab 10.
    private func addOpenPin(icon: String? = nil) -> (record: Tab, live: Tab) {
        let record = Tab(guid: 10, url: "https://pin.example", isActive: false, index: 0,
                         title: "Pin", customGuid: "pin")
        record.isOpenned = true
        record.customIcon = icon
        state.pinnedTabs = [record]
        let live = Tab(guid: 10, url: "https://pin.example", isActive: false, index: state.tabs.count,
                       customGuid: "pin")
        live.isPinned = true
        state.tabs.append(live)
        return (record, live)
    }

    func testTabIconIsUndoneAndRedone() async throws {
        state.setTabIcon(try tab(2), to: icon)
        XCTAssertEqual(try tab(2).customIcon, icon)
        XCTAssertEqual(undoTitle, "Undo Change Icon")

        await perform(redo: false)
        XCTAssertNil(try tab(2).customIcon)
        await perform(redo: true)
        XCTAssertEqual(try tab(2).customIcon, icon)
    }

    func testUnchangedIconIsNotRecorded() throws {
        state.setTabIcon(try tab(2), to: nil)
        XCTAssertNil(undoTitle)
    }

    func testIconChangedSinceIsNotOverwritten() async throws {
        state.setTabIcon(try tab(2), to: icon)
        try tab(2).customIcon = "emoji:other"

        await perform(redo: false)
        XCTAssertEqual(try tab(2).customIcon, "emoji:other")
    }

    func testTabIconReachesChromium() {
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://mail.example")
        let live = Tab(guid: 20, url: "https://mail.example", isActive: false, index: 0, webContentView: wrapper)

        live.customIcon = icon
        live.customIcon = nil

        XCTAssertEqual(wrapper.updatedCustomIcons, [icon, ""])
    }

    func testClosedTabKeepsItsIconForUndoClose() throws {
        try tab(2).customIcon = icon
        let snapshot = ClosedTabsSnapshot(tabs: [try tab(2)], state: state)
        XCTAssertEqual(snapshot.pages.first?.customIcon, icon)
    }

    func testPinnedTabIconChangesTheRecordAndItsOpenTabAndIsUndone() async throws {
        let (record, live) = addOpenPin()

        state.setTabIcon(live, to: icon)
        XCTAssertEqual(record.customIcon, icon)
        XCTAssertEqual(live.customIcon, icon)
        XCTAssertEqual(undoTitle, "Undo Change Icon")

        await perform(redo: false)
        XCTAssertNil(record.customIcon)
        XCTAssertNil(live.customIcon)
    }

    func testUnpinnedTabKeepsThePinnedIcon() {
        let (_, live) = addOpenPin(icon: icon)

        state.movePinnedTabOut(pinnedGuid: "pin", to: 0)

        XCTAssertFalse(live.isPinned)
        XCTAssertEqual(live.customIcon, icon)
    }

    func testSavedPinnedRecordKeepsItsTitleAndIconFromChromium() throws {
        let pin = PinRecord(id: "pin", owner: .space(profileId: state.profileId, spaceId: state.spaceId),
                            url: "https://pin.example", title: "Pin", index: 0, splitPartnerId: nil,
                            splitPaneIds: [], layout: nil, lastSeen: nil, icon: icon, favicon: nil,
                            lineageId: nil, createdDate: Date(), overrideTitle: nil)
        let record = Tab(pin: pin)
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://pin.example")

        record.setWebContentsWrapper(wrapper: wrapper)
        record.applyStoredTitle("Edited")
        record.customIcon = nil

        XCTAssertEqual(wrapper.updatedCustomTitles, [])
        XCTAssertEqual(wrapper.updatedCustomIcons, [])
    }

    func testUnpinKeepsOnlyANameTheUserGave() {
        let (record, live) = addOpenPin()
        record.storedTitle = "Page"
        live.title = "Page"

        state.movePinnedTabOut(pinnedGuid: "pin", to: 0)
        XCTAssertNil(live.customTitle)

        let (edited, editedLive) = addOpenPin()
        edited.storedTitle = "Work"
        editedLive.title = "Page"

        state.movePinnedTabOut(pinnedGuid: "pin", to: 0)
        XCTAssertEqual(editedLive.customTitle, "Work")
    }

    func testSplitIconIsUndoneAndRedone() async throws {
        state.handleSplitCreated(splitId: "split", tabIds: [1, 2], layout: .vertical, fractions: [0.5, 0.5])

        state.setSplitIcon("split", to: icon)
        XCTAssertEqual(state.splitGroup(forId: "split")?.icon, icon)
        XCTAssertEqual(state.splitGroup(forId: "split")?.showsAsOneTab, true)
        XCTAssertEqual(undoTitle, "Undo Change Split Icon")

        await perform(redo: false)
        XCTAssertNil(state.splitGroup(forId: "split")?.icon)
        XCTAssertEqual(state.splitGroup(forId: "split")?.showsAsOneTab, false)
        await perform(redo: true)
        XCTAssertEqual(state.splitGroup(forId: "split")?.icon, icon)
    }

    func testSplitIconChangedSinceIsNotOverwritten() async throws {
        state.handleSplitCreated(splitId: "split", tabIds: [1, 2], layout: .vertical, fractions: [0.5, 0.5])
        state.setSplitIcon("split", to: icon)
        state.handleSplitVisualsChanged(splitId: "split", layout: .vertical, fractions: [0.5, 0.5],
                                        icon: "emoji:other")

        await perform(redo: false)
        XCTAssertEqual(state.splitGroup(forId: "split")?.icon, "emoji:other")
    }

    func testSplitRecreatedUnderANewIdKeepsItsIconUndo() async throws {
        state.handleSplitCreated(splitId: "split", tabIds: [1, 2], layout: .vertical, fractions: [0.5, 0.5])
        state.setSplitIcon("split", to: icon)
        state.splits = [SplitGroup(id: "split-2", tabIds: [1, 2], layout: .vertical, fractions: [0.5, 0.5],
                                   icon: icon)]

        await perform(redo: false)
        XCTAssertNil(state.splitGroup(forId: "split-2")?.icon)
    }

    func testResetNameAndIconIsOneUndoStep() async throws {
        state.renameTab(try tab(2), to: "Mail")
        state.setTabIcon(try tab(2), to: icon)

        state.resetNameAndIcon(of: try tab(2))
        XCTAssertNil(try tab(2).customTitle)
        XCTAssertNil(try tab(2).customIcon)
        XCTAssertEqual(undoTitle, "Undo Reset Name and Icon")

        await perform(redo: false)
        XCTAssertEqual(try tab(2).customTitle, "Mail")
        XCTAssertEqual(try tab(2).customIcon, icon)
    }

    func testResetSplitNameAndIconIsOneUndoStep() async throws {
        state.handleSplitCreated(splitId: "split", tabIds: [1, 2], layout: .vertical, fractions: [0.5, 0.5])
        state.renameSplit("split", to: "Trip")
        state.setSplitIcon("split", to: icon)

        state.resetSplitNameAndIcon("split")
        XCTAssertEqual(state.splitGroup(forId: "split")?.showsAsOneTab, false)
        XCTAssertEqual(undoTitle, "Undo Reset Name and Icon")

        await perform(redo: false)
        XCTAssertEqual(state.splitGroup(forId: "split")?.title, "Trip")
        XCTAssertEqual(state.splitGroup(forId: "split")?.icon, icon)
    }

    func testPinningSavesTheTabIcon() async throws {
        try tab(2).customIcon = icon

        let guid = try XCTUnwrap(state.moveNormalTabToPinned(try tab(2), after: nil))

        try await CoreBackedStore.waitUntil("the Pin's icon") { pinIcon(guid) == .some(icon) }
    }

    func testUnpinnedClosedPinnedSplitGivesEachPaneItsIcon() throws {
        let icons: [String?] = [icon, "emoji:second", "emoji:third"]
        state.pinnedTabs = icons.enumerated().map { index, icon in
            let record = Tab(guid: 40 + index, url: "https://pane\(index).example", isActive: false, index: index,
                             title: "Pane \(index)", customGuid: "pane\(index)")
            record.customIcon = icon
            record.pinnedSplitIcon = "emoji:split"
            return record
        }

        state.unpinClosedPinnedSplit(dbGuids: ["pane0", "pane1", "pane2"])

        let primaryGuid = try XCTUnwrap(state.pendingPrimarySplitTargetByGuid.keys.first)
        let primary = Tab(guid: 50, url: "https://pane0.example", isActive: true, index: state.tabs.count,
                          customGuid: primaryGuid)
        state.tabs.append(primary)
        state.consumePendingPrimarySplit(for: primary)
        XCTAssertEqual(primary.customIcon, icon)

        let (partnerGuid, partnerPending) = try XCTUnwrap(state.pendingSplitPartnerByCustomGuid.first)
        XCTAssertEqual(partnerPending.paneIcons, ["emoji:second", "emoji:third"])
        let partner = Tab(guid: 51, url: "https://pane1.example", isActive: true, index: state.tabs.count,
                          customGuid: partnerGuid)
        state.tabs.append(partner)
        state.consumePendingSplitPartner(for: partner)
        XCTAssertEqual(partnerPending.splitIcon, "emoji:split")
        XCTAssertEqual(partner.customIcon, "emoji:second")
    }

    /// The icon of a Pin at the window's place, as the Pin facade has it.
    private func pinIcon(_ id: String) -> String?? {
        core.pinList(profileId: state.profileId, spaceId: state.spaceId).record(id).map(\.icon)
    }

    func testPinningAnOpenBookmarkSavesItsIcon() async throws {
        let id = try await core.addBookmark(url: "https://bookmark.example", title: "Bookmark",
                                            profileId: state.profileId, spaceId: state.spaceId,
                                            icons: BookmarkIcons(panes: [icon]))
        try await CoreBackedStore.waitUntil("the bookmark") { state.bookmarkManager.bookmark(withGuid: id) != nil }
        let bookmark = try XCTUnwrap(state.bookmarkManager.bookmark(withGuid: id))
        let live = Tab(guid: 20, url: "https://bookmark.example", isActive: false, index: state.tabs.count,
                       customGuid: id)
        state.tabs.append(live)
        state.syncAllBookmarksOpenedState()
        XCTAssertEqual(live.customIcon, icon)

        let guid = try XCTUnwrap(state.moveBookmarkOut(bookmark, afterPinnedGuid: nil))

        try await CoreBackedStore.waitUntil("the Pin's icon") { pinIcon(guid) == .some(icon) }
    }

    func testPinningAnOpenSplitBookmarkSavesItsIcons() async throws {
        let id = try await core.addBookmark(url: "https://left.example", title: "Split",
                                            profileId: state.profileId, spaceId: state.spaceId,
                                            secondaryUrl: "https://right.example",
                                            icons: BookmarkIcons(panes: [icon], split: "emoji:split"))
        try await CoreBackedStore.waitUntil("the bookmark") { state.bookmarkManager.bookmark(withGuid: id) != nil }
        let bookmark = try XCTUnwrap(state.bookmarkManager.bookmark(withGuid: id))
        let left = Tab(guid: 30, url: "https://left.example", isActive: false, index: state.tabs.count)
        let right = Tab(guid: 31, url: "https://right.example", isActive: false, index: state.tabs.count + 1)
        state.tabs.append(contentsOf: [left, right])
        state.splits = [SplitGroup(id: "split-30-31", tabIds: [30, 31], layout: .vertical, fractions: [0.5, 0.5])]
        state.splitBookmarkBindings[bookmark.guid] = "split-30-31"
        state.syncAllBookmarksOpenedState()

        let lastGuid = try XCTUnwrap(state.moveBookmarkOut(bookmark, afterPinnedGuid: nil))

        // The right page has no icon, so its Pin shows the page's favicon (nil).
        try await CoreBackedStore.waitUntil("the panes' icons") {
            let rows = core.pinList(profileId: state.profileId, spaceId: state.spaceId).rows
            let leftRow = rows.first { $0.id != lastGuid && $0.url == "https://left.example" }
            let rightRow = rows.first { $0.id == lastGuid }
            return leftRow?.icon == icon && rightRow != nil && rightRow?.icon == nil
                && leftRow?.splitIcon == "emoji:split" && rightRow?.splitIcon == "emoji:split"
        }
    }
}
