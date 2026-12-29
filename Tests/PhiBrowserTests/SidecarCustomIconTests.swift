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

    func testRejectsOtherSendersAndNonCatalogValues() throws {
        XCTAssertEqual(try request(#"{"icon":"phi:phi-icon-mail"}"#, sender: "cdp"), [:])
        for value in ["default", "phi:NSApplicationIcon", "emoji:unknown", "https://example.org/icon"] {
            XCTAssertEqual(try request(#"{"icon":"\#(value)"}"#), [:])
        }
        XCTAssertEqual(try request("invalid"), [:])
        XCTAssertEqual(try request(#"{"icon":42}"#), [:])
    }
}
