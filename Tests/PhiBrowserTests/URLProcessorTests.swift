// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import XCTest
@testable import Phi

final class URLProcessorTests: XCTestCase {
    func testUserInputKeepsLocalFileAndExtensionURLsUnchanged() {
        let urls = [
            "file:///Users/someone/Documents/page.html",
            "chrome-extension://abcdefghijklmnop/options.html"
        ]

        for url in urls {
            XCTAssertEqual(URLProcessor.processUserInput(url), url)
            XCTAssertTrue(URLProcessor.isURL(url))
        }
    }

    func testSiteSettingsUsesOnlyTheEncodedWebOrigin() {
        let cases = [
            ("https://www.example.com/docs/page?mode=compact&sort=title#section", "https%3A%2F%2Fwww.example.com"),
            ("HTTPS://Example.com:8443/docs", "https%3A%2F%2Fexample.com%3A8443"),
            ("https://sample-user:sample-value@example.com/docs", "https%3A%2F%2Fexample.com"),
            ("https://example.com:443/path", "https%3A%2F%2Fexample.com"),
            ("http://LOCALHOST:8080/path", "http%3A%2F%2Flocalhost%3A8080"),
            ("http://[::1]:80/path", "http%3A%2F%2F%5B%3A%3A1%5D"),
            ("https://bücher.example/path", "https%3A%2F%2Fxn--bcher-kva.example"),
            ("https://b%C3%BCcher.example/path", "https%3A%2F%2Fxn--bcher-kva.example")
        ]

        for (page, encodedOrigin) in cases {
            XCTAssertEqual(
                URLProcessor.siteSettingsURL(for: page),
                "chrome://settings/content/siteDetails?site=\(encodedOrigin)"
            )
        }
    }

    func testSiteSettingsFallsBackWhenThereIsNoWebOrigin() {
        for page in ["", "about:blank", "chrome://settings", "file:///tmp/test.html"] {
            XCTAssertEqual(URLProcessor.siteSettingsURL(for: page), "chrome://settings/content")
        }
    }

    func testOriginNavigationComparisonTreatsWWWAndRootSlashAsEquivalent() {
        XCTAssertTrue(
            URLProcessor.areEquivalentForOriginNavigation(
                "https://google.com",
                "https://www.google.com/"
            )
        )
    }

    func testOriginNavigationComparisonPreservesMeaningfulURLDifferences() {
        let cases = [
            ("http://example.com/path?q=a", "https://example.com/path?q=a", "scheme"),
            ("https://example.com/Path?q=a", "https://example.com/path?q=a", "path case"),
            ("https://example.com/path?q=A", "https://example.com/path?q=a", "query case"),
            ("https://example.com/path", "https://example.com/path/", "non-root slash")
        ]

        for (lhs, rhs, difference) in cases {
            XCTAssertFalse(
                URLProcessor.areEquivalentForOriginNavigation(lhs, rhs),
                "Origin navigation must preserve the \(difference) difference"
            )
        }
    }
}
