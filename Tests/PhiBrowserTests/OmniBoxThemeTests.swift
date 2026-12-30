// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import XCTest
@testable import Phi

@MainActor
final class OmniBoxThemeTests: XCTestCase {
    private var directory: URL?
    private var store: LocalStore?

    override func tearDown() async throws {
        try await store?.closeForAccountDirectoryRemoval()
        store = nil
        if let directory { try FileManager.default.removeItem(at: directory) }
        directory = nil
        try await super.tearDown()
    }

    func testOmniBoxKeepsNeutralBackgroundWhileTrackingWindowAppearance() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        let store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory)
        self.store = store
        let state = BrowserState(windowId: UUID().hashValue, localStore: store, profileId: "Default")
        let context = state.themeContext
        let red = Theme(id: "omnibox-red", name: "Red", colorPalette: [.windowOverlayBackground: ColorPair(.red)])
        let yellow = Theme(id: "omnibox-yellow", name: "Yellow", colorPalette: [.windowOverlayBackground: ColorPair(.yellow)])

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let controller = SpaceSessionWindowController(window: window, windowId: state.windowId,
                                                     profileId: state.profileId, account: store.account,
                                                     browserState: state)
        context.mirrorsSharedTheme = false
        context.mirrorsSharedAppearance = false
        context.setUserAppearanceChoice(.dark)
        context.setTheme(red)
        drainThemeUpdates()
        defer {
            window.close()
            withExtendedLifetime(controller) {}
        }

        // The omnibox is hosted in the browser window's own view tree.
        window.makeKeyAndOrderFront(nil)
        let host = try XCTUnwrap(window.contentView)
        let omnibox = OmniBoxViewController(viewModel: .init(windowState: state), state: state)
        host.addSubview(omnibox.view)
        let background = try XCTUnwrap(omnibox.view.subviews.first)
        XCTAssertTrue(window.themeStateProvider === context)
        XCTAssertTrue(background.themeStateProvider === context)
        XCTAssertEqual(omnibox.view.effectiveAppearance.phiAppearance, .dark)
        assertBackground(background, NSColor(hex: 0x383838))

        // Changing the active Space's theme must preserve the neutral background.
        context.setTheme(yellow)
        drainThemeUpdates()
        assertBackground(background, NSColor(hex: 0x383838))

        // Reuse the same views, as the production dismiss/show path does.
        omnibox.view.removeFromSuperview()
        context.setTheme(red)
        drainThemeUpdates()
        host.addSubview(omnibox.view)
        XCTAssertEqual(omnibox.view.effectiveAppearance.phiAppearance, .dark)
        assertBackground(background, NSColor(hex: 0x383838))

        context.setUserAppearanceChoice(.light)
        drainThemeUpdates()
        XCTAssertEqual(omnibox.view.effectiveAppearance.phiAppearance, .light)
        assertBackground(background, .white)
        context.setUserAppearanceChoice(.dark)
        drainThemeUpdates()
        XCTAssertEqual(omnibox.view.effectiveAppearance.phiAppearance, .dark)
        assertBackground(background, NSColor(hex: 0x383838))
    }

    func testIncognitoOmniBoxUsesLightInputTextWhenAppAppearanceIsLight() throws {
        let originalAppearance = NSApp.appearance
        defer { NSApp.appearance = originalAppearance }
        NSApp.appearance = NSAppearance(named: .aqua)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        let store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory)
        self.store = store
        let state = BrowserState(windowId: UUID().hashValue, localStore: store,
                                 profileId: "Default", isIncognito: true)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let controller = SpaceSessionWindowController(window: window, windowId: state.windowId,
                                                     profileId: state.profileId, account: store.account,
                                                     browserState: state)
        defer {
            window.close()
            withExtendedLifetime(controller) {}
        }

        // The omnibox is hosted in the browser window's own view tree.
        window.makeKeyAndOrderFront(nil)
        let host = try XCTUnwrap(window.contentView)
        let omnibox = OmniBoxViewController(viewModel: .init(windowState: state), state: state)
        host.addSubview(omnibox.view)
        let background = try XCTUnwrap(omnibox.view.subviews.first)
        let input = try XCTUnwrap(background.subviews.flatMap(\.subviews)
            .compactMap { $0 as? OmniBoxTextField }.first)
        input.updateDisplayText("google.com")
        omnibox.focusTextField()
        let editor = try XCTUnwrap(input.textFiled.currentEditor() as? NSTextView)

        XCTAssertEqual(NSApp.effectiveAppearance.phiAppearance, .light)
        XCTAssertEqual(window.effectiveAppearance.phiAppearance, .dark)
        XCTAssertEqual(omnibox.view.effectiveAppearance.phiAppearance, .dark)
        XCTAssertEqual(input.textFiled.effectiveAppearance.phiAppearance, .dark)
        XCTAssertEqual(editor.effectiveAppearance.phiAppearance, .dark)
        var textBrightness: CGFloat?
        editor.effectiveAppearance.performAsCurrentDrawingAppearance {
            textBrightness = editor.textColor?.usingColorSpace(.genericGray)?.whiteComponent
        }
        XCTAssertGreaterThan(try XCTUnwrap(textBrightness), 0.5)
    }

    func testUnownedPanelKeepsGlobalThemeFallback() {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        XCTAssertNil(panel.browserThemeContext)
        XCTAssertTrue(panel.themeStateProvider === ThemeManager.shared)
    }

    func testReusedEngineRowRestoresThemeColorsForAnUnknownKeyword() throws {
        func suggestion(keyword: String, name: String) -> OmniBoxSuggestion {
            OmniBoxSuggestion(chromiumDic: [
                "type": "search-other-engine", "contents": "music", "description": name,
                "keywordSearchKeyword": keyword, "keywordSearchName": name,
                "destinationUrl": "", "fillIntoEdit": "", "line": 0
            ])
        }
        let spotify = suggestion(keyword: "spotify.com", name: "My music")
        let cell = OmniBoxSuggestionCellView(suggestion: spotify, index: 0, showsSwitchToTabHint: false)
        let background = try XCTUnwrap(cell.subviews.first as? HoverableView)
        let red = Theme(id: "engine-red", name: "Red", colorPalette: [.themeColor: ColorPair(.red)])
        let blue = Theme(id: "engine-blue", name: "Blue", colorPalette: [.themeColor: ColorPair(.blue)])

        cell.configure(with: spotify, index: 0)
        let brandMapper = try XCTUnwrap(background.phi.selectedColor)
        XCTAssertEqual(brandMapper[red, .light], NSColor(hex: 0x1DB954))
        XCTAssertEqual(brandMapper[blue, .dark], NSColor(hex: 0x1DB954))

        // A custom engine named Spotify must not inherit a previously used row's brand.
        cell.configure(with: suggestion(keyword: "example.com", name: "Spotify"), index: 1)
        let fallbackMapper = try XCTUnwrap(background.phi.selectedColor)
        let hoverMapper = try XCTUnwrap(background.phi.hoveredColor)
        for theme in [red, blue] {
            for appearance in [Appearance.light, .dark] {
                let expected = ThemedColor.themeColor.resolve(theme: theme, appearance: appearance)
                XCTAssertEqual(fallbackMapper[theme, appearance], expected)
                XCTAssertEqual(hoverMapper[theme, appearance], expected.withAlphaComponent(0.16))
            }
        }

        cell.configure(with: suggestion(keyword: "twitter.com", name: "X"), index: 2)
        XCTAssertEqual(try XCTUnwrap(background.phi.selectedColor)[blue, .dark], NSColor(hex: 0x000000))
    }

    func testShortcutStaysReadableWhenHoveredAndWhenTheAppearanceChanges() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        let store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory)
        self.store = store
        let state = BrowserState(windowId: UUID().hashValue, localStore: store, profileId: "Default")
        let context = state.themeContext
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let controller = SpaceSessionWindowController(window: window, windowId: state.windowId,
                                                     profileId: state.profileId, account: store.account,
                                                     browserState: state)
        context.mirrorsSharedAppearance = false
        context.setUserAppearanceChoice(.light)
        drainThemeUpdates()
        defer {
            window.close()
            withExtendedLifetime(controller) {}
        }

        let tableRow = NSTableRowView(frame: NSRect(x: 0, y: 0, width: 740, height: 40))
        try XCTUnwrap(window.contentView).addSubview(tableRow)
        let suggestion = OmniBoxSuggestion(command: OmniboxCommandItem(.openSettings), shortcut: "⌘,")
        let cell = OmniBoxSuggestionCellView(suggestion: suggestion, index: 0, showsSwitchToTabHint: true)
        cell.frame = tableRow.bounds
        tableRow.addSubview(cell)
        cell.configure(with: suggestion, index: 0)
        cell.layoutSubtreeIfNeeded()
        let background = try XCTUnwrap(cell.subviews.first as? HoverableView)
        let hint = try XCTUnwrap(Self.firstSubview(of: SwitchToTabView.self, in: cell))
        let icon = try XCTUnwrap(Self.firstSubview(of: NSImageView.self, in: cell))
        XCTAssertEqual(background.bounds.maxX - hint.frame.maxX, icon.frame.minX, accuracy: 0.5)

        XCTAssertEqual(hint.textColor, .secondaryLabelColor)
        background.hoverStateChanged?(true)
        XCTAssertEqual(hint.textColor, .labelColor, "The hovered fill is too light for white text")
        background.hoverStateChanged?(false)

        let white = NSColor.white.withAlphaComponent(0.85)
        tableRow.isSelected = true
        cell.updateAppearance()
        XCTAssertEqual(hint.textColor, white)
        context.setUserAppearanceChoice(.dark)
        drainThemeUpdates()
        XCTAssertEqual(hint.textColor, .labelColor)
        context.setUserAppearanceChoice(.light)
        drainThemeUpdates()
        XCTAssertEqual(hint.textColor, white)
        XCTAssertEqual(icon.contentTintColor, .white)
    }

    func testTabTitleAndSwitchableURLsRenderTheSameUntintedIcon() throws {
        let url = "https://www.163.com/news/article/LDS1H36G000189FH.html"
        let key = "phi:phi-icon-mail"
        let expected = try XCTUnwrap(IconPickerSelection.fromStorageValue(key)?.image(size: SideTabFaviconView.imageSize))
        let row: [String: Any] = [
            "contents": url, "description": "Original", "customTitle": "test",
            "destinationUrl": url, "fillIntoEdit": url, "customIcon": key, "hasTabMatch": true,
            "type": "open-tab"
        ]
        let tableRow = NSTableRowView(frame: NSRect(x: 0, y: 0, width: 740, height: 40))
        let cell = OmniBoxSuggestionCellView(
            suggestion: OmniBoxSuggestion(chromiumDic: row), index: 0, showsSwitchToTabHint: true)
        cell.frame = tableRow.bounds
        tableRow.addSubview(cell)
        tableRow.isSelected = true
        let imageView = try XCTUnwrap(Self.firstSubview(of: NSImageView.self, in: cell))
        for type in ["open-tab", "url-what-you-typed", "history-url", "history-title"] {
            var match = row
            match["type"] = type
            let suggestion = OmniBoxSuggestion(chromiumDic: match)
            cell.configure(with: suggestion, index: 0)
            XCTAssertEqual(suggestion.url, url)
            XCTAssertTrue(suggestion.swapContentsAndDescription)
            XCTAssertEqual(suggestion.subtitle, "test")
            XCTAssertEqual(suggestion.fillIntoEdit, url)
            XCTAssertFalse(cell.isSwitchToTabViewHiddenForTesting)
            XCTAssertEqual(imageView.image, expected, type)
            XCTAssertNil(imageView.contentTintColor, type)
        }

        var unresolved = row
        unresolved["type"] = "url-what-you-typed"
        unresolved["customIcon"] = nil
        unresolved["customTitle"] = nil
        let fallback = OmniBoxSuggestion(chromiumDic: unresolved)
        cell.configure(with: fallback, index: 0)
        XCTAssertNil(fallback.openTabIcon)
        XCTAssertEqual(fallback.subtitle, "Original")
        XCTAssertNotEqual(imageView.image, expected)
        XCTAssertFalse(cell.isSwitchToTabViewHiddenForTesting)

        var unrelated = row
        unrelated["hasTabMatch"] = false
        unrelated["type"] = "url-what-you-typed"
        let plain = OmniBoxSuggestion(chromiumDic: unrelated)
        cell.configure(with: plain, index: 0)
        XCTAssertNil(plain.openTabIcon)
        XCTAssertEqual(plain.subtitle, "Original")
        XCTAssertFalse(plain.swapContentsAndDescription)
        XCTAssertNotEqual(imageView.image, expected)
        XCTAssertTrue(cell.isSwitchToTabViewHiddenForTesting)
    }

    func testPinTitleUsesAvailableSpaceBeforeSwitchHint() throws {
        let title = Array(repeating: "A long page title for a pinned tab", count: 3).joined(separator: " | ")
        let pin = OmniBoxSuggestion(chromiumDic: [
            "type": "bookmark-title", "contents": "example.com", "description": title,
            "swapContentsAndDescription": true,
            "destinationUrl": "https://example.com", "fillIntoEdit": "", "line": 0,
            "phiV2": ["presentationID": "p", "request": UInt64(1), "revision": UInt64(1),
                      "resultId": "r", "kind": "pin"] as [String: Any],
        ])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let host = try XCTUnwrap(window.contentView)
        let suggestions = OmniBoxSuggestionView(frame: host.bounds)
        suggestions.autoresizingMask = [.width, .height]
        host.addSubview(suggestions)
        suggestions.updateSuggestions([pin], selectedIndex: 0, dataSourceChanged: true)

        for width: CGFloat in [1440, 540] {
            window.setContentSize(NSSize(width: width, height: 200))
            host.layoutSubtreeIfNeeded()
            let cell = try XCTUnwrap(Self.firstSubview(of: OmniBoxSuggestionCellView.self, in: suggestions))
            let label = try XCTUnwrap(Self.firstSubview(of: NSTextField.self, in: cell))
            let subtitle = try XCTUnwrap(label.superview?.subviews.compactMap { $0 as? NSTextField }
                .first { $0.stringValue == "- example.com" })
            let hint = try XCTUnwrap(Self.firstSubview(of: SwitchToTabView.self, in: cell))
            XCTAssertEqual(label.stringValue, title)
            XCTAssertFalse(hint.isHidden)
            XCTAssertFalse(subtitle.isHidden)
            XCTAssertGreaterThanOrEqual(subtitle.frame.width, subtitle.intrinsicContentSize.width)
            XCTAssertLessThanOrEqual(label.frame.maxX, subtitle.frame.minX)
            XCTAssertLessThanOrEqual(subtitle.frame.maxX, hint.frame.minX)
            XCTAssertLessThanOrEqual(cell.convert(cell.bounds, to: suggestions).maxX, width)
            if width == 1440 {
                XCTAssertGreaterThanOrEqual(label.frame.width, label.intrinsicContentSize.width)
            } else {
                XCTAssertLessThan(label.frame.width, label.intrinsicContentSize.width)
                XCTAssertEqual(subtitle.frame.width, subtitle.intrinsicContentSize.width, accuracy: 1)
                XCTAssertGreaterThan(label.frame.width, 0)
            }
        }
    }

    func testLongHistoryTitleLeavesRoomForURLOnHover() throws {
        let title = String(repeating: "A long history page title ", count: 8)
        let url = "example.com/articles/a-long-path-to-the-current-page"
        let history = OmniBoxSuggestion(chromiumDic: [
            "type": "history-url", "contents": url, "description": title,
            "swapContentsAndDescription": true, "destinationUrl": "https://\(url)",
            "deletable": true, "hasTabMatch": true,
        ])
        let cell = OmniBoxSuggestionCellView(suggestion: history, index: 0, showsSwitchToTabHint: true)
        cell.frame = NSRect(x: 0, y: 0, width: 540, height: 40)
        cell.configure(with: history, index: 0)
        let background = try XCTUnwrap(cell.subviews.first as? HoverableView)
        let subtitle = try XCTUnwrap(background.subviews.compactMap { $0 as? NSTextField }
            .first { $0.stringValue == "- \(url)" })
        let hint = try XCTUnwrap(Self.firstSubview(of: SwitchToTabView.self, in: cell))
        let delete = try XCTUnwrap(Self.firstSubview(of: NSButton.self, in: cell))
        for hovered in [false, true] {
            background.hoverStateChanged?(hovered)
            cell.layoutSubtreeIfNeeded()
            XCTAssertEqual(delete.isHidden, !hovered)
            XCTAssertFalse(hint.isHidden)
            XCTAssertEqual(subtitle.frame.width, 120, accuracy: 1)
            XCTAssertLessThanOrEqual(subtitle.frame.maxX, hint.frame.minX)
            if hovered { XCTAssertLessThanOrEqual(hint.frame.maxX, delete.frame.minX) }
        }
    }

    func testMixedSuggestionsAllocateURLSpacePerRow() throws {
        let sharedTitle = String(repeating: "City journal and neighborhood stories ", count: 5)
        let pages: [(title: String, url: String)] = [
            ("Weekend walking guide", "example.com/guide"),
            (sharedTitle, "example.com/alpha"),
            (sharedTitle, "example.com/beta"),
            ("Notes", "example.com/" + String(repeating: "long-path/", count: 16) + "report"),
        ]
        let rows = pages.enumerated().map { index, page in
            OmniBoxSuggestion(chromiumDic: [
                "type": "open-tab", "contents": page.url, "description": page.title, "line": index,
                "destinationUrl": "https://\(page.url)", "swapContentsAndDescription": true, "hasTabMatch": true,
            ])
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 280),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let host = try XCTUnwrap(window.contentView)
        let suggestions = OmniBoxSuggestionView(frame: host.bounds)
        host.addSubview(suggestions)
        suggestions.updateSuggestions(rows, selectedIndex: 2, dataSourceChanged: true)
        host.layoutSubtreeIfNeeded()

        let table = try XCTUnwrap(Self.firstSubview(of: NSTableView.self, in: suggestions))
        XCTAssertEqual(table.numberOfRows, pages.count)
        for (index, page) in pages.enumerated() {
            let cell = try XCTUnwrap(table.view(atColumn: 0, row: index, makeIfNecessary: false))
            let background = try XCTUnwrap(Self.firstSubview(of: HoverableView.self, in: cell))
            let fields = background.subviews.compactMap { $0 as? NSTextField }
            let title = try XCTUnwrap(fields.first { $0.stringValue == page.title })
            let url = try XCTUnwrap(fields.first { $0.stringValue == "- \(page.url)" })
            XCTAssertFalse(url.isHidden)
            XCTAssertGreaterThanOrEqual(url.frame.width, min(120, url.intrinsicContentSize.width))
            if page.title == "Notes" {
                XCTAssertGreaterThanOrEqual(title.frame.width, title.intrinsicContentSize.width)
                XCTAssertGreaterThan(url.frame.width, 120)
                XCTAssertLessThan(url.frame.width, url.intrinsicContentSize.width)
            }
        }
    }

    func testLongSplitTitleStaysInsideItsRow() throws {
        let longTitle = Array(repeating: "腾讯网 | 青春华章·我们的新长征|天津：闲置楼宇变身创新高地_腾讯新闻", count: 4)
            .joined(separator: " | ")
        let panes = (0..<4).map { ["title": "Page \($0)", "url": "https://example\($0).com"] }
        let split = OmniBoxSuggestion(chromiumDic: [
            "type": "bookmark-title", "contents": longTitle, "description": "",
            "destinationUrl": "https://example0.com", "fillIntoEdit": "", "line": 0,
            "phiPanes": panes,
            "phiV2": ["presentationID": "p", "request": UInt64(1), "revision": UInt64(1),
                      "resultId": "r", "kind": "bookmark"] as [String: Any],
        ])
        XCTAssertTrue(split.isNativeSplit)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let suggestionView = OmniBoxSuggestionView(frame: window.contentView?.bounds ?? .zero)
        suggestionView.autoresizingMask = [.width, .height]
        window.contentView?.addSubview(suggestionView)
        suggestionView.updateSuggestions([split], selectedIndex: 0, dataSourceChanged: true)
        window.contentView?.layoutSubtreeIfNeeded()

        let cell = try XCTUnwrap(Self.firstSubview(of: OmniBoxSuggestionCellView.self, in: suggestionView))
        let cellFrame = cell.convert(cell.bounds, to: suggestionView)
        XCTAssertLessThanOrEqual(cellFrame.maxX, suggestionView.bounds.width)
        XCTAssertFalse(cell.isSwitchToTabViewHiddenForTesting)
        let label = try XCTUnwrap(Self.firstSubview(of: NSTextField.self, in: cell))
        let hint = try XCTUnwrap(Self.firstSubview(of: SwitchToTabView.self, in: cell))
        XCTAssertEqual(hint.frame.minX - label.frame.maxX, 7, accuracy: 1)
    }

    private static func firstSubview<View: NSView>(of type: View.Type, in view: NSView) -> View? {
        for subview in view.subviews {
            if let match = subview as? View ?? firstSubview(of: type, in: subview) { return match }
        }
        return nil
    }

    private func drainThemeUpdates() {
        let drained = expectation(description: "Theme updates delivered")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 1)
    }

    private func assertBackground(_ view: NSView, _ expected: NSColor,
                                  file: StaticString = #filePath, line: UInt = #line) {
        guard let cgColor = view.layer?.backgroundColor,
              let actual = NSColor(cgColor: cgColor)?.usingColorSpace(.sRGB),
              let expected = expected.usingColorSpace(.sRGB) else {
            XCTFail("Expected an sRGB omnibox background", file: file, line: line)
            return
        }
        XCTAssertEqual(actual.redComponent, expected.redComponent, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(actual.greenComponent, expected.greenComponent, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(actual.blueComponent, expected.blueComponent, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(actual.alphaComponent, expected.alphaComponent, accuracy: 0.001, file: file, line: line)
    }
}
