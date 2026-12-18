// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import XCTest

final class SidebarLibraryButtonTests: XCTestCase {
    @MainActor
    func testLibraryOpensFromTheButtonNextToProfile() {
        continueAfterFailure = false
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
