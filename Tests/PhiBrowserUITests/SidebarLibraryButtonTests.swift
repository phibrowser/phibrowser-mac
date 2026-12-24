// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import XCTest

final class SidebarLibraryButtonTests: XCTestCase {
    @MainActor
    private func libraryApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += [
            "-uitest", "1", "-skip-onboarding", "-layoutMode", "balanced",
            "-spacesFeatureEnabled", "NO", "-sidebarPosition", "left",
            "-sidebarHeaderWidth", "260", "-sidebarCollapsed", "NO",
            "-sidebarBottomBarShowsProfile", "YES", "-sidebarBottomBarShowsLibrary", "YES",
            "-sidebarBottomBarOrder", "profile,downloads,memory,cardEntry,spacer,feedback,chat",
            "-oneTimePopoverShown.sidebarBottomBarArrange", "YES",
            "--user-data-dir=\(NSTemporaryDirectory())PhiLibraryUITest-\(UUID().uuidString)",
        ]
        return app
    }

    @MainActor
    func testMediaSourcesAreReachableNextToSearchWithNoSourcesSelected() {
        continueAfterFailure = false
        let app = libraryApp()
        app.launchArguments += ["-library.media.sources", "()", "-AppleLanguages", "(en)"]
        app.launch()
        defer { app.terminate() }
        let library = app.buttons["sidebar.libraryButton"].firstMatch
        XCTAssertTrue(library.waitForExistence(timeout: 120))
        app.activate()
        library.click()
        let media = app.buttons["Media"].firstMatch
        XCTAssertTrue(media.waitForExistence(timeout: 5))
        media.click()
        let sources = app.descendants(matching: .any).matching(identifier: "library.media.sources").firstMatch
        XCTAssertTrue(sources.waitForExistence(timeout: 5))
        let search = app.searchFields["Search Media"].firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(sources.frame.minX, search.frame.maxX)
        XCTAssertEqual(sources.frame.midY, search.frame.midY, accuracy: 3)
        sources.click()
        for title in ["Phi Captures", "System Screenshots", "Downloads", "Desktop", "Documents"] {
            XCTAssertTrue(app.menuItems[title].firstMatch.waitForExistence(timeout: 3), title)
        }
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor
    func testLibraryOpensFromTheButtonNextToProfile() {
        continueAfterFailure = false
        let app = libraryApp()
        app.launch()
        defer { app.terminate() }
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 120))
        app.activate()
        window.assertBrowserWindowIsPastNamePrompt()

        let profile = window.buttons["profile.menuButton"]
        let library = window.buttons["sidebar.libraryButton"]
        XCTAssertTrue(profile.waitForExistence(timeout: 15))
        XCTAssertTrue(library.waitForExistence(timeout: 5))
        XCTAssertEqual(library.frame.minX, profile.frame.maxX + 4, accuracy: 1)
        XCTAssertEqual(library.frame.midY, profile.frame.midY, accuracy: 1)
        XCTAssertEqual(library.frame.size, CGSize(width: 24, height: 24))
        XCTAssertTrue(library.isHittable)

        library.hover()
        let footer = window.descendants(matching: .any).matching(identifier: "sidebar.footer").firstMatch
        let attachment = XCTAttachment(screenshot: footer.screenshot())
        attachment.name = "Library next to Profile"
        attachment.lifetime = .keepAlways
        add(attachment)

        let overlayButton = app.buttons["library.openInNewWindow"]
        XCTAssertFalse(overlayButton.exists)
        library.click()
        XCTAssertTrue(overlayButton.waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(overlayButton.waitForNonExistence(timeout: 5))
    }
}
