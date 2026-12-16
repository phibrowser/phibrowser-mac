// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

// MARK: - Athena sidebar commands

extension Notification.Name {
    static let athenaSidebarAvailabilityChanged = Notification.Name("athenaSidebarAvailabilityChanged")
}

/// Existing tabs require a one-use browser offer. No target ID is accepted.
struct SidebarCommand {
    static func encode(_ fields: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: fields) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
    static let prefix = "agentSpace.athena.browser."
    enum Operation: String {
        case spaces, watch, authorizeDriver, accept, createIncognito, open, info, resize, takeOver, handBackToAgent, contextMenuAction, navigate, back, forward, reload, stop, park, resume, close, restore = "return"
    }
    let operation: Operation
    let id: UUID?
    var url: String?
    var size: (Int32, Int32)?
    var profile: String?
    var spaceID: String?
    var incognito = false
    var service: String?
    var newServiceID: UUID?
    var menuID: UUID?
    var menuCommand: String?
    var initiallyParked = false
    var offerID: UUID?
    var requestID: UUID?
    var runner: pid_t?
    var driver: pid_t?

    static func uuid(_ raw: Any?) -> UUID? {
        guard let text = raw as? String, let uuid = UUID(uuidString: text),
              text == uuid.uuidString.lowercased() else { return nil }
        return uuid
    }

    static func integer(_ value: Any?) -> Int? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              let result = n as? Int, result >= 0 else { return nil }
        return result
    }

    init?(type: String, fields: [String: Any]) {
        guard type.hasPrefix(Self.prefix), let operation = Operation(rawValue: String(type.dropFirst(Self.prefix.count)))
        else { return nil }
        self.operation = operation
        if operation == .authorizeDriver {
            guard fields.count == 2,
                  let r = Self.integer(fields["runnerPid"]), let runner = pid_t(exactly: r), runner > 1,
                  let d = Self.integer(fields["driverPid"]), let driver = pid_t(exactly: d), driver > 1 else { return nil }
            self.runner = runner
            self.driver = driver
            id = nil
            return
        }
        if operation == .spaces || operation == .createIncognito || operation == .watch {
            guard fields.isEmpty else { return nil }
            id = nil
            return
        }
        guard let raw = fields["attachmentId"] as? String, let uuid = UUID(uuidString: raw),
              uuid.uuidString.lowercased() == raw else { return nil }
        id = uuid
        var count = fields.count
        if operation == .open || operation == .accept, let parked = fields["parked"] {
            guard CFGetTypeID(parked as CFTypeRef) == CFBooleanGetTypeID(), let flag = parked as? Bool else { return nil }
            initiallyParked = flag
            count -= 1
        }
        if operation == .open, let rawRequest = fields["requestId"] {
            guard let key = Self.uuid(rawRequest) else { return nil }
            requestID = key
            count -= 1
        }
        if operation == .open || operation == .navigate {
            guard let value = fields["url"] as? String,
                  Self.http(value) || (operation == .open && value == "about:blank") else { return nil }
            url = value
        }
        if operation == .open || operation == .accept || operation == .resize || operation == .resume {
            guard let w = Self.dimension(fields["width"]), let h = Self.dimension(fields["height"]) else { return nil }
            size = (w, h)
        }
        switch operation {
        case .accept:
            guard count == 5, let key = Self.uuid(fields["offerId"]),
                  let service = fields["serviceName"] as? String,
                  service == "com.phibrowser.athena.view." + raw else { return nil }
            offerID = key
            self.service = service
        case .open:
            guard count == 8, let space = fields["spaceId"] as? String,
                  (1...256).contains(space.utf8.count), !space.utf8.contains(0),
                  let profile = fields["profileId"] as? String,
                  (1...256).contains(profile.utf8.count), !profile.contains("/"), !profile.utf8.contains(0),
                  let mode = fields["mode"] as? String, mode == "regular" || mode == "incognito",
                  let service = fields["serviceName"] as? String, service == "com.phibrowser.athena.view." + raw
            else { return nil }
            self.profile = profile
            self.spaceID = space
            self.service = service
            incognito = mode == "incognito"
        case .resume:
            let prefix = "com.phibrowser.athena.view."
            guard fields.count == 4, let service = fields["serviceName"] as? String,
                  let next = UUID(uuidString: String(service.dropFirst(prefix.count))), next != uuid,
                  service == prefix + next.uuidString.lowercased() else { return nil }
            self.service = service
            newServiceID = next
        case .contextMenuAction:
            guard fields.count == 3, let key = Self.uuid(fields["menuId"]),
                  let command = fields["command"] as? String, !command.isEmpty,
                  command.utf8.count <= 32 else { return nil }
            menuID = key
            menuCommand = command
        case .navigate: guard fields.count == 2 else { return nil }
        case .resize: guard fields.count == 3 else { return nil }
        default: guard fields.count == 1 else { return nil }
        }
    }

    private static func dimension(_ value: Any?) -> Int32? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              let size = n as? Int32, (1...4096).contains(size) else { return nil }
        return size
    }

    static func http(_ text: String) -> Bool {
        guard text.utf8.count <= 8192, !text.contains("\\"),
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else { return false }
        return url.port.map { (1...65535).contains($0) } ?? true
    }
}
