// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore

/// What the Space effects need of the app's windows. The app's one is
/// `DataCoreAppSpaceWindows`, over `SpaceManager`; a test brings a fake.
protocol DataCoreSpaceWindows: Sendable {
    /// Whether the windows are this mount's: the signed-in account is the
    /// mount's and the Space manager is bound to it.
    func isCurrent() async -> Bool
    /// Whether an import into the account runs; nil when the app cannot say.
    func importing() async -> Bool?
    /// Whether a window shows the Space or can return to it (a window of a
    /// slot, or a parked window); nil when the app cannot say.
    func showsSpace(_ space: String) async -> Bool?
    /// Takes every window off the Space and drops its parked windows.
    /// Whether every retreat succeeded. It removes no row and deletes no
    /// Space.
    func takeWindowsOff(_ space: String) async -> Bool
}

/// The two Space effects of a deletion (docs/phi-data-core.md, "Effects the
/// app answers"): `observeSpace` and `hideSpace`. The core owns the
/// deletion, the last-Space rule, the default role and the cascade; the app
/// only says whether it can observe the Space and takes windows off it.
final class DataCoreSpaceEffects: Sendable {
    /// How long a hide may take before the app answers that it cannot tell.
    static let hideDeadline: Duration = .seconds(30)

    private let windows: DataCoreSpaceWindows
    private let deadline: Duration

    init(windows: DataCoreSpaceWindows, deadline: Duration = DataCoreSpaceEffects.hideDeadline) {
        self.windows = windows
        self.deadline = deadline
    }

    static func handles(_ effect: Phi_Host_V1_Effect) -> Bool {
        switch effect.kind {
        case .observeSpace?, .hideSpace?: return true
        default: return false
        }
    }

    func answer(_ effect: Phi_Host_V1_Effect) async -> Phi_Host_V1_EffectCompletion {
        switch effect.kind {
        case .observeSpace?:
            // "The host cannot observe the Space": another account's windows,
            // or an import that the app cannot read.
            guard await windows.isCurrent(), let importing = await windows.importing() else {
                return effect.spaceUnavailable()
            }
            return effect.spacePresent(importing: importing)
        case .hideSpace(let hide)?:
            return await self.hide(effect, hide)
        default:
            return effect.declined()
        }
    }

    /// HIDDEN only when no window of the Space is left. NOT_HIDDEN ("the
    /// windows stay ... the operation is finished") is never answered: the
    /// contract names no case in which this app keeps that promise, so a
    /// failed retreat, another account and a passed deadline are UNKNOWN,
    /// which keeps the deletion open.
    private func hide(_ effect: Phi_Host_V1_Effect, _ hide: Phi_Host_V1_HideSpace) async -> Phi_Host_V1_EffectCompletion {
        guard await windows.isCurrent() else { return effect.spaceHidden(.unknown) }
        if hide.lookup {
            // "say whether the windows left the Space then, and take them off
            // now when the host can no longer tell": what shows now tells.
            switch await windows.showsSpace(hide.space) {
            case false?: return effect.spaceHidden(.hidden)
            case nil: return effect.spaceHidden(.unknown)
            case true?: break
            }
        }
        let windows = windows
        let space = hide.space
        let finished = await Self.within(deadline) { await windows.takeWindowsOff(space) }
        guard finished == true, await windows.showsSpace(space) == false else {
            return effect.spaceHidden(.unknown)
        }
        return effect.spaceHidden(.hidden)
    }

    /// The value of `body`, or nil when the deadline passes first. A body
    /// that never ends is left running; its value is dropped.
    static func within<T: Sendable>(_ deadline: Duration,
                                    _ body: @escaping @Sendable () async -> T) async -> T? {
        let first = DataCoreOnce()
        return await withCheckedContinuation { continuation in
            Task {
                let value = await body()
                if first.take() { continuation.resume(returning: value) }
            }
            Task {
                try? await Task.sleep(for: deadline)
                if first.take() { continuation.resume(returning: nil) }
            }
        }
    }
}

/// A bounded wait on the calling thread for work that needs no thread of the
/// caller (the closes of the mounts at termination, which run detached and
/// need no main actor: `AccountDataCore.close`). Whether `body` ended within
/// `timeout`; a body that does not end goes on in the background.
enum DataCoreBlockingWait {
    static func wait(within timeout: Duration, _ body: @escaping @Sendable () async -> Void) -> Bool {
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached {
            await body()
            semaphore.signal()
        }
        let (seconds, attoseconds) = timeout.components
        let nanoseconds = Double(seconds) * 1e9 + Double(attoseconds) / 1e9
        return semaphore.wait(timeout: .now() + .nanoseconds(Int(nanoseconds))) == .success
    }
}

/// True for the first caller only.
final class DataCoreOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false

    func take() -> Bool {
        lock.withLock {
            defer { taken = true }
            return !taken
        }
    }
}
