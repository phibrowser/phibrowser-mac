// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import XCTest
@testable import Phi

@MainActor
final class TabRenameTests: XCTestCase {
    func testRenameShowsNameAndKeepsItInChromium() {
        let wrapper = makeWrapper(title: "Inbox (3)")
        let tab = makeTab(wrapper)

        tab.rename(to: "Mail")

        XCTAssertEqual(tab.title, "Mail")
        XCTAssertEqual(wrapper.updatedCustomTitles, ["Mail"])
    }

    func testPageTitlesDoNotReplaceTheName() {
        let wrapper = makeWrapper(title: "Inbox (3)")
        let tab = makeTab(wrapper)
        tab.rename(to: "Mail")

        wrapper.title = "Inbox (4)"
        tab.takePageTitle("Inbox (5)", sentAt: .max)

        XCTAssertEqual(tab.title, "Mail")
    }

    func testEmptyNameGoesBackToThePageTitle() {
        let wrapper = makeWrapper(title: "Inbox (3)")
        let tab = makeTab(wrapper)
        tab.rename(to: "Mail")

        tab.rename(to: "")

        XCTAssertNil(tab.storedTitle)
        XCTAssertEqual(tab.title, "Inbox (3)")
        XCTAssertEqual(wrapper.updatedCustomTitles, ["Mail", ""])
        wrapper.title = "Inbox (4)"
        XCTAssertEqual(tab.title, "Inbox (4)")
    }

    func testNewWebContentsGetsTheName() {
        let tab = makeTab(makeWrapper(title: "Inbox"))
        tab.rename(to: "Mail")
        let replacement = makeWrapper(title: "Inbox")

        tab.setWebContentsWrapper(wrapper: replacement)

        XCTAssertEqual(replacement.updatedCustomTitles, ["Mail"])
    }

    private func makeWrapper(title: String) -> PageColorTestWebContentWrapper {
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://mail.example")
        wrapper.title = title
        return wrapper
    }

    private func makeTab(_ wrapper: PageColorTestWebContentWrapper) -> Tab {
        Tab(url: wrapper.urlString, isActive: true, index: 0, webContentView: wrapper)
    }
}
