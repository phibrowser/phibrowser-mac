// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore
@testable import Phi

/// A store for an app-hosted test whose families live in the data core
/// (step T; docs/phi-data-core.md, "The app-hosted tests and the core"): a
/// fresh account, its core store mounted (in a process that hosts XCTest the
/// core's directory is a temporary one, `DataCoreTestIsolation`), its first
/// rows written as the app writes them, and the app's `LocalStore` of the
/// account, whose bookmark and Pin facades answer the core's. Rows are
/// seeded through the core's commands, never as legacy rows.
@MainActor
final class CoreBackedStore {
    let account: Account
    let store: LocalStore
    private let legacyDirectory: URL

    private init(account: Account, store: LocalStore, legacyDirectory: URL) {
        self.account = account
        self.store = store
        self.legacyDirectory = legacyDirectory
    }

    /// Mounts a new account's store with one default Profile and its default
    /// Space, and waits for the first rows to be read.
    static func make(timeout: TimeInterval = 10) async throws -> CoreBackedStore {
        precondition(DataCoreTestIsolation.isHostingTests, "CoreBackedStore runs only in a test process")
        let account = Account(userID: "hosted-test-\(UUID().uuidString)")
        let legacy = FileManager.default.temporaryDirectory
            .appendingPathComponent("core-backed-legacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        let store = LocalStore(account: account, storeDirectoryURL: legacy)
        let core = account.dataCore
        // The core's directory of the account is never the real data folder.
        precondition(core.accountDirectory.path.hasPrefix(DataCoreTestIsolation.root.path))
        _ = try await core.session()
        guard let preferences = DataCoreSettings.capture() else { throw CocoaError(.featureUnsupported) }
        core.ensureFirstRows(owner: LocalStore.defaultProfileId,
                             profiles: [.init(id: LocalStore.defaultProfileId, name: "Person 1")],
                             rootTitle: "Bookmarks",
                             preferences: preferences)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let model = core.readModel, model.spaces?.spaces.isEmpty == false, model.isLoaded(.bookmarks) {
                return CoreBackedStore(account: account, store: store, legacyDirectory: legacy)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CocoaError(.fileReadUnknown)
    }

    /// Adds a bookmark at the root of `spaceId` through the core and answers
    /// the ID that the core gave it, once the tree shows it.
    func addBookmark(url: String, title: String,
                     profileId: String = LocalStore.defaultProfileId,
                     spaceId: String = LocalStore.defaultSpaceId) async throws -> String {
        let owner = BookmarkOwner(profileId: profileId, spaceId: spaceId)
        let ticket = store.bookmarkStore.submit(.createBookmark(BookmarkContent(url: url, title: title),
                                                                at: BookmarkDestination(owner: owner, parent: .root),
                                                                index: nil))
        _ = await ticket.answer()
        guard let id = ticket.ids.first else { throw CocoaError(.fileWriteUnknown) }
        return id
    }

    func close() async {
        await account.dataCore.close().value
        try? FileManager.default.removeItem(at: legacyDirectory)
        try? FileManager.default.removeItem(at: account.dataCore.accountDirectory)
    }
}
