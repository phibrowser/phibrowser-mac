// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// The safety guards of the data core's integration branch over the flows that
/// copy, replace or remove the data folder (core open point 17; the
/// coordinator's decisions of 2026-11-22; docs/phi-data-core.md, "The data
/// folder guards (G)"). Each guard only refuses or closes; none deletes or
/// rewrites user data, and each is to be lifted when the core's export and
/// staged restore exist.
enum DataCoreDataGuards {
    /// E3: "Back Up Phi User Data" leaves the browser data out. The archive
    /// would copy the core's live store file by file together with its
    /// control state, which the core keeps out of any backup, and nothing can
    /// restore it correctly yet.
    static let backsUpBrowserData = false

    /// I1: "Import Phi User Data" is refused. An import reads only the legacy
    /// stores of the archive, rewrites no Profile ID in the core's store, puts
    /// back another store's identity and enrollment, and replaces the folder
    /// under a mounted store.
    static let importsUserData = false

    /// T1: whether a restore of Phi's Time Machine may run. A restore puts
    /// back the core's control state with its data (an in-place rollback the
    /// core cannot detect) and installs the package of the backup. Whether
    /// that package predates the core cannot be told reliably: a backup
    /// record carries the package's version and build, and the builds of this
    /// branch use the same version and build scheme as the builds before it,
    /// so no number marks the first package with the core. Every restore is
    /// therefore refused on this branch; the snapshots themselves stay.
    static let restoresTimeMachineBackups = false

    /// Whether the deferred legacy guest import (the recovery of a pending
    /// guest-migration journal that an earlier version left) may run for an
    /// account whose `Account.localStorage` is at `localStoreDirectory`: never
    /// when that is the account's legacy-format shell, which it always is on
    /// this branch (M6-6). The import would write the guest's legacy rows into
    /// the shell, where nothing reads them, and add the guest's themes to the
    /// account's live defaults. The journal and the guest's legacy data stay
    /// as they are; their import is the core's M6 owner question 7.
    static func legacyGuestImportMayRun(localStoreDirectory: URL, accountDirectory: URL) -> Bool {
        localStoreDirectory.standardizedFileURL
            != DataCoreAdmission.legacyShellDirectory(in: accountDirectory).standardizedFileURL
    }

    /// Whether the recovery of an older guest import journal may write the
    /// target account's legacy store: not when the core has claimed the
    /// account's directory (`core/claim.json`, `DataCoreAdmission`), since
    /// nothing reads that store any more and a write there would only put
    /// rows that the core never sees beside the account's data.
    static func guestRecoveryMayWriteTarget(accountDirectory: URL, fileManager: FileManager = .default) -> Bool {
        !coreOwns(accountDirectory: accountDirectory, fileManager: fileManager)
    }

    /// Whether the core has claimed the account's directory. The legacy
    /// store of such an account refuses every writer job that changes its
    /// rows (`LocalStoreActor.refuseWrites`).
    static func coreOwns(accountDirectory: URL, fileManager: FileManager = .default) -> Bool {
        let claim = accountDirectory
            .appendingPathComponent(DataCoreAdmission.directoryName, isDirectory: true)
            .appendingPathComponent(DataCoreAdmission.claimFileName)
        return fileManager.fileExists(atPath: claim.path)
    }

    /// C1 (clear data): how long the closes of the core's mounts may take
    /// before the data folder is moved aside, as account deletion waits.
    static let closeBeforeClearing: Duration = .seconds(5)
}
