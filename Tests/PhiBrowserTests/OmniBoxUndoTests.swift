// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import XCTest
@testable import Phi

@MainActor
final class OmniBoxUndoTests: XCTestCase {
    private var window: NSWindow!

    override func setUp() async throws {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
    }

    override func tearDown() async throws {
        window.close()
        window = nil
    }

    private func focusedOmnibox(text: String = "") throws -> (OmniBoxTextField, NSTextView) {
        let input = OmniBoxTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 30))
        window.contentView?.addSubview(input)
        // The first layout of a focused field resets its editor's undo history.
        input.layoutSubtreeIfNeeded()
        input.updateDisplayText(text)
        XCTAssertTrue(window.makeFirstResponder(input))
        return (input, try XCTUnwrap(input.textFiled.currentEditor() as? NSTextView))
    }

    private func type(_ text: String, in editor: NSTextView) {
        editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    func testOmniboxKeepsUndoOnlyWhileItHasTypingToReplay() throws {
        let (_, editor) = try focusedOmnibox(text: "https://example.com/")
        XCTAssertTrue(OmniBoxTextField.hasNothingToReplay(in: editor, redo: false))
        XCTAssertTrue(OmniBoxTextField.hasNothingToReplay(in: editor, redo: true))

        type("abc", in: editor)
        XCTAssertFalse(OmniBoxTextField.hasNothingToReplay(in: editor, redo: false))
        XCTAssertTrue(OmniBoxTextField.hasNothingToReplay(in: editor, redo: true))

        try XCTUnwrap(editor.undoManager).undo()
        XCTAssertTrue(OmniBoxTextField.hasNothingToReplay(in: editor, redo: false))
        XCTAssertFalse(OmniBoxTextField.hasNothingToReplay(in: editor, redo: true))
    }

    func testSuggestedTextLeavesTheTypingToUndo() throws {
        let (input, editor) = try focusedOmnibox()
        type("gi", in: editor)
        input.updateSelection(inlineCompletString: "thub.com", fillString: "github.com",
                              canUseTempString: false, inlineCompletionEnabled: true)
        XCTAssertEqual(editor.string, "github.com")
        XCTAssertFalse(OmniBoxTextField.hasNothingToReplay(in: editor, redo: false))
    }

    func testClearingTheOmniboxLeavesNothingToReplay() throws {
        let (input, editor) = try focusedOmnibox()
        type("abc", in: editor)
        input.updateDisplayText("")
        XCTAssertTrue(OmniBoxTextField.hasNothingToReplay(in: editor, redo: false))
        XCTAssertTrue(OmniBoxTextField.hasNothingToReplay(in: editor, redo: true))
    }

    func testComposingTextKeepsUndo() throws {
        let (_, editor) = try focusedOmnibox()
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(OmniBoxTextField.hasNothingToReplay(in: editor, redo: false))
    }

    func testOtherTextFieldsKeepUndoEvenWhenEmpty() throws {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 30))
        window.contentView?.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertFalse(OmniBoxTextField.hasNothingToReplay(in: editor, redo: false))
        XCTAssertFalse(OmniBoxTextField.hasNothingToReplay(in: editor, redo: true))
    }
}
