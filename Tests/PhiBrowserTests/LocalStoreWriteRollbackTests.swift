// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import SwiftData
import XCTest
@testable import Phi

/// Failure path for LocalStoreActor.perform(_:).
/// LocalStoreActor is a ModelActor with one shared modelContext for all process-wide
/// background writes. performBackgroundWrite, AndWait, and AndWaitThrowing all reach
/// it through the same FIFO queue. Context state after a failure therefore affects
/// every subsequent write, not just the failed operation.
@MainActor
final class LocalStoreWriteRollbackTests: XCTestCase {
    func testAFailedWriteDoesNotPoisonTheNextWrite() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }

        let schema = Schema([TabArchivePreferenceModel.self, BrowserDataSettingsModel.self])
        func openContainer(allowsPreferenceWrites: Bool) throws -> ModelContainer {
            let preferences = ModelConfiguration("Preferences", schema: Schema([TabArchivePreferenceModel.self]),
                url: directory.appendingPathComponent("preferences.sqlite"), allowsSave: allowsPreferenceWrites)
            let settings = ModelConfiguration("Settings", schema: Schema([BrowserDataSettingsModel.self]),
                url: directory.appendingPathComponent("settings.sqlite"))
            return try ModelContainer(for: schema, configurations: [preferences, settings])
        }

        // Create the store on disk before reopening it read-only. Both stores
        // share the writer's ModelContext so a pending failed insert would
        // be retried alongside the healthy write.
        do {
            let container = try openContainer(allowsPreferenceWrites: true)
            let context = ModelContext(container)
            context.insert(TabArchivePreferenceModel(profileId: "original"))
            try context.save()
        }

        let container = try openContainer(allowsPreferenceWrites: false)
        let writer = LocalStoreActor(modelContainer: container)
        await writer.perform { context in
            context.insert(TabArchivePreferenceModel(profileId: "rejected"))
        }
        await writer.perform { context in
            context.insert(BrowserDataSettingsModel(id: "healthy"))
        }

        let reader = ModelContext(container)
        XCTAssertEqual(try reader.fetch(FetchDescriptor<TabArchivePreferenceModel>()).map(\.profileId), ["original"])
        XCTAssertEqual(try reader.fetch(FetchDescriptor<BrowserDataSettingsModel>()).map(\.id), ["healthy"])
    }
}
