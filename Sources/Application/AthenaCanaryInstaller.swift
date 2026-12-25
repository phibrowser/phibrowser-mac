// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if ATHENA_CANARY_TRIAL
import Foundation

/// Sparkle may install when the browser quits even if there was no
/// explicit request to relaunch. Downloads alone are not an install.
enum PairedUpdateState: Equatable {
    case idle, staged, draining, released
    enum Event { case stage, terminate, refused, drained, cancelled }

    func next(_ event: Event) -> Self {
        switch (self, event) {
        case (_, .cancelled): return .idle
        case (.idle, .stage), (.draining, .refused): return .staged
        case (.staged, .terminate): return .draining
        case (.draining, .drained): return .released
        default: return self
        }
    }

    var permitsLaunch: Bool { self == .idle || self == .staged }
}

enum AthenaCanaryInstaller {
    static let identifier = AthenaPairIdentity.bundleIdentifier
    private static let appName = AthenaPairIdentity.appName + ".app"

    // Only signed bundle metadata selects a local pair. Canary preferences
    // are shared with regular builds and cannot opt a release out of updates.
    static func isLocalTrial(_ bundle: Bundle) -> Bool {
        bundle.infoDictionary?["AthenaLocalPairedTrial"] as? Bool == true
    }

    static var installURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
            .appendingPathComponent(appName, isDirectory: true)
    }

    static var candidateURLs: [URL] {
        let applications = URL(fileURLWithPath: "/Applications", isDirectory: true)
        var candidates = [installURL, applications.appendingPathComponent(appName, isDirectory: true)]
        #if NIGHTLY_BUILD
        // Where the first Canary trials were unpacked.
        candidates.append(applications.appendingPathComponent("Phi Athena Canary Trial").appendingPathComponent(appName, isDirectory: true))
        #endif
        candidates.append(Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent(appName, isDirectory: true))
        return candidates
    }

    private static func verified(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path) &&
            AgentPeerIdentity.verifiesCompanion(at: url, identifier: identifier)
    }

    struct Prepared {
        let url: URL
        let stoppedOlderInstance: Bool
    }

    // Athena uses numeric timestamp builds. Read the file directly so that
    // Foundation's bundle cache cannot return the version from before a swap.
    enum Failure: Error { case newerIncompatibleCompanion }

    struct Build: Equatable {
        let number: UInt64
        let paired: Bool

        init(at url: URL) throws {
            try self.init(data: Data(contentsOf: url.appendingPathComponent("Contents/Info.plist")))
        }

        init(data: Data) throws {
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
            guard let info = plist as? [String: Any], info["CFBundleIdentifier"] as? String == identifier,
                  let value = info["CFBundleVersion"] as? String, let build = UInt64(value), build > 0 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            number = build
            paired = info["CFBundleExecutable"] as? String == "Athena" &&
                info["AthenaChannel"] as? String == AthenaPairIdentity.channel &&
                info["AthenaLocalPairedTrial"] == nil &&
                info["AthenaPhiRuntime"] as? String == "paired" &&
                info["AthenaPhiQASibling"] == nil && info["AthenaPhiDebugApp"] == nil &&
                info["AthenaPhiDebugDigest"] == nil && info["SUFeedURL"] == nil &&
                info["SUPublicEDKey"] == nil
        }

        // A matching timestamp alone cannot distinguish a CEF build or a
        // QA sibling. Do not replace a newer app with an older one.
        func reusable(for minimum: UInt64) throws -> Bool {
            if !paired && number > minimum { throw Failure.newerIncompatibleCompanion }
            return paired && number >= minimum
        }
    }

    // Only discovery may skip unreadable or non-numeric versions. An
    // installation being replaced or stopped must pass the strict parser.
    static func reusableCandidate(in verifiedURLs: some Sequence<URL>, minimum: UInt64) -> (URL, UInt64)? {
        for url in verifiedURLs {
            guard let build = try? Build(at: url), build.paired, build.number >= minimum else { continue }
            return (url, build.number)
        }
        return nil
    }

    private static func bundledBuild(in archive: URL) throws -> UInt64 {
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-p", archive.path, appName + "/Contents/Info.plist"]
        let output = Pipe()
        unzip.standardOutput = output
        try unzip.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
        let build = try Build(data: data)
        guard build.paired else { throw CocoaError(.fileReadCorruptFile) }
        return build.number
    }

    // A browser that came through a web download hands its quarantine to the
    // ZIP, and ditto would pass it on. A quarantined companion runs translocated
    // from a new path at each launch, so macOS asks for Local Network access
    // every time. The digest and the signature checked around this call are
    // what vouch for the copy.
    static func extract(_ archive: URL, into stage: URL) throws -> Bool {
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", "--noqtn", archive.path, stage.path]
        try ditto.run()
        ditto.waitUntilExit()
        return ditto.terminationStatus == 0
    }

    static func prepare(bundle: Bundle = .main, candidates: [URL] = candidateURLs,
                        destination: URL = installURL,
                        runningInstance: () async -> URL?,
                        stopOlderInstances: (UInt64) async throws -> Bool) async throws -> Prepared {
        let files = FileManager.default
        let archive = bundle.url(forResource: AthenaPairIdentity.appName, withExtension: "zip")
        let digest = bundle.object(forInfoDictionaryKey: "PhiAthenaPackageSHA256") as? String
        if isLocalTrial(bundle) || (archive == nil && digest == nil) {
            // Developers manage local pairs separately. A leftover release ZIP
            // must neither replace their companion nor block its launch.
            guard let url = await runningInstance() ?? candidates.first(where: verified) else {
                throw CocoaError(.fileNoSuchFile)
            }
            return Prepared(url: url, stoppedOlderInstance: false)
        }
        guard let archive, let digest else { throw CocoaError(.fileReadCorruptFile) }
        let build = try bundledBuild(in: archive)
        if let (url, number) = reusableCandidate(in: candidates.lazy.filter(verified), minimum: build) {
            let stopped = try await stopOlderInstances(number)
            return Prepared(url: url, stoppedOlderInstance: stopped)
        }
        try Task.checkCancellation()
        guard try FileSystemUtils.sha256Hex(for: archive) == digest else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let stage = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                  appropriateFor: destination.deletingLastPathComponent(), create: true)
        defer { try? files.removeItem(at: stage) }
        let staged = stage.appendingPathComponent(appName, isDirectory: true)
        guard try extract(archive, into: stage), verified(staged) else { throw CocoaError(.fileReadCorruptFile) }
        let extracted = try Build(at: staged)
        guard extracted.paired, extracted.number == build else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        try validateDestination(destination)
        if files.fileExists(atPath: destination.path) {
            _ = try Build(at: destination).reusable(for: build)
        }
        let stopped = try await stopOlderInstances(build)
        try publish(staged, at: destination, build: build)
        return Prepared(url: destination, stoppedOlderInstance: stopped)
    }

    private static func validateDestination(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let attributes = try url.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard attributes.isSymbolicLink == false, verified(url) else {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSURLErrorKey: url])
        }
    }

    private static func publish(_ staged: URL, at destination: URL, build: UInt64) throws {
        // Serialize competing Phi installers on the stable parent, then re-read the
        // winner. A swap keeps the previous bundle intact until the new one is live.
        let directory = open(destination.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(directory) }
        guard flock(directory, LOCK_EX) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try Task.checkCancellation()
        let exists = FileManager.default.fileExists(atPath: destination.path)
        if exists {
            try validateDestination(destination)
            if try Build(at: destination).reusable(for: build) { return }
        }
        try Task.checkCancellation()
        let flags = UInt32(exists ? RENAME_SWAP : RENAME_EXCL)
        guard renamex_np(staged.path, destination.path, flags) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
#endif
