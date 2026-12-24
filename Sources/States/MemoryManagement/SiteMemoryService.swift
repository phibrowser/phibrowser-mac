// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PostHog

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
        NotificationCenter.default.post(name: .siteMemoryCollectionDidChange, object: nil)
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

/// Phi Memory collection for a whole browser profile, kept with the per-site
/// switches in `site_memory.json`. Lexington reads it through
/// `getProfileInfo().memoryCollectionEnabled` and re-reads it on
/// `memory.profileCollectionChanged` (phi-ai
/// docs/contracts/memory-profile-collection-switch.md). Every unknown state
/// reads as off: missing collection is acceptable, collecting against the
/// switch is not.
extension Notification.Name {
    /// Posted after a site or whole-profile memory collection switch changes.
    static let siteMemoryCollectionDidChange = Notification.Name("SiteMemoryCollectionDidChange")
}

enum ProfileMemoryCollection {
    static let changedMessageType = "memory.profileCollectionChanged"

    @MainActor
    static func isEnabled(profileID: String) -> Bool {
        (try? SiteMemoryService.currentAccount().settings
            .profileCollectionEnabled(profileID: profileID)) ?? false
    }

    @MainActor
    static func setEnabled(_ enabled: Bool, profileID: String) {
        do {
            try setEnabled(enabled, profileID: profileID, service: SiteMemoryService.currentAccount())
        } catch {
            AppLogWarn("[ProfileMemory] failed to turn collection \(enabled ? "on" : "off") for \(profileID): \(error)")
        }
    }

    @MainActor
    static func setEnabled(_ enabled: Bool, profileID: String, service: SiteMemoryService) throws {
        defer { notifyChanged(profileIDs: [profileID]) }
        try service.settings.setProfileCollectionEnabled(enabled, profileID: profileID)
        NotificationCenter.default.post(name: .siteMemoryCollectionDidChange, object: nil)
        PostHogSDK.shared.capture("profile_memory_collection_toggled", properties: ["enabled": enabled])
        AppLogInfo("[ProfileMemory] collection \(enabled ? "on" : "off") for \(profileID)")
    }

    /// Tells Lexington in each profile to re-read the switch. The message
    /// carries no state and goes to Lexington only.
    @MainActor
    static func notifyChanged(profileIDs: [String]) {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else { return }
        for profileID in profileIDs {
            guard let data = try? JSONEncoder().encode(["profileId": profileID]) else { continue }
            _ = bridge.sendMessageToExtension(
                withId: ServiceBrokerExtensionProtocol.allowedCanaryLexingtonExtensionID,
                profileId: profileID,
                type: changedMessageType,
                payload: String(decoding: data, as: UTF8.self))
        }
    }
}
