// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if !PHI_OSS_BUILD
import Foundation

/// Decides whether an update Sparkle fetched earlier is still the one to offer.
///
/// Sparkle downloads an update in the background and holds it until the user
/// installs it or quits. While it holds one, every check resumes that update
/// and the feed is never read again, so a build published later is only found
/// after the held one is installed. Before a held update is offered, this type
/// asks the feed for its newest build; when that is newer, the held update is
/// dropped (Sparkle's documented reply for that is "skip") and an ordinary
/// check then finds, downloads and offers the newest build.
///
/// It owns only the decision and its small amount of state. `AppController`
/// applies the decision to Sparkle; see `AppController+Sparkle.swift`.
@MainActor
final class StagedUpdateRefresh {
    enum Decision: Equatable {
        /// Offer the held update as it is.
        case present
        /// The feed has a newer build: drop the held update.
        case replace
        /// The held update is already being dropped: offer nothing.
        case wait
    }

    enum Step: Equatable {
        /// Ask Sparkle, without any UI, what it would offer now.
        case probe
        /// The held update is gone: run the check that fetches the newest build.
        case check(userInitiated: Bool)
        /// The held update could not be dropped: offer it as it is.
        case offerHeld
    }

    /// The dropped installer removes its copy of the app before it exits, and
    /// until then Sparkle keeps resuming it. One second between probes covers
    /// the usual case; `maximumProbes` bounds the unusual one.
    nonisolated static let stepDelay: TimeInterval = 1
    nonisolated static let maximumProbes = 20

    private enum Phase {
        /// The reply that drops the held update has been sent.
        case dropping
        /// Probing until Sparkle no longer resumes the dropped update.
        case probing
        /// The check that fetches the newest build is running.
        case checking
    }

    private struct Replacement {
        let version: String
        let userInitiated: Bool
        var phase = Phase.dropping
        var probesLeft = StagedUpdateRefresh.maximumProbes
    }

    private var replacement: Replacement?
    /// A held update whose installer did not go away when dropped. For the rest
    /// of this run it is offered as it is, so the user can always install it.
    private var keptVersion: String?
    private var foundVersion: String?
    private var endedCycles = 0
    private let newestVersion: @MainActor () async -> String?

    /// - Parameter newestVersion: The newest build number in the feed, or nil
    ///   when it cannot be read.
    init(newestVersion: @escaping @MainActor () async -> String?) {
        self.newestVersion = newestVersion
    }

    /// True from the moment a held update is dropped until the check that
    /// replaces it has ended.
    var isReplacing: Bool { replacement != nil }

    /// True only while the reply that drops the held update is being handled,
    /// which tells that reply apart from the user skipping the build offered next.
    var isDroppingHeldUpdate: Bool { replacement?.phase == .dropping }

    /// Call before Sparkle offers an update it fetched earlier.
    /// - Parameters:
    ///   - version: Build number of the held update.
    ///   - userInitiated: Whether the user asked for the check that offers it.
    func decide(version: String, userInitiated: Bool) async -> Decision {
        if version == keptVersion {
            return .present
        }
        if let dropped = replacement, dropped.version == version {
            return .wait
        }

        replacement = nil
        let cycle = endedCycles
        guard let newest = await newestVersion(),
              UpdateFeedProbe.isVersion(newest, newerThan: version) else {
            return .present
        }
        // The cycle ended while the feed was being read, so the offer is gone
        // and there is no reply left to drop the update with.
        guard cycle == endedCycles else { return .present }
        replacement = Replacement(version: version, userInitiated: userInitiated)
        return .replace
    }

    /// Call when Sparkle reports the update a cycle found, resumed ones included.
    func cycleFound(version: String) {
        foundVersion = version
    }

    /// Call when any update cycle ends. Returns what to do next, or nil when no
    /// replacement is under way or it has just finished.
    /// - Parameter resumeFailed: The cycle failed to resume an installer, which
    ///   happens when the installer exits while Sparkle is asking it.
    func cycleEnded(resumeFailed: Bool) -> Step? {
        endedCycles += 1
        let found = foundVersion
        foundVersion = nil
        guard var dropped = replacement else { return nil }

        switch dropped.phase {
        case .dropping:
            dropped.phase = .probing
            dropped.probesLeft -= 1
            replacement = dropped
            return .probe
        case .probing:
            if resumeFailed || found == dropped.version {
                guard dropped.probesLeft > 0 else {
                    // The installer never went away. Keep its update, and show
                    // it now to the user who is waiting on a click.
                    replacement = nil
                    keptVersion = dropped.version
                    return dropped.userInitiated ? .offerHeld : nil
                }
                dropped.probesLeft -= 1
                replacement = dropped
                return .probe
            }
            dropped.phase = .checking
            replacement = dropped
            return .check(userInitiated: dropped.userInitiated)
        case .checking:
            replacement = nil
            return nil
        }
    }
}
#endif
