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
/// seeded through the core's commands and the app's facades, never as
/// legacy rows. The core mints every ID: a test takes the IDs that the
/// seeding answers.
@MainActor
final class CoreBackedStore {
    /// An error of the seeding itself, not of the code under test.
    enum SeedError: Error, CustomStringConvertible {
        case refused(String)
        case timedOut(String)

        var description: String {
            switch self {
            case .refused(let what): return "the core refused the seeding: \(what)"
            case .timedOut(let what): return "the seeding did not show up in time: \(what)"
            }
        }
    }

    let account: Account
    let store: LocalStore
    private let legacyDirectory: URL

    var core: AccountDataCore { account.dataCore }
    var bookmarks: BookmarkStore { store.bookmarkStore }
    var pins: PinStore { store.pinStore }

    private init(account: Account, store: LocalStore, legacyDirectory: URL) {
        self.account = account
        self.store = store
        self.legacyDirectory = legacyDirectory
    }

    /// Mounts a new account's store with `profiles` (the device's native
    /// Profile list; the first one owns the default Space,
    /// `LocalStore.defaultSpaceId`), and waits until every family is read.
    /// The account's `localStorage` is the returned store, whose legacy
    /// directory is a temporary one, so nothing of the account opens a
    /// store under the real data folder.
    static func make(profiles: [(id: String, name: String)] = [(LocalStore.defaultProfileId, "Person 1")],
                     timeout: TimeInterval = 10) async throws -> CoreBackedStore {
        precondition(DataCoreTestIsolation.isHostingTests, "CoreBackedStore runs only in a test process")
        let account = Account(userID: "hosted-test-\(UUID().uuidString)")
        let legacy = FileManager.default.temporaryDirectory
            .appendingPathComponent("core-backed-legacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        let store = LocalStore(account: account, storeDirectoryURL: legacy, presentsCompatibilityAlerts: false)
        let core = account.dataCore
        // The core's directory of the account is never the real data folder.
        precondition(core.accountDirectory.path.hasPrefix(DataCoreTestIsolation.root.path))
        store.omniboxBookmarks = core.omniboxBookmarks
        store.omniboxPins = core.omniboxPins
        account.localStorage = store
        _ = try await core.session()
        guard let preferences = DataCoreSettings.capture() else { throw CocoaError(.featureUnsupported) }
        core.ensureFirstRows(DataCoreFirstRows(
            owner: profiles.first?.id ?? LocalStore.defaultProfileId,
            profiles: profiles.map { DataCoreNativeProfile(id: $0.id, name: $0.name) },
            rootTitle: "Bookmarks",
            preferences: preferences))
        let fixture = CoreBackedStore(account: account, store: store, legacyDirectory: legacy)
        live[ObjectIdentifier(store)] = fixture
        try await fixture.waitUntil("the first rows", timeout: timeout) { model in
            model.spaces?.spaces.isEmpty == false
                && DataCoreReadModel.families.allSatisfy { model.isLoaded($0) }
        }
        return fixture
    }

    /// The open fixtures by their `LocalStore`, for helpers that hold only a
    /// `BrowserState`.
    private static var live: [ObjectIdentifier: CoreBackedStore] = [:]

    /// The fixture whose store `store` is.
    static func backing(_ store: LocalStore) throws -> CoreBackedStore {
        guard let fixture = live[ObjectIdentifier(store)] else {
            throw SeedError.refused("a store that no CoreBackedStore made")
        }
        return fixture
    }

    // MARK: - Synchronous tests

    private final class Outcome<T> { var value: Result<T, Error>? }

    /// Runs `work` from a synchronous test on the main thread, spinning the
    /// main run loop until it ends, as the synchronous tests already wait
    /// for deliveries.
    static func blocking<T>(timeout: TimeInterval = 20,
                            _ work: @escaping @MainActor () async throws -> T) throws -> T {
        let outcome = Outcome<T>()
        Task { @MainActor in
            do { outcome.value = .success(try await work()) } catch { outcome.value = .failure(error) }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while outcome.value == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        guard let value = outcome.value else { throw SeedError.timedOut("a blocking seeding") }
        return try value.get()
    }

    /// `make` for a synchronous test.
    static func makeBlocking(profiles: [(id: String, name: String)] = [(LocalStore.defaultProfileId, "Person 1")])
        throws -> CoreBackedStore {
        try blocking { try await make(profiles: profiles) }
    }

    /// Runs one seeding of this store from a synchronous test.
    @discardableResult
    func seed<T>(_ work: @escaping @MainActor (CoreBackedStore) async throws -> T) throws -> T {
        try Self.blocking { try await work(self) }
    }

    /// `close` for a synchronous test's tear-down.
    func closeBlocking() {
        _ = try? Self.blocking { await self.close() }
    }

    /// Closes every fixture that is still open, for a tear-down.
    static func closeAll() async {
        for fixture in Array(live.values) { await fixture.close() }
    }

    /// `closeAll` for a synchronous test's tear-down.
    static func closeAllBlocking() {
        _ = try? blocking { await closeAll() }
    }

    /// Submits a bookmark creation under the window's owner through the
    /// facade, as the app does, and answers the ID that the core planned for
    /// it at once; the row arrives later, as a legacy write's did.
    @discardableResult
    static func submitBookmark(in state: BrowserState, url: String, title: String? = "Bookmark",
                               parent: String? = nil, index: Int? = nil, secondaryUrl: String? = nil,
                               secondaryTitle: String? = nil, extraPanes: [SplitBookmarkExtraPane] = [],
                               layout: String? = nil, favicon: Data? = nil,
                               profileId: String? = nil, spaceId: String? = nil) -> String {
        let owner = BookmarkOwner(profileId: profileId ?? state.profileId, spaceId: spaceId ?? state.spaceId)
        let content = BookmarkContent(url: url, title: title, secondaryUrl: secondaryUrl,
                                      secondaryTitle: secondaryTitle, extraPanes: extraPanes,
                                      layout: layout, favicon: favicon)
        let ticket = state.localStore.bookmarkStore.submit(
            .createBookmark(content, at: BookmarkDestination(owner: owner, parent: parent.map { .folder($0) } ?? .root),
                            index: index))
        return ticket.ids.first ?? ""
    }

    /// `submitBookmark` for a folder.
    @discardableResult
    static func submitFolder(in state: BrowserState, title: String, parent: String? = nil,
                             index: Int? = nil, profileId: String? = nil, spaceId: String? = nil) -> String {
        let owner = BookmarkOwner(profileId: profileId ?? state.profileId, spaceId: spaceId ?? state.spaceId)
        let ticket = state.localStore.bookmarkStore.submit(
            .createFolder(title: title, at: BookmarkDestination(owner: owner, parent: parent.map { .folder($0) } ?? .root),
                          index: index))
        return ticket.ids.first ?? ""
    }

    /// A seeded bookmark as the window's manager shows it, for a synchronous
    /// test: adds it through the core under the window's owner and waits
    /// until `state.bookmarkManager` delivers it.
    static func bookmark(in state: BrowserState, url: String, title: String = "Bookmark",
                         parent: String? = nil, secondaryUrl: String? = nil, secondaryTitle: String? = nil,
                         extraPanes: [SplitBookmarkExtraPane] = [], layout: String? = nil) throws -> String {
        let fixture = try backing(state.localStore)
        let profileId = state.profileId, spaceId = state.spaceId
        let id = try fixture.seed { core in
            try await core.addBookmark(url: url, title: title, profileId: profileId, spaceId: spaceId,
                                       parent: parent, secondaryUrl: secondaryUrl,
                                       secondaryTitle: secondaryTitle, extraPanes: extraPanes, layout: layout)
        }
        try blocking {
            try await waitUntil("the bookmark \(id) in the window") {
                state.bookmarkManager.bookmark(withGuid: id) != nil
            }
        }
        return id
    }

    // MARK: - Waiting

    /// Waits until `condition` holds for the mount's read model.
    func waitUntil(_ what: String, timeout: TimeInterval = 10,
                   _ condition: (DataCoreReadModel) -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let model = core.readModel, condition(model) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw SeedError.timedOut(what)
    }

    /// Waits until `condition` holds, polling on the main actor: for what the
    /// app shows after a delivery (a `SpaceManager`'s Spaces, a window's
    /// lists).
    static func waitUntil(_ what: String, timeout: TimeInterval = 10,
                          _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw SeedError.timedOut(what)
    }

    // MARK: - Spaces

    /// The Spaces of the strip in the core's order.
    var spaceIds: [String] {
        core.readModel?.spaces?.spaces.map(\.id) ?? []
    }

    /// Creates a Space through the core's command, as `SpaceManager` creates
    /// one, and answers the ID that the core gave it once the strip shows it.
    @discardableResult
    func addSpace(name: String,
                  profileId: String = LocalStore.defaultProfileId,
                  colorHex: String = "#AAAAAA",
                  iconName: String = "target") async throws -> String {
        let session = try await core.session()
        let outcome = try await session.execute(operation: UUID(),
            DataCoreSpaceCommands.create(profile: profileId, name: name, colorHex: colorHex,
                                         iconName: iconName, rootTitle: "Bookmarks", after: nil))
        guard case .spaceCreated(let created)? = outcome.kind, !created.id.isEmpty else {
            throw SeedError.refused("the Space \(name)")
        }
        try await waitUntil("the Space \(name)") { model in
            model.spaces?.spaces.contains { $0.id == created.id } == true
        }
        return created.id
    }

    /// Edits a Space's name, colour or icon through the core's command.
    func editSpace(_ spaceId: String, name: String? = nil, colorHex: String? = nil,
                   iconName: String? = nil) async throws {
        let session = try await core.session()
        let outcome = try await session.execute(operation: UUID(),
            DataCoreSpaceCommands.edit(space: spaceId, name: name, colorHex: colorHex, iconName: iconName))
        if case .rejected? = outcome.kind { throw SeedError.refused("the edit of the Space \(spaceId)") }
        try await waitUntil("the edit of the Space \(spaceId)") { model in
            guard let row = model.spaces?.spaces.first(where: { $0.id == spaceId }) else { return false }
            return (name == nil || row.name == name) && (colorHex == nil || row.colorHex == colorHex)
                && (iconName == nil || row.iconName == iconName)
        }
    }

    /// Gives a Space to another Profile through the core's command.
    func rebindSpace(_ spaceId: String, to profileId: String) async throws {
        let session = try await core.session()
        let outcome = try await session.execute(operation: UUID(),
            DataCoreSpaceCommands.rebind(space: spaceId, profile: profileId))
        if case .rejected? = outcome.kind { throw SeedError.refused("the rebind of the Space \(spaceId)") }
        try await waitUntil("the rebind of the Space \(spaceId)") { model in
            model.spaces?.spaces.first { $0.id == spaceId }?.profile == profileId
        }
    }

    /// The Spaces a test names by key, in the order given: the first one is
    /// the store's default Space, edited to its name, colour and icon (it
    /// must belong to the owner Profile); the others are created after it.
    /// Answers each key's ID, which the core gave the Space.
    func seedSpaces(_ keys: [String],
                    name: (String) -> String = { $0 },
                    colorHex: String = "#AAAAAA",
                    iconName: String = "target") async throws -> [String: String] {
        var ids: [String: String] = [:]
        for (index, key) in keys.enumerated() {
            if index == 0 {
                try await editSpace(LocalStore.defaultSpaceId, name: name(key), colorHex: colorHex,
                                    iconName: iconName)
                ids[key] = LocalStore.defaultSpaceId
            } else {
                ids[key] = try await addSpace(name: name(key), colorHex: colorHex, iconName: iconName)
            }
        }
        return ids
    }

    /// A Space of the store as the app's value (`DataCoreSpaceRows`), with
    /// the store's identity.
    func space(_ spaceId: String) -> Space? {
        DataCoreSpaceRows.spaces(core.readModel?.spaces, store: store.identifier)?.first { $0.spaceId == spaceId }
    }

    /// Creates a Space of `profileId` from a synchronous test and answers it
    /// as the app's value.
    func addSpaceBlocking(name: String, profileId: String = LocalStore.defaultProfileId,
                          colorHex: String = "#AAAAAA", iconName: String = "target") throws -> Space {
        let id = try seed { core in
            try await core.addSpace(name: name, profileId: profileId, colorHex: colorHex, iconName: iconName)
        }
        guard let space = space(id) else { throw SeedError.timedOut("the Space \(name)") }
        return space
    }

    // MARK: - URL rules

    /// The hosts of the store's URL rules, in the core's order.
    var ruleHosts: [String] {
        core.readModel?.rules?.rules.map(\.host) ?? []
    }

    /// Creates a URL rule for `host` that opens in `spaceId`, through the
    /// core's `EditRules` command as the rule editors send it.
    func addRule(host: String, spaceId: String = LocalStore.defaultSpaceId) async throws {
        let targets = DataCoreRuleTargets(defaultSpace: LocalStore.defaultSpaceId,
                                          kiosk: LocalStore.kioskURLRuleTargetId,
                                          incognito: SpaceManager.incognitoRuleTargetId)
        let upsert = DataCoreRuleUpsert(id: UUID().uuidString,
                                        content: .init(host: host, pathPrefix: nil, ask: false),
                                        target: spaceId, sortOrder: nil)
        guard let fill = try DataCoreRuleCommands.editRules(upserts: [upsert], deletes: [], existing: [],
                                                            targets: targets) else {
            throw SeedError.refused("the rule \(host)")
        }
        let session = try await core.session()
        let outcome = try await session.execute(operation: UUID(), fill)
        guard DataCoreSpaceWrites.rulesTaken(outcome) else { throw SeedError.refused("the rule \(host)") }
        try await waitUntil("the rule \(host)") { model in
            model.rules?.rules.contains { $0.host == host } == true
        }
    }

    /// Waits until a bound `SpaceManager` shows every one of `spaceIds`.
    static func waitUntilShown(_ spaceIds: some Collection<String>, by manager: SpaceManager) async throws {
        try await waitUntil("the Spaces \(Array(spaceIds)) in the SpaceManager") {
            Set(spaceIds).isSubset(of: manager.spaces.map(\.spaceId))
        }
    }

    // MARK: - Bookmarks

    /// Sends one bookmark write through the facade, as the app does, and
    /// answers the IDs that it created once `owner`'s tree shows them.
    @discardableResult
    func bookmark(_ write: BookmarkWrite, owner: BookmarkOwner? = nil) async throws -> [String] {
        let ticket = bookmarks.submit(write)
        let answer = await ticket.answer()
        guard answer.outcome == .taken else { throw SeedError.refused("\(write)") }
        if let owner, !ticket.ids.isEmpty {
            try await Self.waitUntil("the bookmark rows \(ticket.ids)") {
                let tree = bookmarks.tree(of: owner)
                return ticket.ids.allSatisfy { tree.record($0) != nil }
            }
        }
        return ticket.ids
    }

    /// Adds a bookmark under `parent` (nil: the owner's root) and answers its ID.
    @discardableResult
    func addBookmark(url: String, title: String,
                     profileId: String = LocalStore.defaultProfileId,
                     spaceId: String = LocalStore.defaultSpaceId,
                     parent: String? = nil,
                     index: Int? = nil,
                     secondaryUrl: String? = nil,
                     secondaryTitle: String? = nil,
                     extraPanes: [SplitBookmarkExtraPane] = [],
                     layout: String? = nil,
                     icons: BookmarkIcons = BookmarkIcons()) async throws -> String {
        let owner = BookmarkOwner(profileId: profileId, spaceId: spaceId)
        let content = BookmarkContent(url: url, title: title, secondaryUrl: secondaryUrl,
                                      secondaryTitle: secondaryTitle, extraPanes: extraPanes, layout: layout,
                                      icons: icons)
        let ids = try await bookmark(.createBookmark(content,
                                                     at: BookmarkDestination(owner: owner, parent: Self.parent(parent)),
                                                     index: index), owner: owner)
        guard let id = ids.first else { throw SeedError.refused("the bookmark \(url)") }
        return id
    }

    /// Adds a folder under `parent` (nil: the owner's root) and answers its ID.
    @discardableResult
    func addFolder(title: String,
                   profileId: String = LocalStore.defaultProfileId,
                   spaceId: String = LocalStore.defaultSpaceId,
                   parent: String? = nil,
                   index: Int? = nil) async throws -> String {
        let owner = BookmarkOwner(profileId: profileId, spaceId: spaceId)
        let ids = try await bookmark(.createFolder(title: title,
                                                   at: BookmarkDestination(owner: owner, parent: Self.parent(parent)),
                                                   index: index), owner: owner)
        guard let id = ids.first else { throw SeedError.refused("the folder \(title)") }
        return id
    }

    /// The owner's tree as the facade reads it.
    func tree(profileId: String = LocalStore.defaultProfileId,
              spaceId: String = LocalStore.defaultSpaceId) -> BookmarkTree {
        bookmarks.tree(of: BookmarkOwner(profileId: profileId, spaceId: spaceId))
    }

    /// The rows directly under `parentId` (nil: the owner's root), in order.
    func children(of parentId: String?,
                  profileId: String = LocalStore.defaultProfileId,
                  spaceId: String = LocalStore.defaultSpaceId) -> [BookmarkRecord] {
        tree(profileId: profileId, spaceId: spaceId).children(of: parentId)
    }

    private static func parent(_ id: String?) -> BookmarkParent {
        id.map { .folder($0) } ?? .root
    }

    // MARK: - Pins

    /// Sends one Pin write through the facade, as the app does, and answers
    /// it; a refusal throws.
    @discardableResult
    func pin(_ write: PinWrite) async throws -> PinWriteAnswer {
        let answer = await pins.submit(write).answer()
        guard answer.isTaken else { throw SeedError.refused("\(write)") }
        return answer
    }

    /// Creates a Pin (or a split of up to four panes) at a place and answers
    /// the IDs of its panes, in order, once the place's list shows them.
    @discardableResult
    func addPin(_ panes: [PinContent], layout: String? = nil,
                profileId: String = LocalStore.defaultProfileId,
                spaceId: String = LocalStore.defaultSpaceId,
                position: PinPosition = .index(nil)) async throws -> [String] {
        let place = PinPlace(profileId: profileId, spaceId: spaceId)
        let answer = try await pin(.create(PinUnitContent(panes, layout: layout), at: place, position: position))
        try await Self.waitUntil("the Pins \(answer.ids)") {
            answer.ids.allSatisfy { pins.pins(at: place).contains($0) }
        }
        return answer.ids
    }

    /// Adds one Pin at a place and answers its ID.
    @discardableResult
    func addPin(url: String, title: String,
                profileId: String = LocalStore.defaultProfileId,
                spaceId: String = LocalStore.defaultSpaceId) async throws -> String {
        let ids = try await addPin([PinContent(url: url, title: title)], profileId: profileId, spaceId: spaceId)
        guard let id = ids.first else { throw SeedError.refused("the Pin \(url)") }
        return id
    }

    /// The Pins that a place shows at the current scope.
    func pinList(profileId: String = LocalStore.defaultProfileId,
                 spaceId: String = LocalStore.defaultSpaceId) -> PinList {
        pins.pins(at: PinPlace(profileId: profileId, spaceId: spaceId))
    }

    /// Changes the Pin scope through the facade (the core applies the
    /// choice) and waits until it is applied.
    func changePinScope(to scope: PinnedTabScope) async throws {
        try await pin(.changeScope(to: scope))
        try await Self.waitUntil("the Pin scope \(scope)") {
            pins.scopeState() == PinScopeState(scope: scope, pending: nil)
        }
    }

    // MARK: - Closing

    /// Closes the legacy store and the mount and removes their directories.
    func close() async {
        Self.live[ObjectIdentifier(store)] = nil
        try? await store.closeForAccountDirectoryRemoval()
        await account.dataCore.close().value
        try? FileManager.default.removeItem(at: legacyDirectory)
        try? FileManager.default.removeItem(at: account.dataCore.accountDirectory)
    }
}

/// A stored bookmark row as the tests' assertions read it, taken from the
/// core's facade (step T). It keeps the member names of the legacy row
/// (`TabDataModel`) that the converted assertions use; nothing here reads a
/// legacy row.
struct StoredBookmarkRow: Equatable {
    let guid: String
    let title: String
    let url: URL
    let secondaryUrl: URL?
    let secondaryTitle: String?
    let favicon: Data?
    let layout: String?
    let lastSeen: Date?
    let profileId: String?
    let spaceId: String?
    let dataType: TabDataType
    /// The row's place among its siblings.
    let index: Int
    let decodedSplitExtraPanes: [SplitBookmarkExtraPane]

    init(_ record: BookmarkRecord, index: Int) {
        guid = record.id
        title = record.title
        url = URL(string: record.url) ?? URL(string: "about:blank")!
        secondaryUrl = record.secondaryUrl.flatMap { URL(string: $0) }
        secondaryTitle = record.secondaryTitle
        favicon = record.favicon
        layout = record.layout
        lastSeen = record.lastSeen
        profileId = record.owner.profileId
        spaceId = record.owner.spaceId
        dataType = record.isFolder ? .bookmarkFolder : .bookmark
        self.index = index
        decodedSplitExtraPanes = record.extraPanes
    }
}

extension LocalStore {
    /// The rows directly under `parentId` (nil: the owner's root), in order,
    /// read through the core's bookmark facade (step T).
    @MainActor
    func storedBookmarks(parentId: String?, profileId: String,
                         spaceId: String = LocalStore.defaultSpaceId) -> [StoredBookmarkRow] {
        bookmarkStore.tree(of: BookmarkOwner(profileId: profileId, spaceId: spaceId))
            .children(of: parentId).enumerated().map { StoredBookmarkRow($0.element, index: $0.offset) }
    }

    /// One row by its ID, read through the core's bookmark facade (step T).
    @MainActor
    func storedBookmark(with guid: String) -> StoredBookmarkRow? {
        guard let record = bookmarkStore.record(id: guid) else { return nil }
        let siblings = bookmarkStore.tree(of: record.owner).children(of: record.parentId)
        return StoredBookmarkRow(record, index: siblings.firstIndex { $0.id == guid } ?? 0)
    }
}
