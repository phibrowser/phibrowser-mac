// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import SwiftData

// `PinnedTabScope` lives in `PinStore.swift`, which the hostless tests compile.

enum LocalStoreWriteError: LocalizedError, Equatable {
    case storeUnavailable
    case migrationInFlight
    case targetNotWritable
    /// A writer job changed rows of an account whose store is the data
    /// core's; nothing was written (`LocalStoreActor.refuseWrites`).
    case legacyStoreRetired

    var errorDescription: String? {
        switch self {
        case .targetNotWritable, .legacyStoreRetired:
            return nil
        case .storeUnavailable:
            return NSLocalizedString("localData.pinnedTabScope.unavailableError", value: "Local browser data is unavailable.",
                comment: "Pinned-tab scope migration error when the local store cannot be opened"
            )
        case .migrationInFlight:
            return NSLocalizedString("localData.pinnedTabScope.migrationInFlightError", value: "The pinned tab scope can\u{2019}t be changed while a migration from another browser is running. Try again when it has finished.",
                comment: "Pinned-tab scope migration error when a browser migration is in flight"
            )
        }
    }
}

extension LocalStore {
    /// The legacy Pin scope row, which the omnibox's legacy fallback reads
    /// (docs/phi-data-core.md, "The legacy store's writers").
    func pinnedTabScope(in context: ModelContext) throws -> PinnedTabScope {
        let settings = try browserDataSettings(in: context, createIfNeeded: false)
        return settings.flatMap { PinnedTabScope(rawValue: $0.pinnedTabScopeRawValue) } ?? .profile
    }

    private func browserDataSettings(
        in context: ModelContext,
        createIfNeeded: Bool
    ) throws -> BrowserDataSettingsModel? {
        let singletonId = BrowserDataSettingsModel.singletonId
        let descriptor = FetchDescriptor<BrowserDataSettingsModel>(
            predicate: #Predicate { $0.id == singletonId }
        )
        if let settings = try context.fetch(descriptor).first {
            return settings
        }
        guard createIfNeeded else { return nil }
        let settings = BrowserDataSettingsModel()
        context.insert(settings)
        return settings
    }
}
