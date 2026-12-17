// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Darwin
import Foundation

enum AthenaPageCommand {
    static let messageLimit = 16 * 1024 * 1024
    static let resourceLimit = 32 * 1024 * 1024
    static let frameLimit = 44 * 1024 * 1024

    struct Size {
        let width: Int32
        let height: Int32
    }
    struct Document {
        let url: String
        let playerURL: String?
        let developmentBootstrap: String?
        let reader: Bool
        var size: Size
    }
    case open(String, Document)
    case refuseDevelopment(String)
    case resize(String, Size)
    case close(String)
    case reply(String, String, Data?)
    case event(String, String)

    init?(_ line: Data) {
        guard !line.contains(0), String(data: line, encoding: .utf8) != nil,
              let fields = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let id = Self.identifier(fields["id"]), let op = fields["op"] as? String else { return nil }
        if op == "reply", fields.count == 4, let requestID = Self.identifier(fields["requestID"]) {
            if fields["data"] is NSNull {
                self = .reply(id, requestID, nil)
            } else {
                guard let encoded = fields["data"] as? String, let data = Data(base64Encoded: encoded),
                      data.count <= Self.resourceLimit else { return nil }
                self = .reply(id, requestID, data)
            }
            return
        }
        if op == "event", fields.count == 3 {
            guard let encoded = fields["data"] as? String, let data = Data(base64Encoded: encoded),
                  data.count <= Self.messageLimit, let json = String(data: data, encoding: .utf8),
                  !json.isEmpty else { return nil }
            self = .event(id, json)
            return
        }
        if op == "open", fields["kind"] as? String == "developmentChat" {
            // A bad local configuration must leave the other documents intact.
            guard fields.count == 8, let address = fields["url"] as? String,
                  Self.validDevelopmentURL(address),
                  let reader = fields["reader"] as? NSNumber, CFGetTypeID(reader) == CFBooleanGetTypeID(),
                  !reader.boolValue, let bootstrap = fields["bootstrap"] as? String,
                  (1...1024 * 1024).contains(bootstrap.utf8.count), !bootstrap.utf8.contains(0),
                  let width = Self.dimension(fields["width"]), let height = Self.dimension(fields["height"]) else {
                self = .refuseDevelopment(id)
                return
            }
            self = .open(id, Document(url: address, playerURL: nil, developmentBootstrap: bootstrap,
                                      reader: false, size: Size(width: width, height: height)))
            return
        }
        guard line.count < 8192 else { return nil }
        if op == "close", fields.count == 2 {
            self = .close(id)
            return
        }
        guard let width = Self.dimension(fields["width"]), let height = Self.dimension(fields["height"]) else { return nil }
        let size = Size(width: width, height: height)
        if op == "resize", fields.count == 4 {
            self = .resize(id, size)
            return
        }
        let player = fields["playerURL"] as? String
        guard op == "open", fields.count == (player == nil ? 6 : 7),
              let reader = fields["reader"] as? NSNumber, CFGetTypeID(reader) == CFBooleanGetTypeID(),
              let url = fields["url"] as? String,
              Self.validDocument(url, reader: reader.boolValue, player: player) else { return nil }
        self = .open(id, Document(url: url, playerURL: player, developmentBootstrap: nil,
                                  reader: reader.boolValue, size: size))
    }

    private static func identifier(_ value: Any?) -> String? {
        guard let id = value as? String, UUID(uuidString: id)?.uuidString.lowercased() == id else { return nil }
        return id
    }

    private static func dimension(_ value: Any?) -> Int32? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let size = number as? Int32, (1...4096).contains(size) else { return nil }
        return size
    }

    private static func validDevelopmentURL(_ address: String) -> Bool {
        // Check the literal authority before Foundation can normalize local aliases.
        let syntax = #"\Ahttps?://(?:localhost|127\.0\.0\.1|\[::1\]):[1-9][0-9]{0,4}(?:[/?].*)?\z"#
        guard address.utf8.count < 8192,
              address.utf8.allSatisfy({ (33...126).contains($0) && $0 != 92 && $0 != 35 }),
              address.range(of: syntax, options: .regularExpression) != nil,
              let url = URL(string: address, encodingInvalidCharacters: false),
              let port = url.port else { return false }
        return (1...65535).contains(port) && port != (url.scheme == "http" ? 80 : 443)
    }

    private static func validDocument(_ address: String, reader: Bool, player: String?) -> Bool {
        guard address.utf8.allSatisfy({ (33...126).contains($0) && $0 != 92 && $0 != 35 }) else { return false }
        switch address.prefix(while: { $0 != "?" }) {
        case "chrome-untrusted://athena-chat/", "chrome-untrusted://athena-settings/":
            return !reader && player == nil
        case "chrome-untrusted://athena-reader/":
            return reader && player == nil
        case "chrome-untrusted://athena-player/":
            guard reader, let player else { return false }
            // Only the two canonical Reader embed formats can leave the guest.
            let youtube = #"\Ahttps://www\.youtube-nocookie\.com/embed/[A-Za-z0-9_-]{11}\?autoplay=1&playsinline=1&start=[0-9]{1,9}\z"#
            let bilibili = #"\Ahttps://player\.bilibili\.com/player\.html\?bvid=BV[a-zA-Z0-9]{10}&page=[0-9]{1,9}&autoplay=1&t=[0-9]{1,9}\z"#
            return [youtube, bilibili].contains { player.range(of: $0, options: .regularExpression) != nil }
        default:
            return false
        }
    }

    // Read in chunks. A full resource response can span thousands of reads.
    // Consume synchronously so the pipe limits queued main-thread work.
    static func readCommands(_ consume: (AthenaPageCommand) -> Void) -> Int32 {
        var buffer = [UInt8](repeating: 0, count: 65536)
        var line = Data()
        while true {
            let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
            if count == 0 { return line.isEmpty ? 0 : 54 }
            if count == -1 && errno == EINTR { continue }
            guard count > 0 else { return 54 }
            var remaining = buffer.prefix(count)
            while !remaining.isEmpty {
                let end = remaining.firstIndex(of: 10) ?? remaining.endIndex
                let chunk = remaining[..<end]
                guard line.count + chunk.count < frameLimit else { return 54 }
                line.append(contentsOf: chunk)
                if end == remaining.endIndex { break }
                guard let command = AthenaPageCommand(line) else { return 54 }
                consume(command)
                line = Data()
                remaining = remaining[(end + 1)...]
            }
        }
    }
}
