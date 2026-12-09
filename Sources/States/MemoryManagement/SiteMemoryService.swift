// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

struct SiteMemoryRemovalScope: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case host
        case site
        case profile
    }

    let kind: Kind
    let host: String?
    let site: String?
    let profiles: [String]?
    let purge: Bool?

    init(host: String, includeSubdomains: Bool) {
        kind = includeSubdomains ? .site : .host
        self.host = includeSubdomains ? nil : host
        site = includeSubdomains ? host : nil
        profiles = nil
        purge = nil
    }

    init(profileID: String) {
        kind = .profile
        host = nil
        site = nil
        profiles = [profileID]
        purge = true
    }
}

struct SiteMemoryRemovalRequest: Encodable, Sendable {
    let scope: SiteMemoryRemovalScope
    let dryRun = false
}

/// The per-table `deleted` / `updated` counts are not decoded: phi-memory
/// renames them as its storage evolves, and no caller reads them.
struct SiteMemoryRemovalResult: Decodable, Sendable {
    let ok: Bool
    let dryRun: Bool
    let scope: SiteMemoryRemovalScope
}

struct SiteMemoryService: Sendable {
    let accountID: String
    let settings: SiteMemorySettingsStore

    @MainActor
    static func currentAccount() throws -> SiteMemoryService {
        guard let account = AccountController.shared.account else {
            throw SiteMemoryError.accountUnavailable
        }
        let root = account.userDataStorage
        return SiteMemoryService(accountID: account.userID, settings: SiteMemorySettingsStore(
            fileURL: root.appendingPathComponent("defaults/site_memory.json")))
    }

    func collectionEnabled(for host: String, profileID: String) throws -> Bool {
        try settings.collectionEnabled(for: host, profileID: profileID)
    }

    func setCollectionEnabled(_ enabled: Bool, for host: String, profileID: String) throws {
        try settings.setCollectionEnabled(enabled, for: host, profileID: profileID)
    }

    /// Deletes server memory only. The capture owner must fence its pending
    /// events before calling this and invalidate its read cache after success.
    /// Uses UDS unless Sentinel explicitly selects legacy local HTTP.
    func removeMemories(
        for host: String, profileID: String, includeSubdomains: Bool = false
    ) async throws -> SiteMemoryRemovalResult {
        try await ServiceBrokerExtensionProtocol.shared.removeSiteMemories(
            host: host, profileID: profileID, accountID: accountID, includeSubdomains: includeSubdomains)
    }

    /// Purges a deleted browser profile's memory, state and partition row.
    func removeProfileMemories(profileID: String) async throws -> SiteMemoryRemovalResult {
        try await ServiceBrokerExtensionProtocol.shared.removeProfileMemories(
            profileID: profileID, accountID: accountID)
    }
}
