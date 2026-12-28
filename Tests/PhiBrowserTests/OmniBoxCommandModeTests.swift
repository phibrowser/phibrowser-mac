// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import XCTest
@testable import Phi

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
        XCTAssertEqual(model.state.suggestions.compactMap(\.command), state.omniboxCommands(matching: ""))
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
        XCTAssertEqual(state.omniboxCommands(matching: "add"),
                       [.newSplitView, .addVerticalSplitView, .addLeftSplit, .addTopSplit, .manageExtensions])
        XCTAssertEqual(state.omniboxCommands(matching: " theme  LIGHT "), [.switchToLightMode])
        XCTAssertEqual(state.omniboxCommands(matching: "https://example.com"), [])
    }

    func testInitialsAndSubstringsMatchAfterTitleWordsAndKeywords() throws {
        let (_, state) = try makeModel()
        XCTAssertEqual(state.omniboxCommands(matching: "os"), [.openSettings])
        XCTAssertEqual(state.omniboxCommands(matching: "OL"), [.openLibrary])
        XCTAssertEqual(state.omniboxCommands(matching: "ade"), [.toggleReaderView])
        XCTAssertEqual(state.omniboxCommands(matching: "ea"), [], "Two letters are too few for a substring")
        XCTAssertEqual(state.omniboxCommands(matching: "o s").first, .openSettings)
        let page = state.omniboxCommands(matching: "pa")
        XCTAssertEqual(page.first, .sharePage, "A title word comes before initials and keywords")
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

        publish([row("search", line: 0), row("clearAllTabs", kind: "command", line: 1)])
        XCTAssertEqual(model.state.selectedIndex, 0, "The chosen row is gone and a command took its place")
    }

    func testNormalSearchOffersTheSameCommands() throws {
        let (_, state) = try makeModel()
        let searched = state.omniboxCommandCatalog().entities.map(\.commandID)
        XCTAssertTrue(searched.contains(OmniboxCommand.openSettings.rawValue))
        XCTAssertEqual(searched, state.omniboxCommands(matching: "").map(\.rawValue))
    }

    func testOnlyCommandsThatChangeManyTabsMustBePicked() {
        XCTAssertEqual(OmniboxCommand.allCases.filter { !$0.canBeOmniboxDefault }, [.organizeTabs, .clearAllTabs])
    }

    func testUnifiedSearchKeepsOneTrailingSpace() {
        XCTAssertEqual(OmniBoxViewModel.searchText(for: "open", unified: true), "open")
        XCTAssertEqual(OmniBoxViewModel.searchText(for: "  open new  \n", unified: true), "open new ")
        XCTAssertEqual(OmniBoxViewModel.searchText(for: "   ", unified: true), "")
        XCTAssertEqual(OmniBoxViewModel.searchText(for: " open ", unified: false), "open")
    }

    func testPageCommandsNeedAWebPage() throws {
        let (_, state) = try makeModel()
        let pageCommands: Set<OmniboxCommand> = [.copyURL, .sharePage, .toggleReaderView]
        XCTAssertEqual(state.omniboxCommands(matching: "").first, .copyURL)
        XCTAssertTrue(pageCommands.isSubset(of: state.omniboxCommands(matching: "")))

        let newTab = Tab(guid: 2, url: "chrome://newtab/", isActive: true, index: 1)
        state.tabs.append(newTab)
        state.focusingTab = newTab
        XCTAssertTrue(pageCommands.isDisjoint(with: state.omniboxCommands(matching: "")))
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
}
