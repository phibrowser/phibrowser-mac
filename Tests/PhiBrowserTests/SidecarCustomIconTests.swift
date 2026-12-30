// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import XCTest
@testable import Phi

@MainActor
final class SidecarCustomIconTests: XCTestCase {
    private func request(_ payload: String, sender: String = SidecarAIOutputStateStore.extensionId) throws -> [String: String] {
        let reply = try XCTUnwrap(ExtensionMessageRouter.shared.handle(
            type: "sidecar.getCustomIcon", payload: payload, requestId: "test", senderId: sender))
        return try JSONDecoder().decode([String: String].self, from: Data(reply.utf8))
    }

    func testPickerArtworkAndEmojiReturnVisiblePNG() throws {
        for key in ["phi:phi-icon-mail", "phi:phi-icon-47", "emoji:1F600"] {
            let result = try request(#"{"icon":"\#(key)"}"#)
            let url = try XCTUnwrap(result["dataUrl"])
            let prefix = "data:image/png;base64,"
            XCTAssertTrue(url.hasPrefix(prefix))
            let data = try XCTUnwrap(Data(base64Encoded: String(url.dropFirst(prefix.count))))
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
            XCTAssertEqual(bitmap.pixelsWide, 32)
            XCTAssertEqual(bitmap.pixelsHigh, 32)
            XCTAssertTrue((0..<32).contains { x in
                (0..<32).contains { y in (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0 }
            }, key)
        }
    }

    func testEveryOmniboxCommandReturnsItsSymbol() throws {
        for command in OmniboxCommand.allCases {
            let result = try request(#"{"icon":"command:\#(command.rawValue)"}"#)
            let url = try XCTUnwrap(result["dataUrl"], command.rawValue)
            let prefix = "data:image/png;base64,"
            XCTAssertTrue(url.hasPrefix(prefix))
            let data = try XCTUnwrap(Data(base64Encoded: String(url.dropFirst(prefix.count))))
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
            XCTAssertEqual(bitmap.pixelsWide, 32)
            XCTAssertEqual(bitmap.pixelsHigh, 32)
            XCTAssertTrue((0..<32).contains { x in
                (0..<32).contains { y in (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0 }
            }, command.rawValue)
        }
        XCTAssertEqual(try request(#"{"icon":"command:unknown"}"#), [:])
        XCTAssertEqual(try request(#"{"icon":"command:openSettings"}"#, sender: "cdp"), [:])
    }

    func testSpaceIconsAreTemplatesExceptEmoji() throws {
        for (icon, isTemplate) in [("circle", true), ("phi:phi-icon-mail", true), ("emoji:1F600", false)] {
            let item = OmniboxCommandItem(switchingTo: Space(profileId: "Default", name: "Work", colorHex: "#123456",
                                                             iconName: icon, sortOrder: 0))
            XCTAssertEqual(item.iconName, icon)
            let reply = try XCTUnwrap(OmniboxCommandItem.sidecarIconReply(iconName: item.iconName))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
            XCTAssertTrue((object["dataUrl"] as? String)?.hasPrefix("data:image/png;base64,") == true)
            XCTAssertEqual(object["template"] as? Bool ?? true, isTemplate, icon)

            let row = NSImageView()
            OmniSuggestionIconProvier.updateImage(for: row, with: OmniBoxSuggestion(command: item))
            XCTAssertEqual(try XCTUnwrap(row.image).isTemplate, isTemplate, icon)
        }
        let unknown = Space(profileId: "Default", name: "Work", colorHex: "#123456", iconName: "no-such-icon", sortOrder: 0)
        XCTAssertEqual(OmniboxCommandItem(switchingTo: unknown).iconName, "rectangle.stack")
    }

    func testRejectsOtherSendersAndNonCatalogValues() throws {
        XCTAssertEqual(try request(#"{"icon":"phi:phi-icon-mail"}"#, sender: "cdp"), [:])
        for value in ["default", "phi:NSApplicationIcon", "emoji:unknown", "https://example.org/icon"] {
            XCTAssertEqual(try request(#"{"icon":"\#(value)"}"#), [:])
        }
        XCTAssertEqual(try request("invalid"), [:])
        XCTAssertEqual(try request(#"{"icon":42}"#), [:])
    }
}
