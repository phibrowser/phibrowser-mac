// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import SwiftUI
import XCTest
@testable import Phi

@MainActor
final class LibrarySectionsControllerTests: XCTestCase {
    private final class Log {
        var built: [LibraryViewModule.Section] = []
        var visible: [LibraryViewModule.Section: Int] = [:]
        var layoutWidths: [CGFloat] = []
    }

    private struct Page: View {
        let section: LibraryViewModule.Section
        let log: Log

        var body: some View {
            Color.clear
                .onAppear { log.visible[section, default: 0] += 1 }
                .onDisappear { log.visible[section, default: 0] -= 1 }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { log.layoutWidths.append($0) }
        }
    }

    private let log = Log()
    private var selection = LibraryViewModule.Section.downloads
    private var events: [(name: String, properties: [String: Any])] = []
    private lazy var controller = LibrarySectionsController(
        selection: { [unowned self] in selection },
        capture: { [weak self] in self?.events.append(($0, $1)) }
    ) { [log] section in
        log.built.append(section)
        let host = NSHostingController(rootView: Page(section: section, log: log))
        host.sizingOptions = []
        return host
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 700, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        controller.view.frame = NSRect(x: 0, y: 0, width: 272, height: 400)
        window.contentView?.addSubview(controller.view)
        window.orderFront(nil)
        settle()
        return window
    }

    private func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
    }

    private func select(_ section: LibraryViewModule.Section) {
        selection = section
        controller.selectionDidChange()
        settle()
    }

    func testSectionsAreBuiltOnFirstSelectionAndKept() throws {
        let window = makeWindow()
        defer { window.close() }
        XCTAssertEqual(log.built, [.downloads])
        let downloads = try XCTUnwrap(controller.pages[.downloads])

        select(.spaces)
        XCTAssertEqual(log.built, [.downloads, .spaces])
        XCTAssertTrue(downloads.view.isHidden)
        XCTAssertEqual(controller.pages[.spaces]?.view.isHidden, false)

        select(.downloads)
        XCTAssertEqual(log.built, [.downloads, .spaces])
        XCTAssertTrue(controller.pages[.downloads] === downloads)
        XCTAssertFalse(downloads.view.isHidden)
        XCTAssertEqual(controller.pages[.spaces]?.view.isHidden, true)
    }

    /// SwiftUI does not take a hidden host for gone, so work started in `onAppear` goes on until the teardown.
    func testSectionsDisappearWithTheTeardown() {
        let window = makeWindow()
        defer { window.close() }
        XCTAssertEqual(log.visible, [.downloads: 1])
        select(.media)
        XCTAssertEqual(log.visible, [.downloads: 1, .media: 1])
        select(.downloads)
        XCTAssertEqual(log.visible, [.downloads: 1, .media: 1])

        controller.view.removeFromSuperview()
        settle()
        XCTAssertEqual(log.visible, [.downloads: 0, .media: 0])
    }

    func testLeavingTheWindowTearsEverySectionDown() {
        let window = autoreleasepool { makeWindow() }
        defer { window.close() }
        weak var downloads: NSViewController?
        weak var spaces: NSViewController?
        autoreleasepool {
            select(.spaces)
            downloads = controller.pages[.downloads]
            spaces = controller.pages[.spaces]
            controller.view.removeFromSuperview()
            settle()
        }
        XCTAssertTrue(controller.pages.isEmpty)
        XCTAssertNil(downloads)
        XCTAssertNil(spaces)

        window.contentView?.addSubview(controller.view)
        settle()
        XCTAssertEqual(Set(controller.pages.keys), [.spaces], "Only the selected section comes back")
    }

    func testEachStayInASectionReportsViewedAndLeft() {
        let window = makeWindow()
        defer { window.close() }
        select(.media)
        controller.view.removeFromSuperview()
        window.contentView?.addSubview(controller.view)
        settle()
        XCTAssertEqual(events.map(\.name), ["library_section_viewed", "library_section_left", "library_section_viewed"],
                       "Moving within the window does not end the stay")

        controller.view.removeFromSuperview()
        settle()
        window.contentView?.addSubview(controller.view)
        settle()
        XCTAssertEqual(events.map(\.name), ["library_section_viewed", "library_section_left", "library_section_viewed",
                                            "library_section_left", "library_section_viewed"])
        XCTAssertEqual(events.map { $0.properties["section"] as? String },
                       ["downloads", "downloads", "media", "media", "media"])
        XCTAssertGreaterThan(events[1].properties["duration_seconds"] as? TimeInterval ?? 0, 0)
    }

    func testMovingWithinTheWindowKeepsTheSections() {
        let window = makeWindow()
        defer { window.close() }
        let page = controller.pages[.downloads]
        controller.view.removeFromSuperview()
        window.contentView?.addSubview(controller.view)
        settle()
        XCTAssertTrue(controller.pages[.downloads] === page)
        XCTAssertEqual(log.built, [.downloads])
    }

    func testAHiddenSectionIsNotLaidOutAtAnotherSectionsWidth() {
        let window = makeWindow()
        defer { window.close() }
        select(.spaces)
        controller.view.setFrameSize(NSSize(width: 552, height: 400))
        settle()
        select(.downloads)
        controller.view.setFrameSize(NSSize(width: 272, height: 400))
        settle()
        XCTAssertEqual(controller.pages[.spaces]?.view.frame.width, 552)

        log.layoutWidths = []
        selection = .spaces
        controller.selectionDidChange()
        // As the Library sidebar does for the section's width.
        controller.view.setFrameSize(NSSize(width: 552, height: 400))
        settle()
        XCTAssertEqual(controller.pages[.spaces]?.view.frame.width, 552)
        XCTAssertFalse(log.layoutWidths.contains(272), "Spaces must come back at its own width")
    }

    func testHiddenSectionGivesUpFocusAndFind() throws {
        let window = makeWindow()
        defer { window.close() }
        let field = NSSearchField(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        controller.pages[.downloads]?.view.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertTrue(field.ownsLibraryShortcuts)

        select(.media)
        XCTAssertNil(field.currentEditor())
        XCTAssertFalse(field.ownsLibraryShortcuts)
    }
}
