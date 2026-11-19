// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// Counts the installs of a hand-over.
private final class Installs: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    var count: Int { lock.withLock { _count } }

    func add() {
        lock.withLock { _count += 1 }
    }
}

/// The read model that an install built, and the store under it.
@MainActor
private final class Mounted {
    var model: DataCoreReadModel?
}

private final class StoreSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var _store: TemporaryStore?
    var store: TemporaryStore? { lock.withLock { _store } }

    func set(_ store: TemporaryStore) {
        lock.withLock { _store = store }
    }
}

private struct MountFailed: Error {}

/// The hand-over as `AccountDataCore` builds it: the install makes the read
/// model from the first data on the main actor.
@MainActor
private func handoff(_ installs: Installs, _ mounted: Mounted) -> DataCoreMountHandoff<DataCoreFirstData> {
    DataCoreMountHandoff { first in
        installs.add()
        let model = DataCoreReadModel(session: first.session)
        model.start(first: first)
        mounted.model = model
    }
}

/// A mount off the main thread as `AccountDataCore` runs it: a real store with
/// its first rows, the first data read, and the result handed over after
/// `delay`.
private func mount(into slot: StoreSlot, delay: Duration = .zero,
                   _ handoff: DataCoreMountHandoff<DataCoreFirstData>) {
    Task.detached {
        do {
            let store = try await TemporaryStore()
            slot.set(store)
            try await store.writeFirstRows()
            let first = await DataCoreFirstData.read(store.session)
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            handoff.deliver(.success(first))
        } catch {
            handoff.deliver(.failure(error))
        }
    }
}

/// Runs the main run loop until `condition` holds, at most `seconds`.
private func spin(until condition: () -> Bool, seconds: Double = 10) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while !condition(), Date() < end {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    return condition()
}

private func close(_ slot: StoreSlot, _ test: XCTestCase) {
    let closed = test.expectation(description: "closed")
    Task.detached {
        await slot.store?.close()
        closed.fulfill()
    }
    test.wait(for: [closed], timeout: 10)
}

private func milliseconds(since start: DispatchTime) -> UInt64 {
    (DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
}

/// The bounded wait of the bind (docs/phi-data-core.md, "The bounded wait").
/// The synchronous tests run on the main thread and block it as the bind does.
final class ColdStartTests: XCTestCase {
    func testTheBoundedWaitOnTheMainThreadLoadsTheModelBeforeItReturns() {
        XCTAssertTrue(Thread.isMainThread)
        let installs = Installs()
        let mounted = MainActor.assumeIsolated { Mounted() }
        let slot = StoreSlot()
        let handover = MainActor.assumeIsolated { handoff(installs, mounted) }
        mount(into: slot, handover)
        // The main thread waits while the mount and the first reads run; a
        // path that needed the main actor would end at this deadline, which
        // is the test's own timeout.
        let outcome = MainActor.assumeIsolated { handover.wait(.seconds(10)) }
        XCTAssertEqual(outcome, .loaded)
        MainActor.assumeIsolated {
            guard let model = mounted.model else { return XCTFail("no read model after the wait") }
            // The four families of the wait are loaded when it returns, from
            // the first data and without a new read.
            for family in DataCoreColdStart.families {
                XCTAssertTrue(model.isLoaded(family), "\(family)")
            }
            XCTAssertEqual(model.spaces?.spaces.map(\.id), ["default-space"])
            XCTAssertEqual(model.spaces?.defaultSpace, "default-space")
            XCTAssertEqual(model.profiles?.profiles.map(\.id), ["Default"])
            XCTAssertNotNil(model.rules)
            XCTAssertEqual(model.settings?.settings.count, 10)
            // The others load after the bind.
            XCTAssertFalse(model.isLoaded(.bookmarks))
        }
        XCTAssertEqual(installs.count, 1)
        // The late install that the result scheduled finds it installed.
        XCTAssertTrue(spin(until: {
            MainActor.assumeIsolated {
                DataCoreReadModel.families.allSatisfy { mounted.model?.isLoaded($0) == true }
            }
        }))
        XCTAssertEqual(installs.count, 1)
        MainActor.assumeIsolated { mounted.model?.end() }
        close(slot, self)
    }

    func testAWaitThatMissesTheDeadlineReturnsAtItAndTheLateResultLoadsOnce() {
        let installs = Installs()
        let mounted = MainActor.assumeIsolated { Mounted() }
        let slot = StoreSlot()
        let handover = MainActor.assumeIsolated { handoff(installs, mounted) }
        mount(into: slot, delay: .milliseconds(700), handover)
        let start = DispatchTime.now()
        let outcome = MainActor.assumeIsolated { handover.wait(.milliseconds(100)) }
        let waited = milliseconds(since: start)
        XCTAssertEqual(outcome, .timedOut)
        XCTAssertGreaterThanOrEqual(waited, 100)
        XCTAssertLessThan(waited, 500)
        XCTAssertEqual(installs.count, 0)
        MainActor.assumeIsolated { XCTAssertNil(mounted.model) }
        // The late result becomes the read model on the main actor.
        XCTAssertTrue(spin(until: { installs.count == 1 }))
        XCTAssertTrue(spin(until: {
            MainActor.assumeIsolated { mounted.model?.isLoaded(.spaces) == true }
        }))
        MainActor.assumeIsolated {
            XCTAssertEqual(mounted.model?.spaces?.spaces.map(\.id), ["default-space"])
            // A wait and an install after it change nothing.
            XCTAssertEqual(handover.wait(.seconds(1)), .loaded)
            handover.installIfNeeded()
            XCTAssertTrue(handover.isInstalled)
        }
        _ = spin(until: { false }, seconds: 0.3)
        XCTAssertEqual(installs.count, 1)
        MainActor.assumeIsolated { mounted.model?.end() }
        close(slot, self)
    }

    func testARefusedStoreAndAFailedMountReturnAtOnce() {
        let installs = Installs()
        var start = DispatchTime.now()
        let refused = MainActor.assumeIsolated {
            DataCoreMountStart<Int>.refused.waitForFirstData(.seconds(5))
        }
        XCTAssertEqual(refused, .refused)
        XCTAssertLessThan(milliseconds(since: start), 100)
        let handover = MainActor.assumeIsolated {
            DataCoreMountHandoff<Int> { _ in installs.add() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) {
            handover.deliver(.failure(MountFailed()))
            // Only the first result counts.
            handover.deliver(.success(1))
        }
        start = DispatchTime.now()
        let failed = MainActor.assumeIsolated { handover.wait(.seconds(5)) }
        XCTAssertEqual(failed, .failed)
        XCTAssertLessThan(milliseconds(since: start), 1000)
        _ = spin(until: { false }, seconds: 0.2)
        XCTAssertEqual(installs.count, 0)
        XCTAssertFalse(handover.isInstalled)
    }
}

@MainActor
final class ColdStartChangeTests: XCTestCase {
    /// A change between the first reads and the read model is kept by the
    /// feed and read again after the first data: the model never stays on the
    /// first snapshot and never goes back to it.
    func testAChangeBetweenTheFirstReadsAndTheModelIsNotLost() async throws {
        let store = try await TemporaryStore()
        try await store.writeFirstRows()
        let first = await DataCoreFirstData.read(store.session)
        XCTAssertEqual(first.snapshots[.spaces]?.spaces.spaces.map(\.id), ["default-space"])
        XCTAssertNil(first.snapshots[.bookmarks])
        // A change after the reads, before the read model exists.
        let made = try await store.session.execute(operation: UUID(), createSpace("Work"))
        guard case .spaceCreated(let work)? = made.kind else { return XCTFail("\(made)") }
        await eventually { first.feed.keptCount >= 1 }
        let model = DataCoreReadModel(session: store.session)
        var revisions: [Int64] = []
        let watch = model.published.filter { $0 == .spaces }.sink { _ in
            if let revision = model.spaces?.revision { revisions.append(revision) }
        }
        model.start(first: first)
        // The first snapshot is the model's at once.
        XCTAssertEqual(model.spaces?.spaces.map(\.id), ["default-space"])
        XCTAssertEqual(first.feed.keptCount, 0)
        // The kept change is read after it.
        await eventually { model.spaces?.spaces.map(\.id) == ["default-space", work.id] }
        // A change after the start comes through the feed as before.
        let next = try await store.session.execute(operation: UUID(), createSpace("Play"))
        guard case .spaceCreated(let play)? = next.kind else { return XCTFail("\(next)") }
        await eventually { model.spaces?.spaces.map(\.id) == ["default-space", work.id, play.id] }
        await eventually { DataCoreReadModel.families.allSatisfy { model.isLoaded($0) } }
        XCTAssertEqual(revisions, revisions.sorted())
        XCTAssertGreaterThanOrEqual(revisions.count, 3)
        watch.cancel()
        model.end()
        await store.close()
    }

    /// A model that ended before its start publishes and loads nothing.
    func testAModelThatEndedBeforeItsStartTakesNothing() async throws {
        let store = try await TemporaryStore()
        let first = await DataCoreFirstData.read(store.session)
        let model = DataCoreReadModel(session: store.session)
        // A close ends the model from any thread.
        await Task.detached { model.end() }.value
        model.start(first: first)
        XCTAssertTrue(model.isEnded)
        XCTAssertNil(model.spaces)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(DataCoreReadModel.families.contains { model.isLoaded($0) })
        await store.close()
    }
}
