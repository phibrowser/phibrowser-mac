// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if ATHENA_CANARY_TRIAL
import Foundation

enum AthenaCanaryInstaller {
    static let identifier = "com.phibrowser.canary.athena"
    private static let appName = "Athena Canary.app"

    static var installURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
            .appendingPathComponent(appName, isDirectory: true)
    }

    static var candidateURLs: [URL] {
        let applications = URL(fileURLWithPath: "/Applications", isDirectory: true)
        return [installURL, applications.appendingPathComponent(appName, isDirectory: true),
                applications.appendingPathComponent("Phi Athena Canary Trial").appendingPathComponent(appName, isDirectory: true),
                Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent(appName, isDirectory: true)]
    }

    private static func verified(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path) &&
            AgentPeerIdentity.verifiesCompanion(at: url, identifier: identifier)
    }

    struct Prepared {
        let url: URL
        let stoppedOlderInstance: Bool
    }

    // Athena Canary uses numeric timestamp builds. Read the file directly so that
    // Foundation's bundle cache cannot return the version from before a swap.
    static func buildNumber(at url: URL) throws -> UInt64 {
        try buildNumber(in: Data(contentsOf: url.appendingPathComponent("Contents/Info.plist")))
    }

    private static func buildNumber(in data: Data) throws -> UInt64 {
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        guard let info = plist as? [String: Any], info["CFBundleIdentifier"] as? String == identifier,
              let value = info["CFBundleVersion"] as? String, let build = UInt64(value), build > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return build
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
        return try buildNumber(in: data)
    }

    static func prepare(bundle: Bundle = .main, candidates: [URL] = candidateURLs,
                        destination: URL = installURL,
                        runningInstance: () async -> URL?,
                        stopOlderInstances: (UInt64) async throws -> Bool) async throws -> Prepared {
        let files = FileManager.default
        let archive = bundle.url(forResource: "Athena Canary", withExtension: "zip")
        let digest = bundle.object(forInfoDictionaryKey: "PhiAthenaPackageSHA256") as? String
        if archive == nil && digest == nil {
            // Only the trial's builder embeds the package. A browser built without it,
            // such as a developer's Debug build, has no build to require and nothing to
            // install: it takes the Athena that runs, else the first verified installation.
            guard let url = await runningInstance() ?? candidates.first(where: verified) else {
                throw CocoaError(.fileNoSuchFile)
            }
            return Prepared(url: url, stoppedOlderInstance: false)
        }
        guard let archive, let digest else { throw CocoaError(.fileReadCorruptFile) }
        let build = try bundledBuild(in: archive)
        for url in candidates where verified(url) {
            if try buildNumber(at: url) >= build {
                let stopped = try await stopOlderInstances(build)
                return Prepared(url: url, stoppedOlderInstance: stopped)
            }
        }
        try Task.checkCancellation()
        guard try FileSystemUtils.sha256Hex(for: archive) == digest else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let stage = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                  appropriateFor: destination.deletingLastPathComponent(), create: true)
        defer { try? files.removeItem(at: stage) }
        let extract = Process()
        extract.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        extract.arguments = ["-x", "-k", archive.path, stage.path]
        try extract.run()
        extract.waitUntilExit()
        let staged = stage.appendingPathComponent(appName, isDirectory: true)
        guard extract.terminationStatus == 0, verified(staged) else { throw CocoaError(.fileReadCorruptFile) }
        guard try buildNumber(at: staged) == build else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        try validateDestination(destination)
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
            if try buildNumber(at: destination) >= build { return }
        }
        try Task.checkCancellation()
        let flags = UInt32(exists ? RENAME_SWAP : RENAME_EXCL)
        guard renamex_np(staged.path, destination.path, flags) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
#endif
