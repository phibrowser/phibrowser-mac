// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if !PHI_OSS_BUILD
import Foundation
import PhiDataCore

/// The bounded wait of the bind for a mount's first data
/// (docs/phi-data-core.md, "The bounded wait").
///
/// Invariant: the work that the main thread waits for (the previous close of
/// the account, the mount, the subscription to the changes and the first
/// reads) never waits for the main actor or the main queue. It runs off the
/// main thread and hands its result over with `DataCoreMountHandoff.deliver`;
/// the main thread builds the read model itself after the wait. A hop to the
/// main actor on that path would hold the mount until the deadline on every
/// launch.
enum DataCoreColdStart {
    /// How long the bind waits: the owner's "about half a second" (decision
    /// of 2026-11-17 on open point 18 of the core's M5 plan). On a timeout
    /// the bind goes on as before and the read model loads later.
    static let deadline: DispatchTimeInterval = .milliseconds(500)

    /// The families read before the bind returns: what the readers at bind
    /// need at once, the strip with the default Space, the Profiles that own
    /// the Spaces, the URL rules of the routing cache, and the ten synced
    /// settings, so that a bind to another store shows that store's layout
    /// and theme in the windows that it builds (docs/phi-data-core.md, "The
    /// synced settings"), and since step P2 the Pins (decision G), so that a
    /// window that a restore builds at bind matches its Pins and its tabs
    /// bound to Pins at once (`DataCorePinStore` answers from the model before
    /// its first delivery; the images follow). The bookmarks load after the
    /// bind: they can be large and nothing at bind needs them.
    static let families: [Phi_Host_V1_Family] = [.profiles, .spaces, .pins, .rules, .settings]
}

/// How a bounded wait for a mount's first data ended.
enum DataCoreFirstWait: Equatable, Sendable {
    /// The read model holds the first data.
    case loaded
    /// The store is not mounted (its admission refused it); nothing was waited for.
    case refused
    /// The mount failed before the deadline; a later open tries again.
    case failed
    /// The deadline passed; the read model loads when the data comes.
    case timedOut
}

/// The session's changes from the subscription on. It is the session's only
/// change observer: it is installed before the first reads, keeps every change
/// until the read model takes them, and then hands each one on. A change that
/// lands between the first reads and the read model is therefore never lost.
final class DataCoreChangeFeed: @unchecked Sendable {
    typealias Family = Phi_Host_V1_Family
    typealias Change = (families: Set<Family>, revision: Int64)

    private let lock = NSLock()
    private var recorded: [Change] = []
    private var sink: (@Sendable (Set<Family>, Int64) -> Void)?

    init(session: AccountSession) {
        session.onChange { [self] families, revision in receive(families, revision) }
    }

    private func receive(_ families: Set<Family>, _ revision: Int64) {
        let forward = lock.withLock { () -> (@Sendable (Set<Family>, Int64) -> Void)? in
            if let sink { return sink }
            recorded.append((families, revision))
            return nil
        }
        forward?(families, revision)
    }

    /// The changes kept so far, in order; every later change goes to `sink`.
    func attach(_ sink: @escaping @Sendable (Set<Family>, Int64) -> Void) -> [Change] {
        lock.withLock {
            let kept = recorded
            recorded = []
            self.sink = sink
            return kept
        }
    }

    /// The changes kept and not taken yet.
    var keptCount: Int {
        lock.withLock { recorded.count }
    }
}

/// A mount's first data, read off the main thread.
struct DataCoreFirstData: @unchecked Sendable {
    let session: AccountSession
    let feed: DataCoreChangeFeed
    /// The families that were read; a read that failed is missing and loads
    /// later.
    let snapshots: [Phi_Host_V1_Family: Phi_Host_V1_Snapshot]

    /// Subscribes to the changes first and reads after, so every change is in
    /// a snapshot or kept by the feed. It never waits for the main actor.
    static func read(_ session: AccountSession,
                     families: [Phi_Host_V1_Family] = DataCoreColdStart.families) async -> DataCoreFirstData {
        let feed = DataCoreChangeFeed(session: session)
        var snapshots: [Phi_Host_V1_Family: Phi_Host_V1_Snapshot] = [:]
        for family in families {
            if let snapshot = try? await session.refresh(family) {
                snapshots[family] = snapshot
            }
        }
        return DataCoreFirstData(session: session, feed: feed, snapshots: snapshots)
    }
}

/// Hands one mount's result from the mount's thread to the main thread. The
/// result is installed on the main actor exactly once: by a waiter that got it
/// in time, or else by the late install that every successful result
/// schedules.
final class DataCoreMountHandoff<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchGroup()
    private var result: Result<Value, Error>?
    private var installed = false
    private let install: @MainActor (Value) -> Void

    init(install: @escaping @MainActor (Value) -> Void) {
        self.install = install
        done.enter()
    }

    /// The mount's result, from any thread but the main one. Only the first
    /// call counts.
    func deliver(_ result: Result<Value, Error>) {
        let first = lock.withLock { () -> Bool in
            guard self.result == nil else { return false }
            self.result = result
            return true
        }
        guard first else { return }
        done.leave()
        if case .success = result {
            Task { @MainActor in self.installIfNeeded() }
        }
    }

    /// Installs a successful result unless it was installed.
    @MainActor
    func installIfNeeded() {
        let value = lock.withLock { () -> Value? in
            guard !installed, case .success(let value)? = result else { return nil }
            installed = true
            return value
        }
        if let value {
            install(value)
        }
    }

    /// Waits on the main thread at most `timeout` for the result and installs
    /// it. The wait needs nothing of the main actor: the result comes from
    /// another thread (the invariant of `DataCoreColdStart`).
    @MainActor
    func wait(_ timeout: DispatchTimeInterval) -> DataCoreFirstWait {
        guard done.wait(timeout: .now() + timeout) == .success else { return .timedOut }
        switch lock.withLock({ result }) {
        case .success?:
            installIfNeeded()
            return .loaded
        case .failure?:
            return .failed
        case nil:
            return .timedOut
        }
    }

    var isInstalled: Bool {
        lock.withLock { installed }
    }
}

/// What an open started: no mount at all, or a mount whose result comes.
enum DataCoreMountStart<Value: Sendable> {
    case refused
    case mounting(DataCoreMountHandoff<Value>)

    /// Returns at once for a refused store and otherwise waits at most
    /// `timeout`.
    @MainActor
    func waitForFirstData(_ timeout: DispatchTimeInterval) -> DataCoreFirstWait {
        switch self {
        case .refused:
            return .refused
        case .mounting(let handoff):
            return handoff.wait(timeout)
        }
    }
}
#endif
