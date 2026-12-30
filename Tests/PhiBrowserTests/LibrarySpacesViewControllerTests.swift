// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import XCTest
@testable import Phi

/// Dev's tests of the Library's Spaces row, on the core-backed fixture of the
/// data core's integration branch: the Spaces and bookmarks are seeded through
/// the core, the tests name a Space by its key ("s0", "s1", ...), and `sid`
/// gives the ID that the core gave it (docs/phi-data-core.md, "The merge of
/// the Mac dev line at `ea473d12`").
@MainActor
final class LibrarySpacesViewControllerTests: XCTestCase {
    private var core: CoreBackedStore!
    private var store: LocalStore!
    /// The seeded Spaces' keys and the IDs that the core gave them.
    private var spaceIdsByKey: [String: String] = [:]
    private var window: NSWindow!
    private var manager: SpaceManager!
    private var previousBoundAccount: Any?
    private let spaces = CurrentValueSubject<[Space], Never>([])

    override func setUp() async throws {
        core = try await CoreBackedStore.make(profiles: [("p", "P"), ("q", "Q")])
        store = core.store
        previousBoundAccount = UserDefaults.standard.object(forKey: SpaceManager.lastBoundAccountUserIDKey)
    }

    override func tearDown() async throws {
        window?.close()
        window = nil
        manager?.discardSpacePrewarm()
        manager = nil
        let accountDirectory = store.account.userDataStorage
        await core?.close()
        store = nil
        try? FileManager.default.removeItem(at: accountDirectory)
        UserDefaults.standard.set(previousBoundAccount, forKey: SpaceManager.lastBoundAccountUserIDKey)
    }

    func testEveryCardIsBuiltOnceAndKeptWhileScrolling() async throws {
        let controller = try await show(count: 8)
        let first = Array(controller.cards.keys)
        XCTAssertLessThan(first.count, 8, "Only the cards in sight are built at once")
        XCTAssertFalse(first.isEmpty)
        XCTAssertTrue(controller.cards.values.allSatisfy { $0.lists == nil }, "The lists do not hold up the opening")
        try await waitUntil { controller.cards.count == 8 }
        for (row, card) in controller.cards {
            XCTAssertGreaterThan(try outline(of: card).subviews.filter { $0 is NSTableRowView }.count, 0,
                                 "The bookmarks of \(row) are there before the card scrolls in")
        }

        let cards = controller.cards
        let clip = try XCTUnwrap(controller.collectionView.enclosingScrollView?.contentView)
        let width = controller.collectionView.frame.width
        XCTAssertEqual(width, LibrarySpacesLayout.fittingWidth(cardCount: 8))
        for x in [width - clip.bounds.width, 0, width - clip.bounds.width] {
            for step in 0...20 {
                let origin = clip.bounds.minX + (x - clip.bounds.minX) * CGFloat(step) / 20
                clip.setBoundsOrigin(NSPoint(x: origin, y: 0))
                controller.collectionView.layoutSubtreeIfNeeded()
                XCTAssertEqual(controller.collectionView.frame.width, width)
            }
        }
        XCTAssertEqual(controller.cards, cards)
        for (index, row) in controller.rows.enumerated() where row.spaceID != nil {
            guard let item = controller.collectionView.item(at: index) else { continue }
            XCTAssertTrue(item === cards[row])
        }
    }

    func testCardsMetWhileScrollingAreFilledOnceItStops() async throws {
        let controller = try await show(count: 8)
        let scrollView = try XCTUnwrap(controller.collectionView.enclosingScrollView)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scrollView)
        scrollView.contentView.setBoundsOrigin(NSPoint(x: controller.collectionView.frame.width - scrollView.contentSize.width, y: 0))
        controller.view.layoutSubtreeIfNeeded()
        let last = try XCTUnwrap(card("s7", in: controller))
        XCTAssertNil(last.lists)
        try await waitUntil { controller.cards.values.filter { $0.lists != nil }.count == 8 }
        XCTAssertTrue(card("s7", in: controller) === last)
        XCTAssertGreaterThan(try outline(of: last).subviews.filter { $0 is NSTableRowView }.count, 0)
    }

    func testASpaceGetsANewCardOnlyWhenItsProfileChanges() async throws {
        let controller = try await show(count: 2)
        let space = spaces.value[0]
        let card = try XCTUnwrap(card("s0", in: controller))
        space.update(from: makeSpace(0, name: "Renamed"))
        spaces.send(spaces.value)
        try await settle()
        XCTAssertTrue(self.card("s0", in: controller) === card)

        space.update(from: makeSpace(0, profileID: "q"))
        spaces.send(spaces.value)
        try await settle()
        let replacement = try XCTUnwrap(self.card("s0", in: controller))
        XCTAssertFalse(replacement === card)
        XCTAssertEqual(replacement.lists?.contents.scope.profileId, "q")
        XCTAssertNil(card.lists)
    }

    func testDraggingACardReordersTheRowAndEscapePutsItBack() async throws {
        let controller = try await show(count: 3)
        let card = try XCTUnwrap(card("s0", in: controller))
        let start = card.view.frame.minX

        try drag(card, by: 270)
        XCTAssertEqual(ids(controller), ["s1", "s0", "s2"])
        XCTAssertEqual(card.view.frame.minX, start + 270, accuracy: 0.5, "The card stays under the pointer")
        try await settle()
        XCTAssertEqual(card.view.frame.minX, start + 270, accuracy: 0.5)
        try drag(card, by: 9000)
        XCTAssertEqual(ids(controller), ["s1", "s2", "s0"])
        XCTAssertEqual(controller.rows.last, .add)
        card.handle.cancelOperation(nil)
        try await settle()
        XCTAssertEqual(ids(controller), ["s0", "s1", "s2"])
        XCTAssertEqual(card.view.frame.minX, start, accuracy: 0.5)
        XCTAssertEqual(savedOrder(), ["s0", "s1", "s2"])
    }

    func testDroppingACardSavesTheOrder() async throws {
        let controller = try await show(count: 3, followsStore: true)
        let card = try XCTUnwrap(card("s0", in: controller))
        let start = card.view.frame.minX

        try drag(card, by: 270)
        card.handle.mouseUp(with: try mouse(.leftMouseUp, x: 270))
        try await waitUntil { savedOrder() == ["s1", "s0", "s2"] }
        try await settle()
        XCTAssertEqual(manager.spaces.map { key(of: $0.spaceId) }, ["s1", "s0", "s2"])
        XCTAssertEqual(ids(controller), ["s1", "s0", "s2"])
        XCTAssertEqual(card.view.frame.minX, start + 262, accuracy: 0.5)
        XCTAssertTrue(self.card("s0", in: controller) === card)
    }

    func testTheNameIsAButtonThatOpensItsEditor() async throws {
        let controller = try await show(count: 1, followsStore: true)
        let card = try XCTUnwrap(card("s0", in: controller))
        let name = try XCTUnwrap(descendants(of: card.view, NSButton.self).first { $0.title == "s0" })
        XCTAssertFalse(name.mouseDownCanMoveWindow)
        let field = try XCTUnwrap(descendants(of: card.view, NSTextField.self).first { $0.delegate === card })

        for (command, expected) in [(#selector(NSResponder.cancelOperation(_:)), "s0"),
                                    (#selector(NSResponder.insertNewline(_:)), "Renamed")] {
            _ = name.accessibilityPerformPress()
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            XCTAssertTrue(name.isHidden)
            XCTAssertEqual(field.accessibilityLabel(), field.placeholderString)
            editor.insertText("Renamed", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            editor.doCommand(by: command)
            XCTAssertFalse(name.isHidden)
            XCTAssertNil(field.currentEditor())
            try await waitUntil { manager.spaces.map(\.name) == [expected] && name.title == expected }
        }
    }

    func testAGlobalThemeChangeKeepsTheListsInTheSpacesOwnColors() async throws {
        let controller = try await show(count: 1)
        try await waitUntil { card("s0", in: controller)?.lists != nil }
        let lists = try XCTUnwrap(card("s0", in: controller)?.lists)
        manager.setThemePalette(ThemePalette(color: .systemPink, appearance: .light), forSpaceId: sid("s0"))
        try await settle()
        let own = manager.resolvedTheme(forSpaceId: sid("s0")).colorPair(for: .themeColor)
        XCTAssertEqual(lists.themeSource.currentTheme.colorPair(for: .themeColor), own)

        ThemeManager.shared.themePublisher.send(ThemeManager.shared.currentTheme)
        try await settle()
        XCTAssertEqual(lists.themeSource.currentTheme.colorPair(for: .themeColor), own)
    }

    func testTheShadowSurvivesAnAppearanceChange() async throws {
        let controller = try await show(count: 1)
        let card = try XCTUnwrap(card("s0", in: controller))
        let layer = try XCTUnwrap(card.view.layer)
        try await waitUntil { card.lists != nil }
        let theme = manager.resolvedTheme(forSpaceId: sid("s0"))
        for (appearance, name, alpha) in [(Appearance.dark, NSAppearance.Name.darkAqua, 0.28), (.light, .aqua, 0.14)] {
            card.update(theme: theme, appearance: appearance)
            window.appearance = NSAppearance(named: name)
            try await settle()
            XCTAssertEqual(CGFloat(layer.shadowOpacity) * (layer.shadowColor?.alpha ?? 0), alpha, accuracy: 0.01)
            XCTAssertEqual(layer.shadowRadius, 8)
            XCTAssertEqual(layer.shadowOffset, CGSize(width: 0, height: -4))
        }
    }

    func testAddedAndRemovedSpacesKeepTheOtherCards() async throws {
        let controller = try await show(count: 3)
        let kept = try XCTUnwrap(card("s2", in: controller))
        spaces.send([makeSpace(3), spaces.value[2], spaces.value[1]])
        try await settle()
        XCTAssertEqual(ids(controller), ["s3", "s2", "s1"])
        XCTAssertTrue(card("s2", in: controller) === kept)
        XCTAssertNil(card("s0", in: controller))
        XCTAssertNotNil(card("s3", in: controller))
    }

    func testTheRowGrowsAndShrinksWithItsSpaces() async throws {
        let controller = try await show(count: 8)
        spaces.send(Array(spaces.value.prefix(6)))
        try await settle()
        XCTAssertEqual(controller.collectionView.frame.width, LibrarySpacesLayout.fittingWidth(cardCount: 6))
        spaces.send(spaces.value + [makeSpace(9)])
        try await settle()
        XCTAssertEqual(controller.collectionView.frame.width, LibrarySpacesLayout.fittingWidth(cardCount: 7))
        window.setContentSize(NSSize(width: 1000, height: 500))
        try await settle()
        XCTAssertEqual(controller.collectionView.frame.width, LibrarySpacesLayout.fittingWidth(cardCount: 7))
        let frame = try XCTUnwrap(card("s0", in: controller)).view.frame
        XCTAssertEqual(frame.minY, 40)
        XCTAssertEqual(frame.maxY, 460)
    }

    func testTheAddButtonOpensOneFormBeforeIt() async throws {
        let controller = try await show(count: 2)
        let add = try XCTUnwrap(controller.collectionView.item(at: 2) as? LibrarySpaceAddItem)
        add.action()
        add.action()
        try await settle()
        XCTAssertEqual(controller.rows.count, 4)
        XCTAssertNotNil((controller.collectionView.item(at: 2) as? LibrarySpaceCreationItem)?.content)
        XCTAssertFalse(add.isEnabled)
    }

    /// The browser window moves by its background.
    func testNothingInACardMovesTheWindow() async throws {
        let controller = try await show(count: 1)
        let card = try XCTUnwrap(card("s0", in: controller))
        try await waitUntil { card.lists != nil }
        for view in [controller.view, controller.collectionView, card.view, card.view.subviews[0], try XCTUnwrap(card.lists?.view)] {
            XCTAssertFalse(view.mouseDownCanMoveWindow, "\(type(of: view))")
        }
    }

    private func show(count: Int, width: CGFloat = 900, followsStore: Bool = false) async throws -> LibrarySpacesViewController {
        // The default Space is the first one, as the core keeps it; the others
        // are created after it, all of the Profile "p".
        for index in 0..<count {
            let key = "s\(index)"
            if index == 0 {
                try await core.editSpace(LocalStore.defaultSpaceId, name: key, colorHex: "#000000", iconName: "star")
                spaceIdsByKey[key] = LocalStore.defaultSpaceId
            } else {
                spaceIdsByKey[key] = try await core.addSpace(name: key, profileId: "p", colorHex: "#000000",
                                                             iconName: "star")
            }
            for bookmark in 0..<3 {
                try await core.addBookmark(url: "https://b\(bookmark).example", title: "Bookmark", profileId: "p",
                                           spaceId: sid(key))
            }
        }
        try await settle()
        spaces.send((0..<count).map { makeSpace($0) })
        manager = SpaceManager(observeAccountChanges: false)
        manager.bind(to: store.account)
        try await settle()
        try await CoreBackedStore.waitUntilShown(spaceIdsByKey.values, by: manager)
        XCTAssertEqual(manager.spaces.map(\.spaceId), spaces.value.map(\.spaceId))
        let state = BrowserState(windowId: -401, localStore: store, profileId: "p", spaceId: sid("s0"))
        let live = LibrarySpacesViewController.Source.live(manager)
        let controller = LibrarySpacesViewController(
            browserState: state, manager: manager,
            source: .init(spaces: followsStore ? live.spaces : { [spaces] in spaces.value }, store: { [store] in store },
                          changes: followsStore ? live.changes : spaces.map { _ in }.eraseToAnyPublisher()))
        window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: 600),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(NSSize(width: width, height: 600))
        window.orderFrontRegardless()
        window.layoutIfNeeded()
        return controller
    }

    private func makeSpace(_ index: Int, name: String = "Space", profileID: String = "p") -> Space {
        Space(spaceId: sid("s\(index)"), profileId: profileID, name: name, colorHex: "#123456", iconName: "star",
              sortOrder: index, storeIdentifier: store.identifier)
    }

    /// The ID that the core gave the Space of `key`; a key that was not
    /// seeded stands for itself (a Space that only the test's list names).
    private func sid(_ key: String) -> String { spaceIdsByKey[key] ?? key }

    /// The key of a Space's ID; an ID that no key names stands for itself.
    private func key(of spaceId: String) -> String {
        spaceIdsByKey.first { $0.value == spaceId }?.key ?? spaceId
    }

    /// The store's order of the Spaces, by key: the core's strip.
    private func savedOrder() -> [String] { core.spaceIds.map(key(of:)) }

    private func mouse(_ type: NSEvent.EventType, x: CGFloat) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 0), modifierFlags: [], timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                         clickCount: 1, pressure: 1))
    }

    /// Moves the pointer that far from where the drag began, and keeps the button down.
    private func drag(_ card: LibrarySpaceCard, by delta: CGFloat) throws {
        if !card.handle.isDragging { card.handle.mouseDown(with: try mouse(.leftMouseDown, x: 0)) }
        card.handle.mouseDragged(with: try mouse(.leftMouseDragged, x: delta))
    }

    private func descendants<T: NSView>(of view: NSView, _ type: T.Type) -> [T] {
        view.subviews.flatMap { [$0 as? T].compactMap { $0 } + descendants(of: $0, type) }
    }

    private func ids(_ controller: LibrarySpacesViewController) -> [String] {
        controller.rows.compactMap(\.spaceID).map(key(of:))
    }

    private func card(_ key: String, in controller: LibrarySpacesViewController) -> LibrarySpaceCard? {
        controller.cards.first { $0.key.spaceID == sid(key) }?.value
    }

    private func outline(of card: LibrarySpaceCard) throws -> NSOutlineView {
        func find(_ view: NSView) -> NSOutlineView? {
            view as? NSOutlineView ?? view.subviews.lazy.compactMap(find).first
        }
        return try XCTUnwrap(find(card.view))
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(350)) }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(condition())
    }
}
