// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import SwiftData

enum OmniboxNativeEntityKind: String, Codable, Sendable {
    case bookmark
    case pin
}

struct OmniboxNativePane: Codable, Equatable, Sendable {
    let title: String
    let url: String
}

struct OmniboxNativeEntity: Codable, Equatable, Sendable {
    let kind: OmniboxNativeEntityKind
    /// The bookmark, or for a pinned split the first pane's record.
    let entityID: String
    /// For a split, the pane titles joined by `OmniboxNativePane.titleSeparator`.
    let title: String
    /// For a split, the first pane's URL.
    let url: String
    var isOpen = false
    var currentURL: String?
    /// Seconds since 1970; ranks native rows against each other only.
    var lastSeen: Double?
    /// Two to four panes, in layout order, for a split; nil otherwise.
    var panes: [OmniboxNativePane]?
    /// Display only. The NTP resolves this picker value on demand.
    var customIcon: String?

    var isSplit: Bool { panes != nil }
}

extension OmniboxNativePane {
    static let titleSeparator = " | "
}

struct OmniboxNativeKindSnapshot: Codable, Sendable {
    enum Status: String, Codable, Sendable {
        case complete
        case limitExceeded = "limit_exceeded"
        case unavailable
    }
    let status: Status
    let entities: [OmniboxNativeEntity]
}

struct OmniboxNativeCommand: Codable, Equatable, Sendable {
    let commandID: String
    let title: String
    let keywords: [String]
    /// Runs from the omnibox that the learning store still remembers.
    var useCount = 0
    /// False for a command that must be picked explicitly.
    var canBeDefault = true
}

struct OmniboxNativeCommandSnapshot: Codable, Sendable {
    let status: OmniboxNativeKindSnapshot.Status
    let entities: [OmniboxNativeCommand]
}

/// The last choice for one normalized input, as Chromium froze it at
/// selection time: a pin or bookmark (`kind` and `entityID`), a command
/// (`commandID`), or an ordinary row when all three are nil.
struct OmniboxNativeLearningEntry: Codable, Equatable, Sendable {
    let text: String
    let kind: OmniboxNativeEntityKind?
    let entityID: String?
    var commandID: String?
    /// Seconds since 1970.
    let lastUsed: Double
}

/// How often a command ran from the omnibox.
struct OmniboxCommandUsage: Codable, Equatable, Sendable {
    var count: Int
    /// Seconds since 1970.
    var lastUsed: Double
}

struct OmniboxNativeSearchSnapshot: Codable, Sendable {
    let mutationEpoch: String
    let pinScope: String
    let bookmarks: OmniboxNativeKindSnapshot
    let pins: OmniboxNativeKindSnapshot
    /// Runtime catalog, attached on the main actor; never read from the store.
    var commands: OmniboxNativeCommandSnapshot?
    /// Attached like `commands`; at most 256 KiB, dropped as a whole if invalid.
    var learning: [OmniboxNativeLearningEntry]?

    /// Drops the entity bound to the focused tab, which would only switch to itself.
    func excluding(entityID: String?) -> Self {
        guard let entityID else { return self }
        func drop(_ kind: OmniboxNativeKindSnapshot) -> OmniboxNativeKindSnapshot {
            .init(status: kind.status, entities: kind.entities.filter { $0.entityID != entityID })
        }
        return .init(mutationEpoch: mutationEpoch, pinScope: pinScope,
                     bookmarks: drop(bookmarks), pins: drop(pins), commands: commands, learning: learning)
    }

    /// Recheck each complete kind while attaching runtime display metadata.
    /// Metadata cannot alter persisted identity, title, or action target.
    func withRuntimeMetadata(
        ticket: OmniboxQueryTicket,
        bytesPerKind: Int = 512 * 1024,
        metadata: (OmniboxNativeEntity) -> (isOpen: Bool, currentURL: String?)
    ) throws -> Self {
        guard (1...512 * 1024).contains(bytesPerKind) else {
            throw OmniboxNativeQueryError.unavailable
        }
        func checkTicket() throws {
            if let failure = ticket.failure(atUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds) {
                throw failure
            }
        }
        func decorate(_ kind: OmniboxNativeKindSnapshot) throws -> OmniboxNativeKindSnapshot {
            try checkTicket()
            guard kind.status == .complete else { return kind }
            let overflow = OmniboxNativeKindSnapshot(status: .limitExceeded, entities: [])
            guard kind.entities.count <= 1024 else { return overflow }
            let encoder = JSONEncoder()
            var bytes = try encoder.encode(OmniboxNativeKindSnapshot(status: .complete, entities: [])).count
            guard bytes <= bytesPerKind else { return overflow }
            var entities: [OmniboxNativeEntity] = []
            entities.reserveCapacity(kind.entities.count)
            for var entity in kind.entities {
                try checkTicket()
                let value = metadata(entity)
                try checkTicket()
                // Refuse an oversized scalar before constructing its JSON copy.
                guard (value.currentURL?.utf8.count ?? 0) <= bytesPerKind else { return overflow }
                entity.isOpen = value.isOpen
                entity.currentURL = value.currentURL
                bytes += try encoder.encode(entity).count + (entities.isEmpty ? 0 : 1)
                guard bytes <= bytesPerKind else { return overflow }
                entities.append(entity)
            }
            return .init(status: .complete, entities: entities)
        }
        let result = try Self(mutationEpoch: mutationEpoch, pinScope: pinScope,
                              bookmarks: decorate(bookmarks), pins: decorate(pins))
        try checkTicket()
        _ = try result.encoded()
        return result
    }

    func encoded() throws -> Data {
        let data = try JSONEncoder().encode(self)
        guard data.count <= 1024 * 1024 + 16 * 1024 else {
            throw OmniboxNativeQueryError.unavailable
        }
        return data
    }
}

enum OmniboxNativeSnapshotReader {
    struct Limits: Sendable {
        var candidatesPerKind = 1024
        var bytesPerKind = 512 * 1024
        var batchSize = 64
    }

    /// Where the bookmark half comes from: the legacy rows of the context,
    /// or the core's bookmarks of the owner (`OmniboxBookmarkSource`; nil
    /// while not loaded).
    enum BookmarkInput {
        case legacy
        case core([BookmarkRecord]?)
    }

    static func read(context: ModelContext, profileID: String, spaceID: String,
                     pinScope: PinnedTabScope, epoch: UInt64, ticket: OmniboxQueryTicket,
                     limits: Limits = Limits(), bookmarkInput: BookmarkInput = .legacy) throws -> OmniboxNativeSearchSnapshot {
        let bookmarks: OmniboxNativeKindSnapshot
        switch bookmarkInput {
        case .legacy:
            bookmarks = try readKind(.bookmark, context: context, profileID: profileID, spaceID: spaceID,
                                     pinScope: pinScope, ticket: ticket, limits: limits)
        case .core(let rows):
            bookmarks = try readBookmarks(rows, ticket: ticket, limits: limits)
        }
        let pins = try readKind(.pin, context: context, profileID: profileID, spaceID: spaceID,
                               pinScope: pinScope, ticket: ticket, limits: limits)
        return OmniboxNativeSearchSnapshot(mutationEpoch: String(epoch), pinScope: pinScope.rawValue,
                                          bookmarks: bookmarks, pins: pins)
    }

    /// The bookmark half from the core's bookmarks of one owner, with the
    /// budgets of `readKind`: unavailable while not loaded.
    static func readBookmarks(_ rows: [BookmarkRecord]?, ticket: OmniboxQueryTicket,
                              limits: Limits = Limits()) throws -> OmniboxNativeKindSnapshot {
        try readEntities(rows.map { $0.compactMap(bookmarkEntity) }, ticket: ticket, limits: limits)
    }

    /// One kind from entities made outside the store (the core's bookmarks
    /// and Pins), with the budgets of `readKind`: unavailable while not loaded.
    static func readEntities(_ candidates: [OmniboxNativeEntity]?, ticket: OmniboxQueryTicket,
                             limits: Limits = Limits()) throws -> OmniboxNativeKindSnapshot {
        guard let rows = candidates, limits.candidatesPerKind > 0, limits.bytesPerKind > 0, limits.batchSize > 0 else {
            return .init(status: .unavailable, entities: [])
        }
        let encoder = JSONEncoder()
        var bytes = try encoder.encode(OmniboxNativeKindSnapshot(status: .complete, entities: [])).count
        guard bytes <= limits.bytesPerKind else {
            return .init(status: .limitExceeded, entities: [])
        }
        var entities: [OmniboxNativeEntity] = []
        var identifiers = Set<String>()
        for entity in rows {
            try check(ticket)
            guard entities.count < limits.candidatesPerKind else {
                return .init(status: .limitExceeded, entities: [])
            }
            guard entity.entityID.utf8.count <= limits.bytesPerKind,
                  entity.title.utf8.count <= limits.bytesPerKind, entity.url.utf8.count <= limits.bytesPerKind else {
                return .init(status: .limitExceeded, entities: [])
            }
            guard identifiers.insert(entity.entityID).inserted else {
                return .init(status: .unavailable, entities: [])
            }
            bytes += try encoder.encode(entity).count + (entities.isEmpty ? 0 : 1)
            guard bytes <= limits.bytesPerKind else {
                return .init(status: .limitExceeded, entities: [])
            }
            entities.append(entity)
        }
        try check(ticket)
        return .init(status: .complete, entities: entities)
    }

    /// A bookmark selection against the core's bookmarks of the owner: the
    /// row by ID, with the title and URL that the snapshot showed.
    static func validateBookmark(_ expected: OmniboxNativeEntity, rows: [BookmarkRecord]?) -> OmniboxNativeEntity? {
        guard expected.kind == .bookmark, !expected.entityID.isEmpty,
              let matches = rows?.filter({ $0.id == expected.entityID }), matches.count == 1,
              let actual = bookmarkEntity(matches[0]),
              actual.title == expected.title, actual.url == expected.url else { return nil }
        return actual
    }

    /// A Pin selection against the core's Pins that the place shows: the
    /// candidate by ID, with the title and URL that the snapshot showed.
    static func validatePin(_ expected: OmniboxNativeEntity, entities: [OmniboxNativeEntity]?) -> OmniboxNativeEntity? {
        guard expected.kind == .pin, !expected.entityID.isEmpty,
              let matches = entities?.filter({ $0.entityID == expected.entityID }), matches.count == 1,
              matches[0].title == expected.title, matches[0].url == expected.url else { return nil }
        return matches[0]
    }

    /// One of the core's Pin units as the omnibox offers it, by the legacy
    /// rules (`entity`, `pinnedSplit`): a unit once, by its first member in
    /// sidebar order, every page an http or https page with a host, else left
    /// out; a split's panes titled by the Pin or else by the host.
    /// A solo Pin carries its custom icon as the dev line's reader does
    /// (`af07637b`); a pinned split carries none.
    static func pinEntity(id: String, title: String, url: String, panes: [(title: String, url: String)],
                          lastSeen: Date?, icon: String? = nil) -> OmniboxNativeEntity? {
        guard !id.isEmpty, let first = URL(string: url), isEntityURL(first) else { return nil }
        guard panes.count >= 2 else {
            return OmniboxNativeEntity(kind: .pin, entityID: id, title: title, url: first.absoluteString,
                                       lastSeen: lastSeen?.timeIntervalSince1970, customIcon: customIcon(icon))
        }
        let urls = panes.compactMap { URL(string: $0.url) }
        guard urls.count == panes.count, (2...4).contains(urls.count), urls.allSatisfy(isEntityURL) else { return nil }
        let split = zip(panes, urls).map { pane, url in
            OmniboxNativePane(title: paneTitle(pane.title, url: url), url: url.absoluteString)
        }
        return OmniboxNativeEntity(kind: .pin, entityID: id,
                                   title: split.map(\.title).joined(separator: OmniboxNativePane.titleSeparator),
                                   url: first.absoluteString, lastSeen: lastSeen?.timeIntervalSince1970, panes: split)
    }

    /// One of the core's bookmarks as the omnibox offers it, by the legacy
    /// rules (`entity`, `bookmarkSplit`): an http or https page with a host;
    /// a split of two to four panes whose every page is one, else left out.
    static func bookmarkEntity(_ row: BookmarkRecord) -> OmniboxNativeEntity? {
        guard !row.id.isEmpty, !row.isFolder, let url = URL(string: row.url), isEntityURL(url) else { return nil }
        let lastSeen = row.lastSeen?.timeIntervalSince1970
        guard let secondaryRaw = row.secondaryUrl, !secondaryRaw.isEmpty else {
            return OmniboxNativeEntity(kind: .bookmark, entityID: row.id, title: row.displayTitle,
                                       url: url.absoluteString, lastSeen: lastSeen, customIcon: customIcon(row.icon))
        }
        guard let secondary = URL(string: secondaryRaw) else { return nil }
        var urls: [URL] = [url, secondary]
        var titles: [String?] = [row.displayTitle, row.secondaryTitle]
        for extra in row.extraPanes {
            guard let paneURL = URL(string: extra.url) else { return nil }
            urls.append(paneURL)
            titles.append(extra.title)
        }
        guard urls.count <= 4, urls.allSatisfy(isEntityURL) else { return nil }
        let panes = zip(urls, titles).map { url, title in
            OmniboxNativePane(title: paneTitle(title, url: url), url: url.absoluteString)
        }
        return OmniboxNativeEntity(kind: .bookmark, entityID: row.id,
                                   title: panes.map(\.title).joined(separator: OmniboxNativePane.titleSeparator),
                                   url: url.absoluteString, lastSeen: lastSeen, panes: panes,
                                   customIcon: customIcon(row.icon))
    }

    /// The icon the NTP may show for an entity: a picker value (`phi:` or
    /// `emoji:`) of at most 128 bytes, as the dev line's reader filters it.
    static func customIcon(_ icon: String?) -> String? {
        guard let icon, icon.utf8.count <= 128, icon.hasPrefix("phi:") || icon.hasPrefix("emoji:") else { return nil }
        return icon
    }

    // Call inside the same FIFO selection job that waits for synchronous dispatch.
    // Runtime metadata is intentionally re-resolved by the caller on MainActor.
    static func validate(_ expected: OmniboxNativeEntity, expectedEpoch: String,
                         expectedPinScope: String, context: ModelContext, profileID: String,
                         spaceID: String, pinScope: PinnedTabScope, epoch: UInt64,
                         ticket: OmniboxQueryTicket) throws -> OmniboxNativeEntity {
        try check(ticket)
        // Judged per entity: unrelated writes since the read keep a row valid.
        guard expectedPinScope == pinScope.rawValue,
              !expected.entityID.isEmpty else {
            AppLogDebug("[OmniboxNative] validate failed: pinScope expected=\(expectedPinScope) actual=\(pinScope.rawValue)")
            throw OmniboxNativeQueryError.unavailable
        }
        var query = descriptor(expected.kind, profileID: profileID, spaceID: spaceID,
                               pinScope: pinScope, entityID: expected.entityID)
        query.fetchLimit = 2
        let rows = try context.fetch(query)
        guard rows.count == 1, let row = rows.first,
              let actual = try entity(row, kind: expected.kind, context: context,
                                      profileID: profileID, spaceID: spaceID, pinScope: pinScope),
              actual.title == expected.title, actual.url == expected.url else {
            AppLogDebug("[OmniboxNative] validate failed kind=\(expected.kind.rawValue) rows=\(rows.count) " +
                "scope=\(pinScope.rawValue)")
            throw OmniboxNativeQueryError.unavailable
        }
        try check(ticket)
        return actual
    }

    private static func entity(_ row: TabDataModel, kind: OmniboxNativeEntityKind,
                               context: ModelContext, profileID: String, spaceID: String,
                               pinScope: PinnedTabScope) throws -> OmniboxNativeEntity? {
        guard !row.guid.isEmpty, isEntityURL(row.url) else { return nil }
        let split: Split?
        do {
            switch kind {
            case .bookmark:
                split = try bookmarkSplit(row)
            case .pin:
                split = try pinnedSplit(row, context: context, profileID: profileID,
                                        spaceID: spaceID, pinScope: pinScope)
            }
        } catch SplitError.skip {
            return nil
        }
        let icon = customIcon(row.icon)
        guard let split else {
            return OmniboxNativeEntity(kind: kind, entityID: row.guid, title: displayTitle(row),
                url: row.url.absoluteString, lastSeen: row.lastSeen?.timeIntervalSince1970, customIcon: icon)
        }
        return OmniboxNativeEntity(kind: kind, entityID: row.guid,
            title: split.panes.map(\.title).joined(separator: OmniboxNativePane.titleSeparator),
            url: row.url.absoluteString, lastSeen: split.lastSeen?.timeIntervalSince1970,
            panes: split.panes, customIcon: kind == .bookmark ? icon : nil)
    }

    private struct Split {
        let panes: [OmniboxNativePane]
        let lastSeen: Date?
    }

    /// Leaves out one row: a damaged split, or a member that is not the first.
    private enum SplitError: Error { case skip }

    private struct ExtraPane: Decodable {
        let url: String
        let title: String?
    }

    /// Nil for a single page. Mirrors `BookmarkModel.splitPanes`.
    private static func bookmarkSplit(_ row: TabDataModel) throws -> Split? {
        guard let secondary = row.secondaryUrl, !secondary.absoluteString.isEmpty else { return nil }
        // Undecodable extra panes read as none, as in `SplitPaneColumnCoding`.
        let extras = row.splitExtraPanes
            .flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONDecoder().decode([ExtraPane].self, from: $0) } ?? []
        var urls = [row.url, secondary]
        var titles: [String?] = [displayTitle(row), row.secondaryTitle]
        for extra in extras {
            guard let url = URL(string: extra.url) else { throw SplitError.skip }
            urls.append(url)
            titles.append(extra.title)
        }
        guard urls.count <= 4, urls.allSatisfy(isEntityURL) else { throw SplitError.skip }
        let panes = zip(urls, titles).map { url, title in
            OmniboxNativePane(title: paneTitle(title, url: url), url: url.absoluteString)
        }
        return Split(panes: panes, lastSeen: row.lastSeen)
    }

    /// Nil for a solo pin. A pinned split is offered once, by its first member in
    /// sidebar order; the other members are skipped. Membership follows
    /// `BrowserState.pinnedSplitDBGuids`, reading persisted links only.
    private static func pinnedSplit(_ row: TabDataModel, context: ModelContext, profileID: String,
                                    spaceID: String, pinScope: PinnedTabScope) throws -> Split? {
        func pins(partnerID: String? = nil, entityID: String? = nil) throws -> [TabDataModel] {
            try context.fetch(descriptor(.pin, profileID: profileID, spaceID: spaceID, pinScope: pinScope,
                                         partnerID: partnerID, entityID: entityID))
        }
        var members = paneGuids(row.splitPaneGuids)
        if members.isEmpty {
            // A half-written list may be missing from this row.
            members = try context.fetch(paneListDescriptor(profileID: profileID, spaceID: spaceID,
                                                           pinScope: pinScope))
                .map { paneGuids($0.splitPaneGuids) }
                .first { $0.contains(row.guid) } ?? []
        }
        if members.isEmpty {
            if let partner = row.splitPartnerGuid, !partner.isEmpty {
                members = [row.guid, partner]
            } else if let incoming = try pins(partnerID: row.guid).first {
                members = [row.guid, incoming.guid]
            }
        }
        guard !members.isEmpty else { return nil }
        var seen = Set<String>()
        members = members.filter { seen.insert($0).inserted }
        guard (2...4).contains(members.count), members.contains(row.guid) else { throw SplitError.skip }
        var rows: [TabDataModel] = []
        for guid in members {
            let found = guid == row.guid ? [row] : try pins(entityID: guid)
            guard found.count == 1, let member = found.first else { throw SplitError.skip }
            rows.append(member)
        }
        rows.sort { ($0.index, $0.guid) < ($1.index, $1.guid) }
        guard rows.first?.guid == row.guid else { throw SplitError.skip }
        guard rows.allSatisfy({ isEntityURL($0.url) }) else { throw SplitError.skip }
        let panes = rows.map {
            OmniboxNativePane(title: paneTitle(displayTitle($0), url: $0.url), url: $0.url.absoluteString)
        }
        return Split(panes: panes, lastSeen: rows.compactMap(\.lastSeen).max())
    }

    private static func paneGuids(_ text: String?) -> [String] {
        guard let data = text?.data(using: .utf8),
              let guids = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return guids.filter { !$0.isEmpty }
    }

    private static func displayTitle(_ row: TabDataModel) -> String {
        row.overrideTitle.flatMap { $0.isEmpty ? nil : $0 } ?? row.title
    }

    private static func paneTitle(_ title: String?, url: URL) -> String {
        guard let title, !title.isEmpty else { return url.host ?? url.absoluteString }
        return title
    }

    private static func isEntityURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return false }
        return url.host?.isEmpty == false
    }

    private static func readKind(_ kind: OmniboxNativeEntityKind, context: ModelContext,
                                 profileID: String, spaceID: String, pinScope: PinnedTabScope,
                                 ticket: OmniboxQueryTicket, limits: Limits) throws -> OmniboxNativeKindSnapshot {
        guard limits.candidatesPerKind > 0, limits.bytesPerKind > 0, limits.batchSize > 0 else {
            return .init(status: .unavailable, entities: [])
        }
        let encoder = JSONEncoder()
        var bytes = try encoder.encode(OmniboxNativeKindSnapshot(status: .complete, entities: [])).count
        guard bytes <= limits.bytesPerKind else {
            return .init(status: .limitExceeded, entities: [])
        }
        var entities: [OmniboxNativeEntity] = []
        var identifiers = Set<String>()
        var offset = 0
        while true {
            try check(ticket)
            var descriptor = descriptor(kind, profileID: profileID, spaceID: spaceID, pinScope: pinScope)
            descriptor.fetchOffset = offset
            descriptor.fetchLimit = limits.batchSize
            let rows: [TabDataModel]
            do {
                rows = try context.fetch(descriptor)
            } catch {
                return .init(status: .unavailable, entities: [])
            }
            for row in rows {
                try check(ticket)
                let candidate: OmniboxNativeEntity?
                do {
                    candidate = try entity(row, kind: kind, context: context, profileID: profileID,
                                           spaceID: spaceID, pinScope: pinScope)
                } catch {
                    return .init(status: .unavailable, entities: [])
                }
                guard let entity = candidate else { continue }
                guard entities.count < limits.candidatesPerKind else {
                    return .init(status: .limitExceeded, entities: [])
                }
                guard entity.entityID.utf8.count <= limits.bytesPerKind,
                      entity.title.utf8.count <= limits.bytesPerKind, entity.url.utf8.count <= limits.bytesPerKind else {
                    return .init(status: .limitExceeded, entities: [])
                }
                guard identifiers.insert(row.guid).inserted else {
                    return .init(status: .unavailable, entities: [])
                }
                bytes += try encoder.encode(entity).count + (entities.isEmpty ? 0 : 1)
                guard bytes <= limits.bytesPerKind else {
                    return .init(status: .limitExceeded, entities: [])
                }
                entities.append(entity)
            }
            if rows.count < limits.batchSize { break }
            offset += rows.count
        }
        try check(ticket)
        return .init(status: .complete, entities: entities)
    }

    private static func check(_ ticket: OmniboxQueryTicket) throws {
        if let error = ticket.failure(atUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds) {
            throw error
        }
    }

    private static func descriptor(_ kind: OmniboxNativeEntityKind, profileID: String,
                                   spaceID: String, pinScope: PinnedTabScope,
                                   partnerID: String? = nil, entityID: String? = nil) -> FetchDescriptor<TabDataModel> {
        let rawType = kind == .bookmark ? TabDataType.bookmark.rawValue : TabDataType.pinnedTab.rawValue
        let selectedID = entityID ?? ""
        let predicate: Predicate<TabDataModel>
        if kind == .bookmark {
            predicate = #Predicate<TabDataModel> {
                $0.type == rawType && $0.profile?.profileId == profileID && $0.spaceId == spaceID
                && (selectedID.isEmpty || $0.guid == selectedID)
            }
        } else {
            switch pinScope {
            case .space:
                predicate = #Predicate<TabDataModel> {
                    $0.type == rawType && ($0.profileId == profileID || $0.profile?.profileId == profileID)
                    && $0.spaceId == spaceID && (partnerID == nil || $0.splitPartnerGuid == partnerID)
                    && (selectedID.isEmpty || $0.guid == selectedID)
                }
            case .profile:
                predicate = #Predicate<TabDataModel> {
                    $0.type == rawType && ($0.profileId == profileID || $0.profile?.profileId == profileID)
                    && $0.spaceId == nil && (partnerID == nil || $0.splitPartnerGuid == partnerID)
                    && (selectedID.isEmpty || $0.guid == selectedID)
                }
            case .app:
                predicate = #Predicate<TabDataModel> {
                    $0.type == rawType && $0.profileId == nil && $0.spaceId == nil
                    && (partnerID == nil || $0.splitPartnerGuid == partnerID)
                    && (selectedID.isEmpty || $0.guid == selectedID)
                }
            }
        }
        return FetchDescriptor(predicate: predicate, sortBy: [SortDescriptor(\.guid), SortDescriptor(\.createdDate)])
    }

    /// Pins of the scope that carry a split pane list.
    private static func paneListDescriptor(profileID: String, spaceID: String,
                                           pinScope: PinnedTabScope) -> FetchDescriptor<TabDataModel> {
        let rawType = TabDataType.pinnedTab.rawValue
        let predicate: Predicate<TabDataModel>
        switch pinScope {
        case .space:
            predicate = #Predicate<TabDataModel> {
                $0.type == rawType && ($0.profileId == profileID || $0.profile?.profileId == profileID)
                && $0.spaceId == spaceID && $0.splitPaneGuids != nil
            }
        case .profile:
            predicate = #Predicate<TabDataModel> {
                $0.type == rawType && ($0.profileId == profileID || $0.profile?.profileId == profileID)
                && $0.spaceId == nil && $0.splitPaneGuids != nil
            }
        case .app:
            let absent: String? = nil
            predicate = #Predicate<TabDataModel> {
                $0.type == rawType && $0.profileId == absent && $0.spaceId == absent && $0.splitPaneGuids != absent
            }
        }
        return FetchDescriptor(predicate: predicate, sortBy: [SortDescriptor(\.guid)])
    }
}

/// The omnibox's bookmarks (docs/phi-data-core.md, "The Bookmarks family"): a thread-safe copy of the
/// bookmarks that the core's bookmark adapter delivered, by owner, replaced on
/// the main thread at each delivery, with an epoch that advances at each
/// replacement. The omnibox's admitted FIFO jobs read it without the main
/// actor; nil bookmarks: not loaded. Every build sets it (`Account.localStorage`);
/// the legacy row reader stays for the harnesses and as the M6 reference.
final class OmniboxBookmarkSource: @unchecked Sendable {
    /// Posted with the source as its object after each replacement; the
    /// omnibox's sessions read their snapshot again, as after a write of the
    /// legacy store (`LocalStore.omniboxNativeDataWillChangeNotification`).
    static let didReplaceNotification = Notification.Name("OmniboxBookmarkSource.didReplace")

    private let lock = NSLock()
    private var epoch: UInt64 = 0
    private var bookmarks: [BookmarkOwner: [BookmarkRecord]]?

    /// Replaces the copy with the bookmarks (not the folders) of every tree,
    /// each owner's sorted by ID; nil while the trees are not loaded.
    func replace(_ trees: [BookmarkOwner: BookmarkTree]?) {
        let next = trees?.mapValues { tree in tree.rows.filter { !$0.isFolder }.sorted { $0.id < $1.id } }
        lock.withLock {
            epoch &+= 1
            bookmarks = next
        }
        NotificationCenter.default.post(name: Self.didReplaceNotification, object: self)
    }

    /// The epoch and one owner's bookmarks (nil while not loaded; an owner
    /// without a tree has none).
    func read(_ owner: BookmarkOwner) -> (epoch: UInt64, bookmarks: [BookmarkRecord]?) {
        lock.withLock { (epoch, bookmarks.map { $0[owner] ?? [] }) }
    }
}

/// The omnibox's Pins (step P2): the
/// core's Pins that a place shows, with the scope, as candidates of the
/// omnibox, from the Pin adapter's copy (`DataCorePinSearchSource`), which is
/// replaced on the main thread at each delivery with an epoch that advances
/// at each replacement. The omnibox's admitted FIFO jobs read it without the
/// main actor. Every build sets it (`Account.localStorage`).
final class OmniboxPinSource: @unchecked Sendable {
    /// Posted with the source as its object after each replacement.
    static let didReplaceNotification = Notification.Name("OmniboxPinSource.didReplace")

    struct Read: Sendable {
        let epoch: UInt64
        /// The Pin scope's raw value; nil while not loaded.
        let scope: String?
        /// Nil while not loaded.
        let entities: [OmniboxNativeEntity]?
    }

    private let reader: @Sendable (_ profileID: String, _ spaceID: String) -> Read

    init(reader: @escaping @Sendable (_ profileID: String, _ spaceID: String) -> Read) {
        self.reader = reader
    }

    func read(profileID: String, spaceID: String) -> Read {
        reader(profileID, spaceID)
    }

    /// Tells the windows' omnibox sessions to read again.
    func didReplace() {
        NotificationCenter.default.post(name: Self.didReplaceNotification, object: self)
    }
}
