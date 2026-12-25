import Foundation
import SwiftData

typealias TabDataModel = TabDataModelSchemaV14.TabDataModel
typealias ProfileModel = TabDataModelSchemaV14.ProfileModel
typealias BrowserDataSettingsModel = TabDataModelSchemaV14.BrowserDataSettingsModel
enum TabDataType: Int { case tab, pinnedTab, bookmark, bookmarkFolder }
enum PinnedTabScope: String { case space, profile, app }
enum LocalStoreWriteError: Error { case storeUnavailable, legacyStoreRetired }
/// An error log fails the run, except the ones that a test said it expects.
final class ExpectedErrorLogs: @unchecked Sendable {
    static let shared = ExpectedErrorLogs()
    private let lock = NSLock()
    private var expected = 0
    private(set) var seen: [String] = []
    func expect(_ count: Int) { lock.lock(); expected += count; lock.unlock() }
    func take(_ message: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard expected > 0 else { return false }
        expected -= 1
        seen.append(message)
        return true
    }
}
func AppLogError(_ message: String) {
    if !ExpectedErrorLogs.shared.take(message) { fatalError(message) }
}
func AppLogDebug(_ message: @autoclosure () -> String) {}

/* PRODUCTION_ACTOR */

// Only account/configuration/UI setup is replaced. The actor, FIFO drain and
// read/write/selection methods below are extracted from shipping LocalStore.
final class LocalStore {
    static let willCloseNotification = Notification.Name("LocalStore.willClose")
    static let omniboxNativeDataWillChangeNotification =
        Notification.Name("LocalStore.omniboxNativeDataWillChange")
    private var container: ModelContainer?
    private var writeActor: LocalStoreActor?
    private var writeJobContinuation: AsyncStream<() async -> Void>.Continuation?
    private let omniboxReadAdmission = OmniboxReadAdmission()
    /// The data core branch's copy of the core's bookmarks; nil reads the rows.
    var omniboxBookmarks: OmniboxBookmarkSource?
    var omniboxPins: OmniboxPinSource?

    init() throws {
        let container = try ModelContainer(for: Schema(TabDataModelSchemaV14.models),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        self.container = container
        writeActor = LocalStoreActor(modelContainer: container)
        /* PRODUCTION_FIFO */
    }

    @MainActor private func releaseStoreForAccountDirectoryRemoval() {
        writeActor = nil
        container = nil
    }

    /// As `LocalStore.init` does for an account that the data core claimed:
    /// the first job of the queue.
    func refuseWrites(while isRetired: @escaping @Sendable () -> Bool) {
        guard let writeActor, let writeJobContinuation else { return }
        writeJobContinuation.yield { await writeActor.refuseWrites(while: isRetired) }
    }

    /* PRODUCTION_METHODS */
    /* PRODUCTION_SCOPE */
}

@main
enum OmniboxLocalStoreTests {
    enum Refusal: Error { case expected, stale }

    @MainActor
    static func main() async throws {
        let store = try LocalStore()
        let coordinator: OmniboxNativeQueryCoordinator<UInt64> = store.makeOmniboxQueryCoordinator()
        let first = try await epoch(store, coordinator)
        let second = try await epoch(store, coordinator)
        precondition(first == second, "A read must not advance write authority")
        do {
            _ = try await store.performBackgroundWriteAndWaitThrowing(precondition: {
                throw Refusal.expected
            }, { _ -> Bool in fatalError("A refused write must not enter its body") })
            fatalError("Expected precondition refusal")
        } catch Refusal.expected {}
        let afterRefusal = try await epoch(store, coordinator)
        precondition(afterRefusal == first + 1,
                     "A failed precondition must still invalidate older selections")
        await store.performBackgroundWriteAndWait { _ in }
        let afterNoOp = try await epoch(store, coordinator)
        precondition(afterNoOp == afterRefusal + 1)

        var dispatched = false
        do {
            let _: Bool = try await store.performOmniboxSelection(
                ticket: OmniboxQueryTicket(deadlineUptimeNanoseconds: UInt64.max),
                validate: { _, current in
                    guard current == first else { throw Refusal.stale }
                    return true
                }, dispatch: { _ in dispatched = true; return true })
            fatalError("Old authority must not dispatch")
        } catch Refusal.stale {}
        precondition(!dispatched)

        let cancelledAfterValidation = OmniboxQueryTicket(deadlineUptimeNanoseconds: UInt64.max)
        do {
            let _: Bool = try await store.performOmniboxSelection(ticket: cancelledAfterValidation,
                validate: { _, _ in
                    cancelledAfterValidation.cancel()
                    return true
                }, dispatch: { _ in
                    fatalError("Cancellation after validation must prevent MainActor dispatch")
                })
            fatalError("Expected cancellation at dispatch boundary")
        } catch OmniboxNativeQueryError.cancelled {}

        let accepted: Bool = try await store.performOmniboxSelection(
            ticket: OmniboxQueryTicket(deadlineUptimeNanoseconds: UInt64.max),
            validate: { _, current in
                precondition(current == afterNoOp)
                return true
            }, dispatch: { _ in
                dispatched = true
                store.performBackgroundWrite { _ in }
                return true
            })
        precondition(accepted && dispatched)
        let afterSelection = try await epoch(store, coordinator)
        precondition(afterSelection == afterNoOp + 1,
                     "Selection must not save/advance epoch; its queued follow-up write must")
        try await facadeWrites(store, coordinator, after: afterSelection)
        try await scopedSnapshot(store)
        try await splitSnapshot(store)
        try await coreBookmarks(store)
        try await corePins(store)
        try await retiredStore()
        let _: Bool = try await store.performFinalBackgroundOperationAndClose { _ in true }
        do {
            _ = try await epoch(store, coordinator)
            fatalError("Closed store must reject read")
        } catch OmniboxNativeQueryError.unavailable {}
        print("OmniboxLocalStore: read/write/selection/close integration passed")
    }

    /// The legacy store of an account whose store is the data core's refuses a
    /// writer job that changes its rows and writes nothing; a job that changes
    /// nothing passes, and so does every job while the account is not the
    /// core's (the register's run-time negative control of the retained
    /// writers).
    @MainActor
    static func retiredStore() async throws {
        final class Flag: @unchecked Sendable { var retired = false }
        let flag = Flag()
        let store = try LocalStore()
        store.refuseWrites { flag.retired }
        func profiles() async throws -> [String] {
            try await store.performBackgroundWriteAndWaitThrowing { context in
                try context.fetch(FetchDescriptor<ProfileModel>()).map(\.profileId).sorted()
            }
        }
        // Not retired: a write lands.
        try await store.performBackgroundWriteAndWaitThrowing { context in
            context.insert(ProfileModel(profileId: "before"))
        }
        let before = try await profiles()
        precondition(before == ["before"])

        flag.retired = true
        // A throwing job that changes rows is refused and rolled back.
        do {
            try await store.performBackgroundWriteAndWaitThrowing { context in
                context.insert(ProfileModel(profileId: "refused"))
            }
            fatalError("A retired store must refuse a write of rows")
        } catch LocalStoreWriteError.legacyStoreRetired {}
        // So is a job without an answer, which logs the refusal.
        ExpectedErrorLogs.shared.expect(1)
        await store.performBackgroundWriteAndWait { context in
            context.insert(ProfileModel(profileId: "refused-too"))
        }
        precondition(ExpectedErrorLogs.shared.seen.count == 1
                     && ExpectedErrorLogs.shared.seen[0].contains("legacyStoreRetired"))
        // A change of an existing row is a write as well.
        do {
            try await store.performBackgroundWriteAndWaitThrowing { context in
                try context.fetch(FetchDescriptor<ProfileModel>()).first?.profileId = "renamed"
            }
            fatalError("A retired store must refuse a change of a row")
        } catch LocalStoreWriteError.legacyStoreRetired {}
        // Jobs that change nothing pass, and nothing of the refused jobs is in the store.
        await store.performBackgroundWriteAndWait { _ in }
        let after = try await profiles()
        precondition(after == ["before"], "A refused job must leave no row: \(after)")

        flag.retired = false
        try await store.performBackgroundWriteAndWaitThrowing { context in
            context.insert(ProfileModel(profileId: "later"))
        }
        let later = try await profiles()
        precondition(later == ["before", "later"])
        let _: Bool = try await store.performFinalBackgroundOperationAndClose { _ in true }
    }

    /// The bookmark and Pin facades' writer (`enqueueBackgroundWrite`, the
    /// integration branch `integration/phi-data-core`) is a writer job like the
    /// others: it posts the change notice when it is submitted and advances the
    /// epoch, also for a write that throws.
    @MainActor
    static func facadeWrites(_ store: LocalStore,
                             _ coordinator: OmniboxNativeQueryCoordinator<UInt64>,
                             after start: UInt64) async throws {
        final class Count: @unchecked Sendable { var value = 0 }
        let notices = Count()
        let observer = NotificationCenter.default.addObserver(
            forName: LocalStore.omniboxNativeDataWillChangeNotification, object: store, queue: nil
        ) { _ in notices.value += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        let taken: Bool = try await withCheckedThrowingContinuation { continuation in
            store.enqueueBackgroundWrite({ _ in true }) { continuation.resume(with: $0) }
        }
        precondition(taken)
        precondition(notices.value == 1, "A facade write must post the change notice at submission")
        do {
            let _: Bool = try await withCheckedThrowingContinuation { continuation in
                store.enqueueBackgroundWrite({ _ -> Bool in throw Refusal.expected }) {
                    continuation.resume(with: $0)
                }
            }
            fatalError("Expected the facade write to throw")
        } catch Refusal.expected {}
        precondition(notices.value == 2, "A facade write that throws must post the change notice too")
        let after = try await epoch(store, coordinator)
        precondition(after == start + 2, "Each facade write must advance the epoch, also one that throws")
    }

    /// The data core branch: the bookmark half comes from the core's copy
    /// (`OmniboxBookmarkSource`) in the same admitted job as the Pins; the
    /// epoch advances with each replacement; a bookmark selection validates
    /// against the copy; not loaded is unavailable, not empty.
    @MainActor
    static func coreBookmarks(_ store: LocalStore) async throws {
        let owner = BookmarkOwner(profileId: "A", spaceId: "S")
        func record(_ id: String, url: String, title: String, folder: Bool = false, secondary: String? = nil,
                    extra: [SplitBookmarkExtraPane] = [], owner: BookmarkOwner = owner,
                    parent: String? = nil) -> BookmarkRecord {
            BookmarkRecord(id: id, parentId: parent, owner: owner, isFolder: folder, isRoot: false, title: title,
                           overrideTitle: nil, url: url, icon: "", secondaryUrl: secondary, secondaryTitle: nil,
                           extraPanes: extra, layout: nil, lastSeen: Date(timeIntervalSince1970: 7), favicon: nil,
                           createdDate: nil, updatedDate: nil)
        }
        let source = OmniboxBookmarkSource()
        store.omniboxBookmarks = source
        defer { store.omniboxBookmarks = nil }
        let coordinator: OmniboxNativeQueryCoordinator<OmniboxNativeSearchSnapshot> = store.makeOmniboxQueryCoordinator()
        func read() async throws -> OmniboxNativeSearchSnapshot {
            try await withCheckedThrowingContinuation { continuation in
                let ticket = OmniboxQueryTicket(deadlineUptimeNanoseconds: UInt64.max)
                coordinator.submit(ticket: ticket, read: {
                    try await store.readOmniboxSnapshot(profileID: "A", spaceID: "S", ticket: ticket)
                }, completion: { continuation.resume(with: $0.mapError { $0 as Error }) })
            }
        }
        let notLoaded = try await read()
        precondition(notLoaded.bookmarks.status == .unavailable && notLoaded.bookmarks.entities.isEmpty,
                     "Bookmarks that are not loaded are unavailable, not empty")
        precondition(notLoaded.pins.status == .complete, "The Pins still come from the store")
        let tree = BookmarkTree(owner: owner, rootId: "root", rows: [
            record("folder", url: "https://bookmark.phi/folder", title: "F", folder: true),
            record("core-z", url: "https://example.com/z", title: "Zed", parent: "folder"),
            record("core-a", url: "https://example.com/a", title: "Ay"),
            record("core-file", url: "file:///tmp/x", title: "File"),
            record("core-split", url: "https://example.com/one", title: "One", secondary: "https://example.com/two",
                   extra: [SplitBookmarkExtraPane(url: "https://example.com/three", title: nil)]),
        ])
        let other = BookmarkOwner(profileId: "B", spaceId: "S")
        source.replace([owner: tree, other: BookmarkTree(owner: other, rootId: "r2",
                                                         rows: [record("foreign", url: "https://example.com/f",
                                                                       title: "Foreign", owner: other)])])
        let loaded = try await read()
        precondition(loaded.bookmarks.status == .complete)
        precondition(loaded.bookmarks.entities.map(\.entityID) == ["core-a", "core-split", "core-z"],
                     "The owner's bookmarks at any depth, by ID, without folders, other pages or other owners")
        let split = loaded.bookmarks.entities[1]
        precondition(split.panes?.map(\.title) == ["One", "example.com", "example.com"]
                     && split.title == "One | example.com | example.com")
        precondition(!loaded.bookmarks.entities.contains { $0.entityID == "bookmark" },
                     "The legacy bookmark rows are not read")
        precondition(UInt64(loaded.mutationEpoch)! > UInt64(notLoaded.mutationEpoch)!,
                     "A replacement of the bookmarks advances the epoch")
        let entity = loaded.bookmarks.entities[0]
        let ticket = OmniboxQueryTicket(deadlineUptimeNanoseconds: UInt64.max)
        let selected = try await store.performOmniboxEntitySelection(entity, expectedEpoch: loaded.mutationEpoch,
            expectedPinScope: loaded.pinScope, profileID: "A", spaceID: "S", ticket: ticket, dispatch: { $0 })
        precondition(selected == entity)
        // Another owner's selection, a changed title, and not loaded never dispatch.
        for (profile, rows) in [("B", tree.rows), ("A", tree.rows.map {
            $0.id == "core-a" ? record("core-a", url: "https://example.com/a", title: "Renamed") : $0 })] {
            source.replace([owner: BookmarkTree(owner: owner, rootId: "root", rows: rows)])
            do {
                let _: OmniboxNativeEntity = try await store.performOmniboxEntitySelection(entity,
                    expectedEpoch: loaded.mutationEpoch, expectedPinScope: loaded.pinScope, profileID: profile,
                    spaceID: "S", ticket: ticket, dispatch: { _ in fatalError("A stale bookmark must not dispatch") })
                fatalError("Expected a refusal")
            } catch OmniboxNativeQueryError.unavailable {}
        }
        // A replacement between the job's validation and the dispatch. The
        // writer is held by a gated job, so the selection's job waits behind
        // it; the gate opens from another thread while the main thread is
        // held, so the job validates on the writer (the source is still the
        // one the snapshot showed) and queues its main-actor step, which
        // cannot run yet; the source then changes on the main thread before
        // that step runs, and the step's own check refuses the dispatch.
        source.replace([owner: tree])
        let gate = DispatchSemaphore(value: 0)
        store.performBackgroundWrite { _ in gate.wait() }
        let raced = Task { @MainActor () -> Bool in
            do {
                let _: OmniboxNativeEntity = try await store.performOmniboxEntitySelection(entity,
                    expectedEpoch: loaded.mutationEpoch, expectedPinScope: loaded.pinScope, profileID: "A",
                    spaceID: "S", ticket: ticket, dispatch: { $0 })
                return false
            } catch OmniboxNativeQueryError.unavailable {
                return true
            } catch {
                return false
            }
        }
        for _ in 0..<20 { await Task.yield() }
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(50)) { gate.signal() }
        Thread.sleep(forTimeInterval: 0.3)
        source.replace([owner: BookmarkTree(owner: owner, rootId: "root", rows: tree.rows.map {
            $0.id == "core-a" ? record("core-a", url: "https://example.com/a", title: "Changed") : $0 })])
        let refusedAtDispatch = await raced.value
        precondition(refusedAtDispatch, "A bookmark replaced before the dispatch step must not dispatch")
        source.replace(nil)
        do {
            let _: OmniboxNativeEntity = try await store.performOmniboxEntitySelection(entity,
                expectedEpoch: loaded.mutationEpoch, expectedPinScope: loaded.pinScope, profileID: "A",
                spaceID: "S", ticket: ticket, dispatch: { _ in fatalError("Not loaded must not dispatch") })
            fatalError("Expected a refusal")
        } catch OmniboxNativeQueryError.unavailable {}
        // A Pin is still validated against the store.
        source.replace([owner: tree])
        let pins = try await read()
        if let pin = pins.pins.entities.first {
            let validated = try await store.performOmniboxEntitySelection(pin, expectedEpoch: pins.mutationEpoch,
                expectedPinScope: pins.pinScope, profileID: "A", spaceID: "S", ticket: ticket, dispatch: { $0 })
            precondition(validated == pin)
        }
    }

    /// The data core branch after step P2: with both copies the snapshot
    /// reads no legacy row (the store's own bookmark and Pin rows are not
    /// offered), the Pin scope is the core's, the epoch advances with the
    /// Pins' copy, and a Pin selection is validated against it.
    @MainActor
    static func corePins(_ store: LocalStore) async throws {
        final class Copy: @unchecked Sendable {
            private let lock = NSLock()
            private var value = OmniboxPinSource.Read(epoch: 0, scope: nil, entities: nil)
            func set(_ read: OmniboxPinSource.Read) { lock.withLock { value = read } }
            var read: OmniboxPinSource.Read { lock.withLock { value } }
        }
        let copy = Copy()
        store.omniboxBookmarks = OmniboxBookmarkSource()
        store.omniboxPins = OmniboxPinSource { _, _ in copy.read }
        defer {
            store.omniboxBookmarks = nil
            store.omniboxPins = nil
        }
        let coordinator: OmniboxNativeQueryCoordinator<OmniboxNativeSearchSnapshot> = store.makeOmniboxQueryCoordinator()
        func read() async throws -> OmniboxNativeSearchSnapshot {
            try await withCheckedThrowingContinuation { continuation in
                let ticket = OmniboxQueryTicket(deadlineUptimeNanoseconds: UInt64.max)
                coordinator.submit(ticket: ticket, read: {
                    try await store.readOmniboxSnapshot(profileID: "A", spaceID: "S", ticket: ticket)
                }, completion: { continuation.resume(with: $0.mapError { $0 as Error }) })
            }
        }
        let empty = try await read()
        precondition(empty.pins.status == .unavailable && empty.bookmarks.status == .unavailable,
                     "Neither family is read from the store once both copies are there")
        let split = OmniboxNativeSnapshotReader.pinEntity(
            id: "core-split", title: "One | ", url: "https://example.com/one",
            panes: [("One", "https://example.com/one"), ("", "https://example.com/two")], lastSeen: nil)
        let solo = OmniboxNativeSnapshotReader.pinEntity(id: "core-pin", title: "Pin", url: "https://example.com/pin",
                                                         panes: [], lastSeen: Date(timeIntervalSince1970: 4))
        precondition(OmniboxNativeSnapshotReader.pinEntity(id: "file", title: "F", url: "file:///x", panes: [],
                                                           lastSeen: nil) == nil)
        precondition(split?.panes?.map(\.title) == ["One", "example.com"] && split?.title == "One | example.com")
        copy.set(.init(epoch: 3, scope: "app", entities: [solo!, split!]))
        let loaded = try await read()
        precondition(loaded.pinScope == "app" && loaded.pins.status == .complete)
        precondition(loaded.pins.entities.map(\.entityID) == ["core-pin", "core-split"])
        precondition(!loaded.pins.entities.contains { $0.entityID == "pin" }, "The legacy Pin rows are not read")
        precondition(UInt64(loaded.mutationEpoch)! > UInt64(empty.mutationEpoch)!)
        let ticket = OmniboxQueryTicket(deadlineUptimeNanoseconds: UInt64.max)
        let selected = try await store.performOmniboxEntitySelection(solo!, expectedEpoch: loaded.mutationEpoch,
            expectedPinScope: "app", profileID: "A", spaceID: "S", ticket: ticket, dispatch: { $0 })
        precondition(selected == solo!)
        copy.set(.init(epoch: 4, scope: "profile", entities: [solo!]))
        do {
            let _: OmniboxNativeEntity = try await store.performOmniboxEntitySelection(solo!,
                expectedEpoch: loaded.mutationEpoch, expectedPinScope: "app", profileID: "A", spaceID: "S",
                ticket: ticket, dispatch: { _ in fatalError("A Pin of another scope must not dispatch") })
            fatalError("Expected a refusal")
        } catch OmniboxNativeQueryError.unavailable {}
    }

    @MainActor
    static func epoch(_ store: LocalStore,
                      _ coordinator: OmniboxNativeQueryCoordinator<UInt64>) async throws -> UInt64 {
        try await withCheckedThrowingContinuation { continuation in
            coordinator.submit(ticket: OmniboxQueryTicket(deadlineUptimeNanoseconds: UInt64.max),
                read: { try await store.readForOmnibox { _, epoch in epoch } },
                completion: { continuation.resume(with: $0.mapError { $0 as Error }) })
        }
    }

    @MainActor
    static func scopedSnapshot(_ store: LocalStore) async throws {
        await store.performBackgroundWriteAndWait { context in
            let a = ProfileModel(profileId: "A")
            let b = ProfileModel(profileId: "B")
            context.insert(a)
            context.insert(b)
            let fixtures: [(String, ProfileModel?, String?, TabDataType)] = [
                ("bookmark", a, "S", TabDataType.bookmark),
                ("foreign-bookmark", b, "S", .bookmark),
                ("other-space", a, "T", .bookmark),
                ("pin", a, "S", .pinnedTab),
                ("profile-pin", a, nil, .pinnedTab),
                ("app-pin", nil, nil, .pinnedTab),
                ("split-left", a, "T", .pinnedTab),
                ("split-right", a, "T", .pinnedTab)
            ]
            for (id, profile, space, type) in fixtures {
                let row = TabDataModel(title: id, guid: id, index: 0,
                    url: URL(string: "https://example.com/\(id)")!, favicon: nil,
                    createdDate: Date(), updatedDate: Date())
                context.insert(row)
                row.profile = profile
                row.profileId = profile?.profileId
                row.spaceId = space
                row.type = type.rawValue
                if id == "pin" { row.icon = "phi:phi-icon-mail" }
                if id == "bookmark" { row.icon = "emoji:1F600" }
                if id == "split-left" { row.splitPartnerGuid = "split-right" }
            }
        }
        let coordinator: OmniboxNativeQueryCoordinator<OmniboxNativeSearchSnapshot> = store.makeOmniboxQueryCoordinator()
        let storedScopeSnapshot: OmniboxNativeSearchSnapshot = try await withCheckedThrowingContinuation { continuation in
            let ticket = OmniboxQueryTicket(deadlineUptimeNanoseconds: UInt64.max)
            coordinator.submit(ticket: ticket, read: {
                try await store.readOmniboxSnapshot(profileID: "A", spaceID: "S", ticket: ticket)
            }, completion: { continuation.resume(with: $0.mapError { $0 as Error }) })
        }
        precondition(storedScopeSnapshot.pinScope == "profile")
        precondition(storedScopeSnapshot.pins.entities.map(\.entityID) == ["profile-pin"])
        let snapshot = try await snapshot(store, coordinator, pinScope: .space)
        precondition(snapshot.bookmarks.entities.map(\.entityID) == ["bookmark"])
        precondition(snapshot.pins.entities.map(\.entityID) == ["pin"])
        precondition(snapshot.pins.entities.first?.customIcon == "phi:phi-icon-mail")
        precondition(snapshot.bookmarks.entities.first?.customIcon == "emoji:1F600")
        precondition(storedScopeSnapshot.pins.entities.first?.customIcon == nil)
        precondition(snapshot.bookmarks.status == .complete && snapshot.pins.status == .complete,
                     "Foreign scope records must not consume native candidate budget")
        let profile = try await self.snapshot(store, coordinator, pinScope: .profile)
        precondition(profile.pins.entities.map(\.entityID) == ["profile-pin"])
        let app = try await self.snapshot(store, coordinator, pinScope: .app)
        precondition(app.pins.entities.map(\.entityID) == ["app-pin"])
        let selected = snapshot.pins.entities[0]
        let selectionTicket = OmniboxQueryTicket(deadlineUptimeNanoseconds: UInt64.max)
        let validated = try await store.performOmniboxSelection(ticket: selectionTicket,
            validate: { context, epoch in
                try OmniboxNativeSnapshotReader.validate(selected, expectedEpoch: snapshot.mutationEpoch,
                    expectedPinScope: snapshot.pinScope, context: context, profileID: "A", spaceID: "S",
                    pinScope: .space, epoch: epoch, ticket: selectionTicket)
            }, dispatch: { $0 })
        precondition(validated == selected)
        do {
            let _: OmniboxNativeEntity = try await store.performOmniboxSelection(ticket: selectionTicket,
                validate: { context, epoch in
                    try OmniboxNativeSnapshotReader.validate(selected, expectedEpoch: snapshot.mutationEpoch,
                        expectedPinScope: snapshot.pinScope, context: context, profileID: "B", spaceID: "S",
                        pinScope: .space, epoch: epoch, ticket: selectionTicket)
                }, dispatch: { _ in fatalError("Foreign scoped selection must never dispatch") })
            fatalError("Expected foreign scope refusal")
        } catch OmniboxNativeQueryError.unavailable {}
        await store.performBackgroundWriteAndWait { context in
            let profiles = try! context.fetch(FetchDescriptor<ProfileModel>())
            let row = TabDataModel(title: "Extra", guid: "extra", index: 0,
                url: URL(string: "https://example.com/extra")!, favicon: nil,
                createdDate: Date(), updatedDate: Date())
            context.insert(row)
            row.profile = profiles.first { $0.profileId == "A" }
            row.spaceId = "S"
            row.type = TabDataType.bookmark.rawValue
        }
        let overflow = try await self.snapshot(store, coordinator, pinScope: .space)
        precondition(overflow.bookmarks.status == .limitExceeded && overflow.bookmarks.entities.isEmpty,
                     "An incomplete kind must not publish its first N records")
        precondition(overflow.pins.status == .complete && overflow.pins.entities.count == 1,
                     "One kind's budget must not consume the other kind's quota")
        let afterUnrelatedWrite = try await store.performOmniboxSelection(ticket: selectionTicket,
            validate: { context, epoch in
                try OmniboxNativeSnapshotReader.validate(selected, expectedEpoch: snapshot.mutationEpoch,
                    expectedPinScope: snapshot.pinScope, context: context, profileID: "A", spaceID: "S",
                    pinScope: .space, epoch: epoch, ticket: selectionTicket)
            }, dispatch: { $0 })
        precondition(afterUnrelatedWrite == selected, "An unrelated write must not make a valid row stale")
        let tiny = try await self.snapshot(store, coordinator, pinScope: .space,
            limits: .init(candidatesPerKind: 1024, bytesPerKind: 1))
        precondition(tiny.bookmarks.status == .limitExceeded && tiny.pins.status == .limitExceeded)
        let full = try await self.snapshot(store, coordinator, pinScope: .space,
            limits: .init(candidatesPerKind: 1024, bytesPerKind: 512 * 1024))
        let exactPinBytes = try JSONEncoder().encode(full.pins).count
        let exact = try await self.snapshot(store, coordinator, pinScope: .space,
            limits: .init(candidatesPerKind: 1024, bytesPerKind: exactPinBytes))
        precondition(exact.pins.status == .complete)
        let short = try await self.snapshot(store, coordinator, pinScope: .space,
            limits: .init(candidatesPerKind: 1024, bytesPerKind: exactPinBytes - 1))
        precondition(short.pins.status == .limitExceeded && short.pins.entities.isEmpty)

        let metadataTicket = OmniboxQueryTicket(deadlineUptimeNanoseconds: UInt64.max)
        let decorated = try full.withRuntimeMetadata(ticket: metadataTicket) { entity in
            (entity.kind == .pin, entity.kind == .pin ? "https://example.com/current" : nil)
        }
        precondition(decorated.pins.entities.first?.isOpen == true)
        precondition(decorated.pins.entities.first?.currentURL == "https://example.com/current")
        precondition(decorated.pins.entities.first?.url == full.pins.entities.first?.url,
                     "Runtime metadata cannot replace the persisted action target")
        let activePin = full.pins.entities.first?.entityID
        let excluded = full.excluding(entityID: activePin)
        precondition(excluded.pins.entities.count == full.pins.entities.count - 1 &&
                     !excluded.pins.entities.contains { $0.entityID == activePin },
                     "The focused entity is not offered")
        precondition(excluded.bookmarks.entities.count == full.bookmarks.entities.count)
        let metadataOverflow = try full.withRuntimeMetadata(ticket: metadataTicket) { entity in
            (entity.kind == .pin, entity.kind == .pin ? String(repeating: "x", count: 512 * 1024) : nil)
        }
        precondition(metadataOverflow.pins.status == .limitExceeded && metadataOverflow.pins.entities.isEmpty)
        precondition(metadataOverflow.bookmarks.status == .complete,
                     "Post-decoration overflow remains isolated to its kind")
        let cancelledMetadata = OmniboxQueryTicket(deadlineUptimeNanoseconds: UInt64.max)
        do {
            _ = try full.withRuntimeMetadata(ticket: cancelledMetadata) { _ in
                cancelledMetadata.cancel()
                return (false, nil)
            }
            fatalError("Cancelled metadata must not publish a partial snapshot")
        } catch OmniboxNativeQueryError.cancelled {}
    }

    /// Space T of profile A: a one-way pinned pair (from `scopedSnapshot`), a
    /// three-pane pinned split whose list is on one member only, a damaged
    /// split, and a four-pane split bookmark.
    @MainActor
    static func splitSnapshot(_ store: LocalStore) async throws {
        await store.performBackgroundWriteAndWait { context in
            let profiles = try! context.fetch(FetchDescriptor<ProfileModel>())
            func insert(_ id: String, index: Int, type: TabDataType) -> TabDataModel {
                let row = TabDataModel(title: id, guid: id, index: index,
                    url: URL(string: "https://example.com/\(id)")!, favicon: nil,
                    createdDate: Date(), updatedDate: Date())
                context.insert(row)
                row.profile = profiles.first { $0.profileId == "A" }
                row.profileId = "A"
                row.spaceId = "T"
                row.type = type.rawValue
                return row
            }
            _ = insert("tri-c", index: 3, type: .pinnedTab)
            insert("tri-b", index: 2, type: .pinnedTab).splitPaneGuids = #"["tri-a","tri-b","tri-c"]"#
            _ = insert("tri-a", index: 1, type: .pinnedTab)
            insert("broken", index: 4, type: .pinnedTab).splitPaneGuids = #"["broken","missing"]"#
            let bookmark = insert("quad", index: 0, type: .bookmark)
            bookmark.secondaryUrl = URL(string: "https://example.com/second")
            bookmark.secondaryTitle = "Second"
            bookmark.splitExtraPanes = #"[{"url":"https://example.com/third","title":"Third"},{"url":"https://example.com/fourth"}]"#
        }
        let coordinator: OmniboxNativeQueryCoordinator<OmniboxNativeSearchSnapshot> = store.makeOmniboxQueryCoordinator()
        let snapshot = try await self.snapshot(store, coordinator, pinScope: .space, spaceID: "T",
            limits: .init(candidatesPerKind: 1024, bytesPerKind: 512 * 1024))
        precondition(snapshot.pins.status == .complete && snapshot.bookmarks.status == .complete,
                     "A damaged split leaves out one row, not the kind")
        let pins = Dictionary(uniqueKeysWithValues: snapshot.pins.entities.map { ($0.entityID, $0) })
        precondition(Set(pins.keys) == ["split-left", "tri-a"], "Each split is offered once, by its first member")
        precondition(pins["split-left"]?.panes?.map(\.title) == ["split-left", "split-right"])
        precondition(pins["split-left"]?.title == "split-left | split-right")
        precondition(pins["tri-a"]?.panes?.map(\.title) == ["tri-a", "tri-b", "tri-c"],
                     "Members follow sidebar order")
        precondition(pins["tri-a"]?.url == "https://example.com/tri-a")
        let bookmarks = snapshot.bookmarks.entities.filter(\.isSplit)
        precondition(bookmarks.map(\.entityID) == ["quad"])
        precondition(bookmarks.first?.panes?.map(\.title) == ["quad", "Second", "Third", "example.com"],
                     "A pane without a title falls back to its host")
        precondition(snapshot.bookmarks.entities.contains { $0.entityID == "other-space" && !$0.isSplit })

        guard let selected = pins["tri-a"] else { fatalError("Missing split") }
        let ticket = OmniboxQueryTicket(deadlineUptimeNanoseconds: UInt64.max)
        let validated = try await store.performOmniboxSelection(ticket: ticket,
            validate: { context, epoch in
                try OmniboxNativeSnapshotReader.validate(selected, expectedEpoch: snapshot.mutationEpoch,
                    expectedPinScope: snapshot.pinScope, context: context, profileID: "A", spaceID: "T",
                    pinScope: .space, epoch: epoch, ticket: ticket)
            }, dispatch: { $0 })
        precondition(validated == selected)
        await store.performBackgroundWriteAndWait { context in
            let rows = try! context.fetch(FetchDescriptor<TabDataModel>())
            rows.first { $0.guid == "tri-c" }?.title = "renamed"
        }
        do {
            let _: OmniboxNativeEntity = try await store.performOmniboxSelection(ticket: ticket,
                validate: { context, epoch in
                    try OmniboxNativeSnapshotReader.validate(selected, expectedEpoch: snapshot.mutationEpoch,
                        expectedPinScope: snapshot.pinScope, context: context, profileID: "A", spaceID: "T",
                        pinScope: .space, epoch: epoch, ticket: ticket)
                }, dispatch: { _ in fatalError("A changed split must not dispatch") })
            fatalError("Expected a changed member to make the split stale")
        } catch OmniboxNativeQueryError.unavailable {}
    }

    @MainActor
    static func snapshot(_ store: LocalStore,
                         _ coordinator: OmniboxNativeQueryCoordinator<OmniboxNativeSearchSnapshot>,
                         pinScope: PinnedTabScope, spaceID: String = "S",
                         limits: OmniboxNativeSnapshotReader.Limits = .init(candidatesPerKind: 1, bytesPerKind: 512 * 1024)
    ) async throws -> OmniboxNativeSearchSnapshot {
        try await withCheckedThrowingContinuation { continuation in
            let ticket = OmniboxQueryTicket(deadlineUptimeNanoseconds: UInt64.max)
            coordinator.submit(ticket: ticket, read: {
                try await store.readForOmnibox { context, epoch in
                    try OmniboxNativeSnapshotReader.read(context: context, profileID: "A", spaceID: spaceID,
                        pinScope: pinScope, epoch: epoch, ticket: ticket,
                        limits: limits)
                }
            }, completion: { continuation.resume(with: $0.mapError { $0 as Error }) })
        }
    }
}
