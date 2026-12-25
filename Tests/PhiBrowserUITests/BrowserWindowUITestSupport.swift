// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import XCTest

extension XCUIElement {
    /// The native onboarding panel also satisfies the tests' window existence check.
    func assertBrowserWindowIsPastNamePrompt(file: StaticString = #filePath, line: UInt = #line) {
        let heading = "What should I call you?"
        let namePrompt = descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ OR value == %@", heading, heading))
            .firstMatch
        XCTAssertFalse(namePrompt.exists && buttons["Next"].exists && webViews.count == 0,
                       "Onboarding is the front window. Browser UI actions require a configured test session.",
                       file: file, line: line)
    }
}
