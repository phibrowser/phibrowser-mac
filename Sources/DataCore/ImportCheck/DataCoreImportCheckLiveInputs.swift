// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// The decisions inside the app's live environment of the import check
/// (`DataCoreImportCheckScheduler.liveEnvironment`), as functions of their
/// inputs so that the hostless tests run the same code that the app does
/// (docs/data-core-import-check.md). The first run on a device found two of
/// them wrong while every injected test passed.
enum DataCoreImportCheckLiveInputs {
    /// Whether the build's switch lets a check run. The official Canary build
    /// has no switch (`needsRemoteSwitch` is false) and never asks the flag;
    /// a release build runs the check only while the remote flag is enabled.
    static func enabled(needsRemoteSwitch: Bool, remoteFlag: () -> Bool) -> Bool {
        !needsRemoteSwitch || remoteFlag()
    }

    /// Whether the guest data migration is pending, from a journal read that
    /// returns nil without a journal: no journal is not pending, a journal is,
    /// and a journal that cannot be read counts as pending. (`try?` would
    /// flatten the optional that the read returns, and "no journal" would
    /// then read as "unreadable".)
    static func guestMigrationPending<Journal>(_ load: () throws -> Journal?) -> Bool {
        do {
            return try load() != nil
        } catch {
            return true
        }
    }

    /// The free bytes of the volume that holds `url` (or its nearest existing
    /// ancestor, as the work root may not exist yet): the volume's available
    /// capacity as it is. The capacity "for opportunistic usage" keeps a
    /// reserve of many gigabytes (a volume with 12.3 GB free of 80 GB
    /// answered 50 MB), which would skip every user whose disk is fairly
    /// full; the check keeps its own reserve
    /// (`DataCoreImportCheck.reservedFreeBytes`). Nil when it cannot be read.
    static func availableBytes(at url: URL, fileManager: FileManager = .default) -> Int64? {
        var probe = url.standardizedFileURL
        while !fileManager.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            probe.deleteLastPathComponent()
        }
        guard let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
              let capacity = values.volumeAvailableCapacity else { return nil }
        return Int64(capacity)
    }

    /// The sync backend identity of an account's core store for the build's
    /// sync host, as the integration branch names it
    /// (`DataCoreSyncBackend.identity`): `staging` for the staging host,
    /// `production` otherwise.
    static func backend(syncBaseURL: String) -> String {
        URL(string: syncBaseURL)?.host?.hasPrefix("sync.stag.") == true ? "staging" : "production"
    }

    /// The parent of the check's run directories: `data-core-import-check`
    /// in the app's Caches directory, outside the data root.
    static func workRoot(cachesDirectory: String) -> URL {
        URL(fileURLWithPath: cachesDirectory, isDirectory: true)
            .appendingPathComponent("data-core-import-check", isDirectory: true)
    }
}
