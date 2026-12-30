// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import XCTest
@testable import Phi

@MainActor
private extension BrowserState {
    func commands(matching query: String) -> [OmniboxCommand] {
        omniboxCommands(matching: query).compactMap { OmniboxCommand(rawValue: $0.id) }
    }
}

private extension OmniBoxSuggestion {
    var command: OmniboxCommand? { commandID.flatMap(OmniboxCommand.init(rawValue:)) }
}

@MainActor
final class OmniBoxCommandModeTests: XCTestCase {
    private var directory: URL?
    private var store: LocalStore?
    private var window: NSWindow?

    override func tearDown() async throws {
        window?.close()
        window = nil
        try await store?.closeForAccountDirectoryRemoval()
        store = nil
        if let directory { try FileManager.default.removeItem(at: directory) }
        directory = nil
        try await super.tearDown()
    }

    private func makeModel(enableUnifiedOmnibox: Bool = true) throws -> (OmniBoxViewModel, BrowserState) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        let store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory)
        self.store = store
        let state = BrowserState(windowId: UUID().hashValue, localStore: store, profileId: "Default")
        let tab = Tab(guid: 1, url: "https://example.com/", isActive: true, index: 0)
        state.tabs = [tab]
        state.focusingTab = tab
        let model = OmniBoxViewModel(windowState: state, keywordSearchURLBuilder: { _, _ in nil },
                                     searchEngineSpaceShortcutProvider: { false },
                                     enableUnifiedOmnibox: enableUnifiedOmnibox)
        return (model, state)
    }

    private func makeEditor(_ model: OmniBoxViewModel, _ state: BrowserState) throws -> (OmniBoxViewController, NSTextView) {
        let controller = OmniBoxViewController(viewModel: model, state: state)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        self.window = window
        let input = try XCTUnwrap(controller.view.subviews.first?.subviews.flatMap(\.subviews)
            .compactMap { $0 as? OmniBoxTextField }.first)
        window.makeFirstResponder(input.textFiled)
        return (controller, try XCTUnwrap(input.textFiled.currentEditor() as? NSTextView))
    }

    private func pressTab(_ editor: NSTextView) {
        editor.doCommand(by: #selector(NSTextView.insertTab(_:)))
    }

    private func drainUpdates() {
        let drained = expectation(description: "Main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 1)
    }

    func testTabInEmptyInputListsOnlyCommandsUntilBackspace() throws {
        let (model, state) = try makeModel()
        let (_, editor) = try makeEditor(model, state)

        pressTab(editor)
        XCTAssertTrue(model.isCommandMode)
        XCTAssertEqual(model.state.suggestions.compactMap(\.command), state.commands(matching: ""))
        XCTAssertEqual(model.state.selectedIndex, 0)

        editor.insertText("dark", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(model.state.suggestions.map(\.command), [.switchToDarkMode])
        pressTab(editor)
        XCTAssertTrue(window?.firstResponder === editor, "Tab must not leave the field")
        XCTAssertEqual(editor.string, "dark")
        state.searchSuggestionChanged.send(([["type": "history-url", "contents": "dark", "line": 0]], "dark"))
        drainUpdates()
        XCTAssertEqual(model.state.suggestions.map(\.command), [.switchToDarkMode],
                       "Chromium results must not enter command mode")
        model.selectNextSuggestion()
        drainUpdates()
        XCTAssertEqual(editor.string, "dark", "Arrow keys must not replace the query")

        editor.selectAll(nil)
        editor.doCommand(by: #selector(NSTextView.deleteBackward(_:)))
        XCTAssertTrue(model.isCommandMode)
        XCTAssertGreaterThan(model.state.suggestions.count, 1)
        editor.doCommand(by: #selector(NSTextView.deleteBackward(_:)))
        XCTAssertFalse(model.isCommandMode)
        XCTAssertTrue(model.state.suggestions.isEmpty)
    }

    func testTabWithTextDoesNotEnterCommandMode() throws {
        let (model, state) = try makeModel()
        let (_, editor) = try makeEditor(model, state)
        editor.insertText("a", replacementRange: NSRange(location: 0, length: 0))
        pressTab(editor)
        XCTAssertFalse(model.isCommandMode)
    }

    func testCommandModeIsUnavailableWhilePickingAPage() throws {
        let (model, _) = try makeModel()
        model.submissionURLHandler = { _ in }
        XCTAssertFalse(model.enterCommandMode())
        model.submissionURLHandler = nil
        XCTAssertTrue(model.enterCommandMode())
    }

    func testPlaceholderMentionsTabOnlyWhereItEntersCommandMode() throws {
        let (model, state) = try makeModel()
        let (controller, editor) = try makeEditor(model, state)
        let field = try XCTUnwrap(editor.delegate as? NSTextField)
        let offered = "Search or enter URL, or Tab to command mode"
        drainUpdates()
        XCTAssertEqual(field.placeholderAttributedString?.string, offered)

        controller.setSubmissionURLHandler { _ in }
        XCTAssertEqual(field.placeholderAttributedString?.string, "Search or enter URL")
        controller.setSubmissionURLHandler(nil)
        XCTAssertEqual(field.placeholderAttributedString?.string, offered)

        pressTab(editor)
        drainUpdates()
        XCTAssertEqual(field.placeholderAttributedString?.string, "Search commands…")
    }

    func testCommandModeNeedsTheUnifiedOmnibox() throws {
        let (model, _) = try makeModel(enableUnifiedOmnibox: false)
        XCTAssertFalse(model.enterCommandMode())
    }

    func testMatchingRanksTitlesAboveKeywordsAndNeedsEveryTerm() throws {
        let (_, state) = try makeModel()
        XCTAssertEqual(state.commands(matching: "add"),
                       [.newSplitView, .addVerticalSplitView, .addLeftSplit, .addTopSplit, .manageExtensions])
        XCTAssertEqual(state.commands(matching: " theme  LIGHT "), [.switchToLightMode])
        XCTAssertEqual(state.commands(matching: "https://example.com"), [])
    }

    func testInitialsAndSubstringsMatchAfterTitleWordsAndKeywords() throws {
        let (_, state) = try makeModel()
        XCTAssertEqual(state.commands(matching: "os"), [.openSettings])
        XCTAssertEqual(state.commands(matching: "OL"), [.openLibrary])
        XCTAssertEqual(state.commands(matching: "ade"), [.toggleReaderView])
        XCTAssertEqual(state.commands(matching: "ea"), [], "Two letters are too few for a substring")
        XCTAssertEqual(state.commands(matching: "o s").first, .openSettings)
        let page = state.commands(matching: "pa")
        XCTAssertEqual(page.first, .sharePage, "A title word comes before initials and keywords")
    }

    func testMostUsedCommandsComeFirstWithinAKindOfMatch() throws {
        let (_, state) = try makeModel()
        let unused = state.commands(matching: "")
        let used: [OmniboxCommand] = [.manageExtensions, .openSettings, .openDownloads]
        for (command, count) in zip(used, [3, 2, 1]) {
            for _ in 0..<count { state.omniboxLearningStore.recordCommandUse(command.rawValue) }
        }
        XCTAssertEqual(state.commands(matching: ""), used + unused.filter { !used.contains($0) },
                       "Unused commands keep their order")
        XCTAssertEqual(Array(state.commands(matching: "open").prefix(3)),
                       [.openSettings, .openDownloads, .openLibrary])
        XCTAssertEqual(state.commands(matching: "add").last, .manageExtensions,
                       "A title match comes before a more used keyword match")
    }

    func testManualSelectionFollowsItsRowWhenCommandsArrive() throws {
        let (model, state) = try makeModel(enableUnifiedOmnibox: false)
        func row(_ key: String, kind: String = "navigation", line: Int) -> [String: Any] {
            ["type": kind == "command" ? "phi-command" : "search-suggest", "contents": key, "line": line,
             "allowedToBeDefaultMatch": line == 0,
             "phiV2": ["presentationID": "p", "request": UInt64(1), "revision": UInt64(1),
                       "resultId": key, "kind": kind, "rowKey": key]]
        }
        func publish(_ rows: [[String: Any]]) {
            state.searchSuggestionChanged.send((rows, "clear"))
            drainUpdates()
        }
        model.updateInputText("clear")
        publish([row("search", line: 0), row("suggestion", line: 1)])
        model.selectNextSuggestion()
        XCTAssertEqual(model.state.selectedSuggestion?.v2RowKey, "suggestion")

        publish([row("search", line: 0), row("clearAllTabs", kind: "command", line: 1), row("suggestion", line: 2)])
        XCTAssertEqual(model.state.selectedSuggestion?.v2RowKey, "suggestion",
                       "A later pass must not move the selection onto a command")

        publish([row("search", line: 0), row("suggestion", line: 1)])
        XCTAssertEqual(model.state.selectedSuggestion?.v2RowKey, "suggestion",
                       "A shorter list must not drop the selection to the default row")

        publish([row("search", line: 0), row("clearAllTabs", kind: "command", line: 1)])
        XCTAssertEqual(model.state.selectedIndex, 0, "The chosen row is gone and a command took its place")
    }

    func testNormalSearchOffersTheSameCommands() throws {
        let (_, state) = try makeModel()
        let searched = state.omniboxCommandCatalog().entities.map(\.commandID)
        XCTAssertTrue(searched.contains(OmniboxCommand.openSettings.rawValue))
        XCTAssertEqual(searched, state.commands(matching: "").map(\.rawValue))
    }

    func testCloseTabClosesThePeekOrReaderInFrontFirst() throws {
        let (_, state) = try makeModel()
        let peek = Tab(guid: 7, url: "https://example.com/peek", isActive: false, index: 1)
        let reader = Tab(guid: 8, url: "https://example.com/reader", isActive: false, index: 2)
        state.peekState.present(peek, openerTabId: 1)
        state.readerOverlayState.present(reader, originTabId: peek.guid)

        XCTAssertTrue(state.scheduleOmniboxCommand(OmniboxCommand.closeTab.rawValue))
        drainMainQueue()
        XCTAssertNil(state.readerOverlayState.reader(forOrigin: peek.guid))
        XCTAssertTrue(state.peekState.peek(forOpener: 1) === peek)

        XCTAssertTrue(state.scheduleOmniboxCommand(OmniboxCommand.closeTab.rawValue))
        drainMainQueue()
        XCTAssertNil(state.peekState.peek(forOpener: 1))
        XCTAssertEqual(state.tabs.map(\.guid), [1])
    }

    private func drainMainQueue() {
        for _ in 0..<3 {
            let drained = expectation(description: "Main queue drained")
            DispatchQueue.main.async { drained.fulfill() }
            wait(for: [drained], timeout: 2)
        }
    }

    func testOnlyCommandsThatChangeManyTabsMustBePicked() {
        XCTAssertEqual(OmniboxCommand.allCases.filter { !$0.canBeOmniboxDefault },
                       [.closeWindow, .organizeTabs, .clearAllTabs])
    }

    func testUnifiedSearchKeepsOneTrailingSpace() {
        XCTAssertEqual(OmniBoxViewModel.searchText(for: "open", unified: true), "open")
        XCTAssertEqual(OmniBoxViewModel.searchText(for: "  open new  \n", unified: true), "open new ")
        XCTAssertEqual(OmniBoxViewModel.searchText(for: "   ", unified: true), "")
        XCTAssertEqual(OmniBoxViewModel.searchText(for: " open ", unified: false), "open")
    }

    func testPageCommandsNeedAWebPage() throws {
        let (_, state) = try makeModel()
        let pageCommands: Set<OmniboxCommand> = [.copyURL, .sharePage, .toggleReaderView, .reloadPage, .forceReloadPage]
        XCTAssertEqual(state.commands(matching: "").first, .copyURL)
        XCTAssertTrue(pageCommands.isSubset(of: state.commands(matching: "")))

        let newTab = Tab(guid: 2, url: "chrome://newtab/", isActive: true, index: 1)
        state.tabs.append(newTab)
        state.focusingTab = newTab
        XCTAssertTrue(pageCommands.isDisjoint(with: state.commands(matching: "")))
        XCTAssertTrue(state.canPerformOmniboxCommand(.closeTab), "A new tab page can still be closed")
    }

    func testTabSwitchingNeedsAnotherTabToSwitchTo() throws {
        let (_, state) = try makeModel()
        state.updateNormalTabs()
        XCTAssertFalse(state.canPerformOmniboxCommand(.nextTab))
        state.tabs.append(Tab(guid: 2, url: "https://example.org/", isActive: false, index: 1))
        state.updateNormalTabs()
        XCTAssertTrue(state.canPerformOmniboxCommand(.nextTab))
        XCTAssertTrue(state.canPerformOmniboxCommand(.previousTab))
        XCTAssertFalse(state.canPerformOmniboxCommand(.nextSpace), "This window shows no other Space")

        state.focusingTab = nil
        XCTAssertFalse(state.canPerformOmniboxCommand(.nextTab))
        XCTAssertFalse(state.canPerformOmniboxCommand(.closeTab))
    }

    func testEveryCommandHasASymbolAndAUniqueTitle() {
        for command in OmniboxCommand.allCases {
            XCTAssertNotNil(NSImage(systemSymbolName: command.symbolName, accessibilityDescription: nil), command.symbolName)
        }
        XCTAssertEqual(Set(OmniboxCommand.allCases.map(\.title)).count, OmniboxCommand.allCases.count)
    }

    func testEnterWithoutAMatchKeepsTheOmniboxOpen() throws {
        let (model, _) = try makeModel()
        XCTAssertTrue(model.enterCommandMode())
        model.updateInputText("example.com")
        XCTAssertTrue(model.state.suggestions.isEmpty)
        model.handleEnterPressed()
        XCTAssertTrue(model.isCommandMode)
        XCTAssertEqual(model.state.inputText, "example.com")
    }

    func testReopeningForTheCurrentPageLeavesCommandMode() throws {
        let (model, state) = try makeModel()
        XCTAssertTrue(model.enterCommandMode())
        model.updateStatus(with: state.focusingTab, suppressAutomaticSearch: true)
        XCTAssertFalse(model.isCommandMode)
        XCTAssertEqual(model.state.inputText, "https://example.com/")
        XCTAssertTrue(model.state.suggestions.isEmpty)
    }

    func testEnteringCommandModeBouncesTheBoxAroundItsCenter() throws {
        let (model, state) = try makeModel()
        let (controller, editor) = try makeEditor(model, state)
        controller.prefersReducedMotion = { false }
        let layer = try XCTUnwrap(controller.view.layer)
        let key = OmniBoxViewController.modeChangeBounceKey
        drainUpdates()
        XCTAssertNil(layer.animation(forKey: key))

        pressTab(editor)
        XCTAssertNotNil(layer.animation(forKey: key))
        drainUpdates()
        // The host resizes the box for the command list once the bounce is running.
        window?.setContentSize(NSSize(width: 680, height: 240))
        controller.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(controller.view.bounds.size, NSSize(width: 680, height: 240))

        let bounce = try XCTUnwrap(layer.animation(forKey: key) as? CASpringAnimation)
        let target = CATransform3DGetAffineTransform(try XCTUnwrap(bounce.toValue as? NSValue).caTransform3DValue)
        let center = CGPoint(x: (0.5 - layer.anchorPoint.x) * 680, y: (0.5 - layer.anchorPoint.y) * 240)
        let moved = center.applying(target)
        XCTAssertEqual(moved.x, center.x, accuracy: 0.001)
        XCTAssertEqual(moved.y, center.y, accuracy: 0.001)
        XCTAssertEqual(target.a, 0.95, accuracy: 0.0001)
        XCTAssertEqual(bounce.stiffness, 80.57, accuracy: 0.01)
        XCTAssertEqual(bounce.damping, 16.16, accuracy: 0.01)
        XCTAssertEqual(bounce.duration, 0.1)
        XCTAssertTrue(bounce.autoreverses)
    }

    func testOnlyKeysThatChangeTheModeBounceTheBox() throws {
        let (model, state) = try makeModel()
        let (controller, editor) = try makeEditor(model, state)
        controller.prefersReducedMotion = { false }
        let layer = try XCTUnwrap(controller.view.layer)
        let key = OmniBoxViewController.modeChangeBounceKey

        pressTab(editor)
        layer.removeAnimation(forKey: key)
        pressTab(editor)
        XCTAssertNil(layer.animation(forKey: key), "Tab inside command mode changes nothing")

        editor.doCommand(by: #selector(NSTextView.deleteBackward(_:)))
        XCTAssertFalse(model.isCommandMode)
        XCTAssertNotNil(layer.animation(forKey: key))

        pressTab(editor)
        layer.removeAnimation(forKey: key)
        controller.reset()
        drainUpdates()
        XCTAssertFalse(model.isCommandMode)
        XCTAssertNil(layer.animation(forKey: key), "Closing drops the mode without a bounce")
    }

    func testEscapeLeavesCommandModeForTheEmptyOmnibox() throws {
        let (model, state) = try makeModel()
        let (controller, editor) = try makeEditor(model, state)
        controller.prefersReducedMotion = { false }
        let layer = try XCTUnwrap(controller.view.layer)
        let key = OmniBoxViewController.modeChangeBounceKey
        XCTAssertFalse(controller.fieldTakesEscape)

        pressTab(editor)
        editor.insertText("dark", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(model.state.suggestions.map(\.command), [.switchToDarkMode])
        XCTAssertTrue(controller.fieldTakesEscape)
        layer.removeAnimation(forKey: key)

        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertFalse(model.isCommandMode)
        XCTAssertEqual(model.state.inputText, "")
        XCTAssertEqual(editor.string, "")
        XCTAssertTrue(model.state.suggestions.isEmpty)
        XCTAssertNotNil(layer.animation(forKey: key))
        XCTAssertFalse(controller.fieldTakesEscape, "The next Escape closes the Omnibox")
    }

    private func badgeAndGlow(in controller: OmniBoxViewController) throws -> (NSView, OmniBoxBadgeGlowView) {
        let row = try XCTUnwrap(controller.view.subviews.first?.subviews.first)
        let glow = try XCTUnwrap(row.subviews.compactMap { $0 as? OmniBoxBadgeGlowView }.first)
        let badge = try XCTUnwrap(row.subviews.first { view in
            view.subviews.contains { ($0 as? NSTextField)?.stringValue == "Commands" }
        })
        return (badge, glow)
    }

    func testEnteringCommandModeSpreadsAGlowFromTheBadgeInItsColor() throws {
        let (model, state) = try makeModel()
        let (controller, editor) = try makeEditor(model, state)
        controller.prefersReducedMotion = { false }
        let key = OmniBoxBadgeGlowView.animationKey
        drainUpdates()

        pressTab(editor)
        drainUpdates()
        let (badge, glow) = try badgeAndGlow(in: controller)
        let layer = try XCTUnwrap(glow.layer)
        XCTAssertFalse(badge.isHidden)
        XCTAssertEqual(glow.frame, badge.frame)
        XCTAssertEqual(try XCTUnwrap(layer.shadowPath).boundingBoxOfPath.size.width, badge.bounds.width, accuracy: 0.01)
        XCTAssertEqual(layer.shadowOpacity, 0, "A finished glow leaves nothing behind")

        let badgeColor = try XCTUnwrap(badge.layer?.backgroundColor.flatMap { NSColor(cgColor: $0) }?.usingColorSpace(.sRGB))
        let glowColor = try XCTUnwrap(layer.shadowColor.flatMap { NSColor(cgColor: $0) }?.usingColorSpace(.sRGB))
        XCTAssertEqual(glowColor.redComponent, badgeColor.redComponent, accuracy: 0.01)
        XCTAssertEqual(glowColor.greenComponent, badgeColor.greenComponent, accuracy: 0.01)
        XCTAssertEqual(glowColor.blueComponent, badgeColor.blueComponent, accuracy: 0.01)

        let parts = try XCTUnwrap((layer.animation(forKey: key) as? CAAnimationGroup)?.animations)
        let spread = try XCTUnwrap(parts.compactMap { $0 as? CABasicAnimation }.first { $0.keyPath == "shadowRadius" })
        let restRadius = try XCTUnwrap(badge.layer?.shadowRadius)
        XCTAssertEqual(spread.fromValue as? CGFloat, restRadius)
        XCTAssertGreaterThan(try XCTUnwrap(spread.toValue as? CGFloat), restRadius)
        let fade = try XCTUnwrap(parts.compactMap { $0 as? CAKeyframeAnimation }.first { $0.keyPath == "shadowOpacity" })
        XCTAssertEqual((fade.values as? [NSNumber])?.map(\.doubleValue).last, 0)

        layer.removeAnimation(forKey: key)
        editor.doCommand(by: #selector(NSTextView.deleteBackward(_:)))
        drainUpdates()
        XCTAssertTrue(badge.isHidden)
        XCTAssertNil(layer.animation(forKey: key), "Leaving the mode spreads nothing")
    }

    func testReduceMotionSkipsTheModeAnimations() throws {
        let (model, state) = try makeModel()
        let (controller, editor) = try makeEditor(model, state)
        controller.prefersReducedMotion = { true }
        pressTab(editor)
        drainUpdates()
        XCTAssertTrue(model.isCommandMode)
        XCTAssertNil(controller.view.layer?.animation(forKey: OmniBoxViewController.modeChangeBounceKey))
        XCTAssertNil(try badgeAndGlow(in: controller).1.layer?.animation(forKey: OmniBoxBadgeGlowView.animationKey))
    }
}
