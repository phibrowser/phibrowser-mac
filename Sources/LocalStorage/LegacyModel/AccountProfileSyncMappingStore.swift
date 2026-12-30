// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// Account-scoped persistence of the local-profile-id -> global profile UUID
/// mapping, stored as one codable dictionary in AccountUserDefaults. The legacy
/// key layer's mapping (`sync.profileGlobalUuids`), kept as legacy data
/// (docs/phi-data-core.md, "The removal of the legacy layers"); its protocol
/// went with the legacy key layer.
final class AccountProfileSyncMappingStore {
    static let defaultsKey = "sync.profileGlobalUuids"
    private let defaults: AccountUserDefaults

    init(defaults: AccountUserDefaults) {
        self.defaults = defaults
    }

    func globalUuid(forProfileId profileId: String) -> String? { allMappings()[profileId] }

    func setGlobalUuid(_ uuid: String, forProfileId profileId: String) -> Bool {
        var map = allMappings()
        map[profileId] = uuid
        return defaults.set(map, forCodableKey: Self.defaultsKey)
    }

    func allMappings() -> [String: String] {
        defaults.codableValue(forKey: Self.defaultsKey) ?? [:]
    }

    func removeMapping(forProfileId profileId: String) {
        var map = allMappings()
        guard map.removeValue(forKey: profileId) != nil else { return }
        defaults.set(map, forCodableKey: Self.defaultsKey)
    }

    func removeAllMappings() {
        defaults.set([String: String](), forCodableKey: Self.defaultsKey)
    }
}
