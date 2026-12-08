// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

// Wire types of the Site Preview protocol. Mirror of Mirage's
// `src/site-preview/protocol.ts`; see Mirage `docs/site-preview.md`.

enum SitePreviewService: String, Decodable, CaseIterable {
    case gmail, notion, linear, googleCalendar
}

/// The Site Previews switches in Advanced settings: a master switch, one per
/// site, and one for the pinned tab dot of every site. All default to on.
enum SitePreviewSiteSettings {
    static let enabledKey = "sitePreview.enabled"
    static let showsDotKey = "sitePreview.showsDot"

    static func fetchesKey(_ service: SitePreviewService) -> String {
        "sitePreview.\(service.rawValue).fetches"
    }

    /// Sites whose data is queried at all: watched, polled, and shown on hover.
    static func fetchingServices(in defaults: UserDefaults) -> Set<SitePreviewService> {
        guard isEnabled(in: defaults) else { return [] }
        return Set(SitePreviewService.allCases.filter { isSiteOn($0, in: defaults) })
    }

    /// Turning every site off turns the master switch off too.
    static func syncMasterSwitchAfterSiteChange(in defaults: UserDefaults) {
        if allSitesOff(in: defaults) {
            defaults.set(false, forKey: enabledKey)
        }
    }

    /// Turning the master switch on while every site is off turns them all on,
    /// so it does not switch itself off again.
    static func syncSitesAfterMasterChange(in defaults: UserDefaults) {
        guard isEnabled(in: defaults), allSitesOff(in: defaults) else { return }
        for service in SitePreviewService.allCases {
            defaults.set(true, forKey: fetchesKey(service))
        }
    }

    private static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    private static func isSiteOn(_ service: SitePreviewService, in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: fetchesKey(service)) as? Bool ?? true
    }

    private static func allSitesOff(in defaults: UserDefaults) -> Bool {
        !SitePreviewService.allCases.contains { isSiteOn($0, in: defaults) }
    }

    static func showsDot(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: showsDotKey) as? Bool ?? true
    }
}

struct SitePreviewURLRule: Decodable, Equatable {
    let host: String
    let pathPrefix: String?

    func matches(_ url: URL) -> Bool {
        guard url.host?.lowercased() == host else { return false }
        guard let pathPrefix else { return true }
        return url.path.hasPrefix(pathPrefix)
    }
}

struct SitePreviewCapability: Decodable, Equatable {
    /// Nil for a service this build has no UI for.
    let service: SitePreviewService?
    let match: [SitePreviewURLRule]
    let sections: [String]

    private enum CodingKeys: String, CodingKey { case service, match, sections }

    init(service: SitePreviewService?, match: [SitePreviewURLRule], sections: [String]) {
        self.service = service
        self.match = match
        self.sections = sections
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        service = SitePreviewService(rawValue: try container.decode(String.self, forKey: .service))
        match = try container.decode([SitePreviewURLRule].self, forKey: .match)
        sections = try container.decode([String].self, forKey: .sections)
    }
}

struct SitePreviewCapabilities: Decodable, Equatable {
    let capabilitiesVersion: String
    let services: [SitePreviewCapability]

    func capability(for urlString: String) -> SitePreviewCapability? {
        guard let url = URL(string: urlString) else { return nil }
        return services.first { capability in
            capability.service != nil && capability.match.contains { $0.matches(url) }
        }
    }
}

struct SitePreviewDescribeResult: Decodable {
    let requestId: String
    let protocolVersion: Int
    let capabilitiesVersion: String
    let services: [SitePreviewCapability]
}

struct SitePreviewQueryResult: Decodable {
    let requestId: String
    let capabilitiesVersion: String
    let preview: SitePreview?
    let error: String?
}

enum SitePreviewImage: Decodable, Equatable {
    case emoji(String)
    case url(URL)
    case data(Data)

    private enum CodingKeys: String, CodingKey { case kind, value, url, dataUrl }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "emoji":
            self = .emoji(try container.decode(String.self, forKey: .value))
        case "url":
            self = .url(try container.decode(URL.self, forKey: .url))
        case "data":
            let dataURL = try container.decode(String.self, forKey: .dataUrl)
            guard let comma = dataURL.firstIndex(of: ","),
                  let data = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .dataUrl, in: container, debugDescription: "invalid data URL")
            }
            self = .data(data)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: container, debugDescription: "unknown image kind")
        }
    }
}

extension KeyedDecodingContainer {
    /// Images are decoration: the synthesized decoders of the preview models
    /// pick this overload, so one that cannot be read is dropped instead of
    /// failing the whole preview.
    func decodeIfPresent(_ type: SitePreviewImage.Type, forKey key: Key) throws -> SitePreviewImage? {
        try? decode(type, forKey: key)
    }
}

enum SitePreviewStatus: Decodable, Equatable {
    case ok
    case signedOut(signInURL: URL)
    case error

    private enum CodingKeys: String, CodingKey { case state, signInUrl }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .state) {
        case "ok":
            self = .ok
        case "signedOut":
            self = .signedOut(signInURL: try container.decode(URL.self, forKey: .signInUrl))
        default:
            self = .error
        }
    }
}

struct SitePreviewAccount: Decodable, Equatable {
    let key: String
    let email: String?
    let displayName: String?
    let avatar: SitePreviewImage?
    let matchesUrl: Bool

    var title: String { displayName ?? email ?? "" }
}

enum SitePreview: Decodable, Equatable {
    case gmail(GmailPreview)
    case notion(NotionPreview)
    case linear(LinearPreview)
    case googleCalendar(GoogleCalendarPreview)

    private enum CodingKeys: String, CodingKey { case service }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch SitePreviewService(rawValue: try container.decode(String.self, forKey: .service)) {
        case .gmail: self = .gmail(try GmailPreview(from: decoder))
        case .notion: self = .notion(try NotionPreview(from: decoder))
        case .linear: self = .linear(try LinearPreview(from: decoder))
        case .googleCalendar: self = .googleCalendar(try GoogleCalendarPreview(from: decoder))
        case nil:
            throw DecodingError.dataCorruptedError(
                forKey: .service, in: container, debugDescription: "unknown service")
        }
    }

    var status: SitePreviewStatus {
        switch self {
        case .gmail(let preview): preview.status
        case .notion(let preview): preview.status
        case .linear(let preview): preview.status
        case .googleCalendar(let preview): preview.status
        }
    }
}

// MARK: Gmail

struct GmailPreview: Decodable, Equatable {
    let status: SitePreviewStatus
    let accounts: [GmailAccountSection]
}

struct GmailAccountSection: Decodable, Equatable {
    let status: SitePreviewStatus
    let account: SitePreviewAccount
    let inboxUrl: URL
    let composeUrl: URL?
    let unreadCount: Int
    let messages: [GmailMessage]
}

struct GmailMessage: Decodable, Equatable, Identifiable {
    struct Sender: Decodable, Equatable {
        let name: String?
        let email: String
    }

    let id: String
    let subject: String
    let snippet: String
    let from: Sender
    let receivedAt: String
    /// Empty when the feed entry had no link.
    let url: String
}

// MARK: Notion

struct NotionPreview: Decodable, Equatable {
    let status: SitePreviewStatus
    let workspaces: [NotionWorkspaceSection]
}

struct NotionWorkspaceSection: Decodable, Equatable {
    struct Workspace: Decodable, Equatable {
        let id: String
        let name: String
        let icon: SitePreviewImage?
        let url: URL
    }

    let status: SitePreviewStatus
    let account: SitePreviewAccount
    let workspace: Workspace
    let newPageUrl: URL?
    let pages: [NotionPage]
}

struct NotionPage: Decodable, Equatable, Identifiable {
    enum Kind: String, Decodable {
        case page, database, other
    }

    let id: String
    let title: String
    let icon: SitePreviewImage?
    let kind: Kind
    let visitedAt: String
    let lastEditedAt: String?
    let url: URL
}

// MARK: Linear

struct LinearPreview: Decodable, Equatable {
    let status: SitePreviewStatus
    let workspaces: [LinearWorkspaceSection]
}

struct LinearWorkspaceSection: Decodable, Equatable {
    struct Organization: Decodable, Equatable {
        let id: String
        let name: String
        let urlKey: String
        let logo: SitePreviewImage?
    }

    struct IssueList: Decodable, Equatable {
        let issues: [LinearIssue]
        let url: URL
    }

    let status: SitePreviewStatus
    let account: SitePreviewAccount
    let organization: Organization
    let assigned: IssueList?
    let created: IssueList?
}

struct LinearIssue: Decodable, Equatable, Identifiable {
    struct State: Decodable, Equatable {
        enum Kind: String, Decodable {
            case triage, backlog, unstarted, started, completed, canceled
            /// A state type this build does not know; Linear adds them over time.
            case unknown

            init(from decoder: Decoder) throws {
                let rawValue = try decoder.singleValueContainer().decode(String.self)
                self = Kind(rawValue: rawValue) ?? .unknown
            }
        }

        let id: String
        let name: String
        let type: Kind
        let color: String
    }

    struct Team: Decodable, Equatable {
        let id: String
        let key: String
        let name: String
    }

    struct Project: Decodable, Equatable {
        let id: String
        let name: String
        let color: String?
    }

    struct Cycle: Decodable, Equatable {
        let number: Int
        let name: String?
    }

    struct Label: Decodable, Equatable {
        let id: String
        let name: String
        let color: String
    }

    let id: String
    let identifier: String
    let title: String
    let url: URL
    let state: State
    /// 0 none, 1 urgent, 2 high, 3 medium, 4 low.
    let priority: Int
    let team: Team
    let project: Project?
    let cycle: Cycle?
    let labels: [Label]
    /// "YYYY-MM-DD".
    let dueDate: String?
    let estimate: Double?
    let updatedAt: String
}

// MARK: Google Calendar

struct GoogleCalendarPreview: Decodable, Equatable {
    let status: SitePreviewStatus
    let accounts: [GoogleCalendarAccountSection]
}

struct GoogleCalendarAccountSection: Decodable, Equatable {
    let status: SitePreviewStatus
    let account: SitePreviewAccount
    let calendarUrl: URL
    let newEventUrl: URL?
    /// Timed events that have not ended, by start time.
    let events: [GoogleCalendarEvent]
}

struct GoogleCalendarEvent: Decodable, Equatable, Identifiable {
    let id: String
    let title: String
    let start: String
    let end: String
    /// "#rrggbb".
    let color: String?
    let url: URL
}

enum SitePreviewDate {
    /// Parses the protocol's ISO 8601 timestamps, with or without fractions.
    static func parse(_ string: String?) -> Date? {
        guard let string, !string.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }
}

/// What a sidebar bookmark's subtitle reports about its site: unread mail
/// received in the last hour (or older unread mail), Linear issues updated in
/// it, or Calendar events starting in the next one. Nil when there is nothing
/// to report.
enum SitePreviewActivity: Equatable {
    case recentUnreadMail(Int)
    /// Unread mail, none of it received in the last hour.
    case olderUnreadMail
    case recentlyUpdatedIssues(Int)
    case upcomingEvents(Int)

    static let window: TimeInterval = 3600

    init?(_ preview: SitePreview?, now: Date) {
        let since = now.addingTimeInterval(-Self.window)
        switch preview {
        case .gmail(let gmail):
            let accounts = gmail.accounts.filter { $0.status == .ok }
            let count = accounts
                .flatMap(\.messages)
                .filter { SitePreviewDate.parse($0.receivedAt).map { $0 >= since } ?? false }
                .count
            if count > 0 {
                self = .recentUnreadMail(count)
            } else if accounts.contains(where: { $0.unreadCount > 0 }) {
                self = .olderUnreadMail
            } else {
                return nil
            }
        case .linear(let linear):
            let issues = linear.workspaces
                .filter { $0.status == .ok }
                .flatMap { ($0.assigned?.issues ?? []) + ($0.created?.issues ?? []) }
            let updatedIDs = Set(issues.filter {
                SitePreviewDate.parse($0.updatedAt).map { $0 >= since } ?? false
            }.map(\.id))
            guard !updatedIDs.isEmpty else { return nil }
            self = .recentlyUpdatedIssues(updatedIDs.count)
        case .googleCalendar(let calendar):
            let until = now.addingTimeInterval(Self.window)
            let count = calendar.accounts
                .filter { $0.status == .ok }
                .flatMap(\.events)
                .filter { SitePreviewDate.parse($0.start).map { $0 >= now && $0 < until } ?? false }
                .count
            guard count > 0 else { return nil }
            self = .upcomingEvents(count)
        case .notion, nil:
            return nil
        }
    }
}
