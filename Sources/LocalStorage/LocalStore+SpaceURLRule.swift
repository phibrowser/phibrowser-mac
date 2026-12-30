// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import SwiftData

extension LocalStore {

    /// Stable persisted target for URL rules that open matches in an
    /// ephemeral Kiosk window instead of a Space. This is a wire value shared
    /// with Chromium's `phi::kKioskRuleTargetId`; it must never change after
    /// rules using it have been stored.
    static let kioskURLRuleTargetId = "__phi_kiosk__"

    /// Value-typed view of a URL rule that the app hands to the core's rule writer (`DataCoreRules`); the
    /// legacy store's own rule writers are removed on this branch (docs/phi-data-core.md, "The legacy
    /// store's writers").
    ///
    /// Each merge unit is Optional: nil literally means omitted (§4.3 item 4 / R-M3-4a-72). Omitted units
    /// cause no writes, stamps or pending-edit contribution even if the stored value differs. Supplied units
    /// are compared against current rows and equal values also write/stamp nothing (ruling 2). Content members
    /// share one timestamp and one `ContentUnit`; a host-only change remains a whole-group wire write.
    ///
    /// Nil content preserves host/pathPrefix/askBeforeRouting and their stamp; nil spaceId preserves target
    /// and targetUpdatedDate, including concurrent remote edits; nil sortOrder preserves existing position or
    /// appends new rows; nil createdDate preserves existing dates or uses Date() on insertion. Default id
    /// remains UUID().uuidString (omission remints it, R-M3-4a-13).
    ///
    /// Field-dirty callers (M5 / 8b-4) use the synthesized memberwise initializer; the trailing extension
    /// provides a flat convenience initializer.
    struct URLRuleDraft {
        /// Content group: host/pathPrefix/askBeforeRouting share `contentUpdatedDate` (R-M3-4a-48).
        /// Construction calls `normalizedRule`, one of the three §8.1 sites, so the stored unit is a
        /// normalization fixed point.
        struct ContentUnit: Equatable {
            var host: String
            var pathPrefix: String?
            var askBeforeRouting: Bool

            init(host: String, pathPrefix: String? = nil, askBeforeRouting: Bool = false) {
                let normalized = LocalStore.normalizedRule(host: host, pathPrefix: pathPrefix)
                self.host = normalized.host
                self.pathPrefix = normalized.pathPrefix
                self.askBeforeRouting = askBeforeRouting
            }
        }

        var id: String = UUID().uuidString
        var syncId: String?
        var content: ContentUnit?
        var spaceId: String?
        var sortOrder: Int?
        var createdDate: Date?
        var contentUpdatedDate: Date?

        /// Compatibility read for pre-Task 11 callers (SpaceManager's two optimistic pushes and
        /// URLRouterTests): absent content returns its default empty host. Task 11 / 8b-4 use the content unit
        /// directly.
        var host: String { content?.host ?? "" }

        /// Compatibility read (see `host`): nil content returns nil.
        var pathPrefix: String? { content?.pathPrefix }

        /// Compatibility read (see `host`): nil content returns false.
        var askBeforeRouting: Bool { content?.askBeforeRouting ?? false }
    }

    // MARK: - Normalization (§8.1 fixed-point function)

    // Internal static methods on LocalStore; §8.1 introduces no namespace. Called for local edits
    // (URLRuleDraft.ContentUnit.init), the rules editor and the legacy guest data migration.

    /// Idempotent: normalizedRule(normalizedRule(x)) == normalizedRule(x). Proof in §8.1; CASE U-6.
    static func normalizedRule(host: String, pathPrefix: String?)
        -> (host: String, pathPrefix: String?) {
        (host: normalizedHost(host), pathPrefix: normalizedPathPrefix(pathPrefix))
    }

    /// Host normalization (R-M3-4a-21 / §8.1). Scan the right edge once with one character set: separate
    /// dot-stripping and whitespace-trimming passes are not fixed points for alternating suffixes, and
    /// repeated passes need an unjustified bound.
    static func normalizedHost(_ raw: String) -> String {
        var s = Substring(raw).drop(while: { $0.isWhitespace || $0.isNewline })
        while let last = s.last, last.isWhitespace || last.isNewline || last == "." {
            s = s.dropLast()
        }
        return String(s).lowercased()
    }

    /// Path normalization (R-M3-4a-21 / §8.1). Preserve step order: stripping trailing slashes before decoding
    /// lets re-encoding restore them because slash is urlPathAllowed. Then /foo%2F normalizes to /foo/ while
    /// /foo/ becomes /foo; worse, /%2F becomes // then nil, silently broadening the rule. Slash and nil
    /// differ: nil matches any path, slash only the root (URLRouter.swift:80-86; phi_url_router.cc:64-78).
    ///
    /// Both the Swift URLRouter and C++ phi::PhiURLRouter compare against the percent-encoded canonical path,
    /// so stored prefixes must use that form regardless of user input.
    static func normalizedPathPrefix(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "/" { return "/" }                                          // 0
        guard !trimmed.isEmpty else { return nil }                                // 1
        var s = trimmed.hasPrefix("/") ? trimmed : "/" + trimmed                  // 2
        s = s.removingPercentEncoding ?? s                                        // 3
        s = s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? s  // 4
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }                  // 5
        return s                                                                  // 6
    }

}

extension LocalStore.URLRuleDraft {
    /// Flat convenience initializer supplying content and spaceId for Task 11's four construction sites and
    /// the agent router (SpaceURLRulesEditor.swift:143-149; AgentSpaceRouter+Management.swift:247-252,
    /// 308-311, 350-353). Nil spaceId supports older callers whose SpaceManager.setAllRules/setRules supplies
    /// the target. Field-dirty callers (M5 / 8b-4) use memberwise initialization directly.
    init(id: String = UUID().uuidString,
         host: String,
         pathPrefix: String? = nil,
         askBeforeRouting: Bool = false,
         spaceId: String? = nil,
         sortOrder: Int? = nil,
         createdDate: Date? = nil,
         syncId: String? = nil,
         contentUpdatedDate: Date? = nil) {
        self.init(id: id,
                  syncId: syncId,
                  content: ContentUnit(host: host,
                                       pathPrefix: pathPrefix,
                                       askBeforeRouting: askBeforeRouting),
                  spaceId: spaceId,
                  sortOrder: sortOrder,
                  createdDate: createdDate,
                  contentUpdatedDate: contentUpdatedDate)
    }
}
