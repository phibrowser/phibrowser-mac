// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import XCTest
@testable import Phi

/// An empty unified Omnibox asks Chromium for the most visited sites.
@MainActor
final class OmniBoxZeroStateTests: XCTestCase {
    @MainActor
    private final class FakeSession {
        struct Call {
            let operation: String
            let payload: [String: Any]
            let reply: @MainActor ([String: Any]) -> Void
        }
        private(set) var calls: [Call] = []

        func send(_ operation: String, _ payload: [String: Any],
                  _ reply: @escaping @MainActor ([String: Any]) -> Void) {
            calls.append(Call(operation: operation, payload: payload, reply: reply))
            if operation == "stop" || operation == "end" { reply([:]) }
        }

        func last(_ operation: String) -> Call? { calls.last { $0.operation == operation } }
        func texts() -> [String] {
            calls.filter { $0.operation == "start" }.compactMap { $0.payload["text"] as? String }
        }

        func connect() {
            last("begin")?.reply(["session": "session-1", "capabilities": Self.capabilities])
        }

        /// The session closes after a minute without a request.
        func expireIdle() {
            last("invalidation")?.reply(["reason": "idle_expired"])
        }

        /// Answers the latest `start` with site rows, none of them the default.
        func answer(sites: [String]) {
            guard let start = last("start"), let request = start.payload["request"] else { return }
            let rows: [[String: Any]] = sites.enumerated().map { line, host in
                ["resultId": host, "rowKey": host, "kind": "navigation", "action": "navigate",
                 "allowedIntents": ["auto", "currentTab", "newForegroundTab"],
                 "match": ["type": "history-url", "line": line, "contents": host, "description": host.capitalized,
                           "destinationUrl": "https://\(host)/", "fillIntoEdit": host,
                           "swapContentsAndDescription": true, "deletable": true,
                           "allowedToBeDefaultMatch": false, "hasTabMatch": false,
                           "inlineAutocompletion": ""]]
            }
            start.reply(["status": "snapshot", "snapshot": [
                "session": "session-1", "request": request, "revision": 1, "results": rows,
                "defaultResultId": NSNull(), "defaultState": "unavailable", "done": true,
                "providerStatus": ["bookmark": "complete", "pin": "complete", "command": "complete"],
                "capabilities": Self.capabilities]])
        }

        private static let capabilities: [String: Any] = [
            "protocolVersion": 2, "identitySelection": true, "finalActionIdentity": true,
            "defaultState": true, "documentBinding": false, "sessionInvalidation": true,
            "nativeQuery": true, "nativeExecute": true, "targetEligibility": true, "command": true,
            "supportedKinds": ["navigation", "bookmark", "pin", "command"],
            "supportedIntents": ["auto", "currentTab", "newForegroundTab", "newBackgroundTab",
                                 "switchToTab", "openEntity", "runCommand"]]
    }

    private var directory: URL?
    private var store: LocalStore?

    override func tearDown() async throws {
        try await store?.closeForAccountDirectoryRemoval()
        store = nil
        if let directory { try FileManager.default.removeItem(at: directory) }
        directory = nil
        try await super.tearDown()
    }

    private func makeModel(_ session: FakeSession, enableUnifiedOmnibox: Bool = true, isIncognito: Bool = false,
                           now: @escaping () -> Date = Date.init) throws -> OmniBoxViewModel {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        let store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory)
        self.store = store
        let state = BrowserState(windowId: UUID().hashValue, localStore: store, profileId: "Default",
                                 isIncognito: isIncognito)
        return OmniBoxViewModel(windowState: state, keywordSearchURLBuilder: { _, _ in nil },
                                searchEngineSpaceShortcutProvider: { false },
                                enableUnifiedOmnibox: enableUnifiedOmnibox,
                                unifiedOmniboxTransport: session.send, unifiedOmniboxNow: now)
    }

    func testOpeningEmptyListsMostVisitedSitesWithoutSelection() throws {
        let session = FakeSession()
        let model = try makeModel(session)

        model.beginV2Presentation()
        session.connect()

        XCTAssertEqual(session.texts(), [""])
        session.answer(sites: ["github.com", "linear.app"])
        XCTAssertEqual(model.state.suggestions.map(\.url), ["https://github.com/", "https://linear.app/"])
        XCTAssertEqual(model.state.selectedIndex, -1)
        XCTAssertNil(model.state.selectedSuggestion)
    }

    func testClearingTheInputListsThemAgain() throws {
        let session = FakeSession()
        let model = try makeModel(session)
        model.beginV2Presentation()
        session.connect()
        session.answer(sites: ["github.com"])

        model.updateInputText("git")
        XCTAssertEqual(session.texts(), ["", "git"])
        model.updateInputText("")

        XCTAssertEqual(session.texts(), ["", "git", ""])
        XCTAssertTrue(model.state.suggestions.isEmpty, "Rows of the typed text go at once")
        session.answer(sites: ["github.com"])
        XCTAssertEqual(model.state.suggestions.count, 1)
    }

    func testLeavingCommandModeListsThemAgain() throws {
        let session = FakeSession()
        let model = try makeModel(session)
        model.beginV2Presentation()
        session.connect()
        session.answer(sites: ["github.com"])

        XCTAssertTrue(model.enterCommandMode())
        XCTAssertTrue(model.state.suggestions.allSatisfy { $0.commandID != nil })
        XCTAssertTrue(model.exitCommandModeIfEmpty())

        XCTAssertEqual(session.texts(), ["", ""])
        session.answer(sites: ["github.com"])
        XCTAssertEqual(model.state.suggestions.map(\.url), ["https://github.com/"])
    }

    func testIdleOmniboxKeepsItsSites() throws {
        let session = FakeSession()
        let model = try makeModel(session)
        model.beginV2Presentation()
        session.connect()
        session.answer(sites: ["github.com"])

        for round in 0..<5 {
            session.expireIdle()
            session.connect()
            session.answer(sites: [round == 4 ? "linear.app" : "github.com"])
        }

        XCTAssertEqual(session.texts().count, 6)
        XCTAssertEqual(model.state.suggestions.map(\.url), ["https://linear.app/"],
                       "Every expiry lists the sites again, past the session restarts")
    }

    func testDeletingARowChromiumNoLongerRetainsAsksAgainFirst() throws {
        let session = FakeSession()
        var now = Date()
        let model = try makeModel(session, now: { now })
        model.beginV2Presentation()
        session.connect()
        session.answer(sites: ["github.com", "linear.app"])

        now += 40
        model.deleteSuggestion(at: 1)
        XCTAssertNil(session.last("delete"))
        XCTAssertEqual(session.texts(), ["", ""])

        session.answer(sites: ["github.com", "linear.app"])
        XCTAssertEqual(session.last("delete")?.payload["resultId"] as? String, "linear.app")
    }

    func testDeletingARowThatIsGoneDeletesNothing() throws {
        let session = FakeSession()
        var now = Date()
        let model = try makeModel(session, now: { now })
        model.beginV2Presentation()
        session.connect()
        session.answer(sites: ["github.com", "linear.app"])

        now += 40
        model.deleteSuggestion(at: 1)
        session.answer(sites: ["github.com", "example.com"])

        XCTAssertNil(session.last("delete"), "Another site took the row's place")
    }

    func testTabLeavesAChosenSiteAlone() throws {
        let session = FakeSession()
        let model = try makeModel(session)
        model.beginV2Presentation()
        session.connect()
        session.answer(sites: ["github.com"])

        model.selectNextSuggestion()

        XCTAssertEqual(model.state.selectedIndex, 0)
        XCTAssertFalse(model.enterCommandMode(), "The field shows the chosen site: it is not empty")
        XCTAssertFalse(model.isCommandMode)
    }

    func testIncognitoWindowNeitherAsksNorWaits() throws {
        let session = FakeSession()
        let model = try makeModel(session, isIncognito: true)

        model.beginV2Presentation()
        session.connect()

        XCTAssertFalse(model.awaitsOpeningRows)
        XCTAssertTrue(session.texts().isEmpty)
    }

    func testPagePickedForAnotherWindowListsNothing() throws {
        let session = FakeSession()
        let model = try makeModel(session)
        model.submissionURLHandler = { _ in }

        model.beginV2Presentation()
        session.connect()

        XCTAssertTrue(session.texts().isEmpty)
    }

    func testLegacyOmniboxListsNothing() throws {
        let session = FakeSession()
        let model = try makeModel(session, enableUnifiedOmnibox: false)

        model.beginV2Presentation()

        XCTAssertTrue(session.calls.isEmpty)
        XCTAssertTrue(model.state.suggestions.isEmpty)
        XCTAssertFalse(model.awaitsOpeningRows)
    }

    func testOpeningEmptyWaitsForItsFirstRows() throws {
        let session = FakeSession()
        let model = try makeModel(session)

        model.beginV2Presentation()
        session.connect()
        XCTAssertTrue(model.awaitsOpeningRows)

        session.answer(sites: ["github.com"])
        XCTAssertFalse(model.awaitsOpeningRows)
    }

    func testOpeningWithNoSitesStopsWaiting() throws {
        let session = FakeSession()
        let model = try makeModel(session)
        model.beginV2Presentation()
        session.connect()

        session.answer(sites: [])

        XCTAssertFalse(model.awaitsOpeningRows)
    }

    func testSlowRowsDoNotKeepThePanelWaiting() async throws {
        let session = FakeSession()
        let model = try makeModel(session)
        model.beginV2Presentation()
        session.connect()

        try await Task.sleep(nanoseconds: 400_000_000)

        XCTAssertFalse(model.awaitsOpeningRows)
    }

    func testTypingStopsTheWait() throws {
        let session = FakeSession()
        let model = try makeModel(session)
        model.beginV2Presentation()
        session.connect()

        model.updateInputText("git")

        XCTAssertFalse(model.awaitsOpeningRows)
    }

    func testClosingStopsTheWait() throws {
        let session = FakeSession()
        let model = try makeModel(session)
        model.beginV2Presentation()

        model.endV2Presentation()

        XCTAssertFalse(model.awaitsOpeningRows)
    }

    func testClearingTheInputLaterDoesNotWait() throws {
        let session = FakeSession()
        let model = try makeModel(session)
        model.beginV2Presentation()
        session.connect()
        session.answer(sites: ["github.com"])

        model.updateInputText("git")
        model.updateInputText("")

        XCTAssertFalse(model.awaitsOpeningRows, "Only the opening holds the panel back")
    }
}
