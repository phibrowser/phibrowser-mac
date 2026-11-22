// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// Where the data core keeps its files in a process that hosts XCTest (step
/// T; docs/phi-data-core.md, "The app-hosted tests and the core"). The
/// app-hosted tests run inside the app itself, so a `SpaceManager` that a
/// test binds to an account mounts that account's core store; without this,
/// the store (and the device's native Profile record) would land in the test
/// host's real Application Support. In a process that hosts XCTest every
/// account's core directory and the native Profile record are redirected,
/// without any opt-in, to one temporary directory of that process, so no test
/// can mount a store under the real data folder by forgetting a setup step.
///
/// Why a runtime check and not a compile flag: the app-hosted tests run the
/// app binary of the scheme's test configuration (`Debug`, and `OpenSource`
/// for the open-source scheme), and `DEBUG` is also set in the configuration
/// that Nightly builds ship with, so no compile condition separates the test
/// host from a shipping app. A shipping app never loads XCTest and Xcode does
/// not start it with the test environment, so the redirection does not apply
/// there in normal use. It is not unreachable: a shipping app that is started
/// with one of the three environment variables below gets the temporary root,
/// reads and writes nothing of the real data folder and shows an empty store.
/// That is accepted as the price of a seam without opt-in.
enum DataCoreTestIsolation {
    /// Whether this process hosts XCTest: Xcode's test environment is set for
    /// the host, or the XCTest framework is loaded.
    static let isHostingTests: Bool = {
        let environment = ProcessInfo.processInfo.environment
        return environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil
            || NSClassFromString("XCTestCase") != nil
    }()

    /// The process's temporary root that stands for the Application Support
    /// data folder of the core in a test run.
    static let root: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("phi-hosted-tests-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)",
                                isDirectory: true)

    /// The account directory that the core uses: `real` in the app, a
    /// directory under `root` in a test run.
    static func accountDirectory(_ real: URL, accountID: String) -> URL {
        guard isHostingTests else { return real }
        return root.appendingPathComponent("users", isDirectory: true)
            .appendingPathComponent(accountID, isDirectory: true)
    }

    /// The directory of the device's native Profile record: `real` in the
    /// app, `root` in a test run.
    static func userDataDirectory(_ real: URL) -> URL {
        isHostingTests ? root : real
    }
}
