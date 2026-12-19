// Build the real installer and Security checks without starting either app.
import Foundation
import CryptoKit

enum FileSystemUtils {
    static let bundleId = "com.phibrowser.canary.Mac"
    static func sha256Hex(for url: URL) throws -> String {
        try SHA256.hash(data: Data(contentsOf: url, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
    }
    static let teamId = "87DQ3HMK5G"
}
enum PhiPreferences {
    enum AgentSpaces { static var agentIdentityLabels: [String: String] = [:] }
}
func AppLogError(_ value: String) {}
func AppLogInfo(_ value: String) {}
func AppLogWarn(_ value: String) {}

@main
enum Check {
    static func main() async {
        let idle = PairedUpdateState.idle
        precondition(idle.next(.terminate) == .idle)
        let staged = idle.next(.stage)
        precondition(staged.permitsLaunch && staged.next(.stage) == staged)
        let draining = staged.next(.terminate)
        precondition(!draining.permitsLaunch && draining.next(.terminate) == draining)
        precondition(draining.next(.refused) == staged)
        precondition(draining.next(.cancelled).next(.drained) == .idle)
        let released = draining.next(.drained)
        precondition(released == .released && !released.permitsLaunch)
        precondition(released.next(.cancelled) == .idle)
        do { try await exercise() }
        catch {
            print("Installer test failed: \(error)")
            exit(1)
        }
    }

    static func exercise() async throws {
        try checkMetadata()
        if CommandLine.arguments.count == 1 {
            try await checkLocalTrial()
            return
        }
        let browser = URL(fileURLWithPath: CommandLine.arguments[1])
        guard let bundle = Bundle(url: browser),
              bundle.object(forInfoDictionaryKey: "PhiAthenaPackageSHA256") != nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Athena Canary.app")
        func prepare() async throws -> URL {
            try await AthenaCanaryInstaller.prepare(bundle: bundle, candidates: [url], destination: url,
                runningInstance: { nil }, stopOlderInstances: { _ in false }).url
        }
        if CommandLine.arguments.count == 4 {
            try await checkMigration(bundle: bundle, root: folder)
        }
        let installed = try await prepare()
        let before = try installed.resourceValues(forKeys: [.fileResourceIdentifierKey])
        guard installed == url,
              let info = Bundle(url: installed)?.infoDictionary,
              info["AthenaPhiRuntime"] as? String == "paired",
              info["AthenaPhiQASibling"] == nil else { throw CocoaError(.fileReadCorruptFile) }
        let reused = try await prepare()
        let after = try reused.resourceValues(forKeys: [.fileResourceIdentifierKey])
        guard reused == installed, before.fileResourceIdentifier?.isEqual(after.fileResourceIdentifier) == true
            else { throw CocoaError(.fileReadCorruptFile) }
        print("Verified paired installation and reuse in an isolated directory")
        try await checkLocalTrial(installed: installed)
    }

    static func checkLocalTrial(installed: URL? = nil) async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("unused")
        let running = folder.appendingPathComponent("Running.app")
        for (hasZip, hasDigest) in [(false, false), (true, true), (true, false), (false, true)] {
            for local in [true, false] {
                let app = folder.appendingPathComponent("Browser-\(local)-\(hasZip)-\(hasDigest).app")
                let contents = app.appendingPathComponent("Contents")
                let resources = contents.appendingPathComponent("Resources")
                try files.createDirectory(at: resources, withIntermediateDirectories: true)
                var info: [String: Any] = ["CFBundleIdentifier": "test.phi.browser", "SUFeedURL": "test"]
                if local { info["AthenaLocalPairedTrial"] = true }
                if hasDigest { info["PhiAthenaPackageSHA256"] = "unused" }
                if hasZip { try Data().write(to: resources.appendingPathComponent("Athena Canary.zip")) }
                try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                    .write(to: contents.appendingPathComponent("Info.plist"))
                guard let bundle = Bundle(url: app), AthenaCanaryInstaller.isLocalTrial(bundle) == local,
                      (bundle.url(forResource: "Athena Canary", withExtension: "zip") != nil) == hasZip else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                func prepare(_ instance: URL?) async throws -> AthenaCanaryInstaller.Prepared {
                    try await AthenaCanaryInstaller.prepare(bundle: bundle, candidates: [], destination: destination,
                        runningInstance: { instance }, stopOlderInstances: { _ in throw CancellationError() })
                }
                if !local && hasZip && hasDigest {
                    // The signed installation check above covers a complete release package.
                    continue
                }
                if !local && (hasZip || hasDigest) {
                    // A broken release package must never fall back to a running app.
                    do {
                        _ = try await prepare(running)
                        throw CancellationError()
                    } catch CocoaError.fileReadCorruptFile {}
                } else {
                    if local, let installed {
                        let existing = try await AthenaCanaryInstaller.prepare(
                            bundle: bundle, candidates: [installed], destination: destination,
                            runningInstance: { nil }, stopOlderInstances: { _ in throw CancellationError() })
                        guard existing.url == installed, !existing.stoppedOlderInstance else { throw CancellationError() }
                    }
                    let result = try await prepare(running)
                    guard result.url == running, !result.stoppedOlderInstance else { throw CancellationError() }
                    do {
                        _ = try await prepare(nil)
                        throw CancellationError()
                    } catch CocoaError.fileNoSuchFile {}
                }
                guard !files.fileExists(atPath: destination.path) else { throw CancellationError() }
            }
        }
        print("Verified local discovery for all package combinations and refusal of incomplete release packages")
    }

    static func checkMetadata() throws {
        let valid: [String: Any] = [
            "CFBundleIdentifier": AthenaCanaryInstaller.identifier, "CFBundleVersion": "123",
            "CFBundleExecutable": "Athena", "AthenaChannel": "canary", "AthenaPhiRuntime": "paired",
        ]
        func build(_ changes: [String: Any]) throws -> AthenaCanaryInstaller.Build {
            let info = valid.merging(changes) { _, new in new }
            return try AthenaCanaryInstaller.Build(data: PropertyListSerialization.data(
                fromPropertyList: info, format: .binary, options: 0))
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let candidates = try ["1.2.3", "123"].map { version -> URL in
            let url = root.appendingPathComponent(version)
            let contents = url.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(
                fromPropertyList: valid.merging(["CFBundleVersion": version]) { _, v in v }, format: .binary, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
            return url
        }
        let chosen = AthenaCanaryInstaller.reusableCandidate(in: candidates, minimum: 122)
        guard chosen?.0 == candidates[1], chosen?.1 == 123,
              (try? AthenaCanaryInstaller.Build(at: candidates[0])) == nil,
              AthenaCanaryInstaller.reusableCandidate(in: candidates, minimum: 124) == nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
        guard try build([:]).reusable(for: 123) else { throw CocoaError(.fileReadCorruptFile) }
        for changes: [String: Any] in [["CFBundleExecutable": "Other"], ["AthenaChannel": "release"],
                                       ["AthenaLocalPairedTrial": true], ["AthenaPhiRuntime": "standalone"],
                                       ["AthenaPhiQASibling": true], ["SUFeedURL": "test"]] {
            guard try !build(changes).paired else { throw CocoaError(.fileReadCorruptFile) }
        }
        print("Verified paired companion metadata and isolated local trial rejection")
    }

    static func checkMigration(bundle: Bundle, root: URL) async throws {
        let files = FileManager.default
        let destination = root.appendingPathComponent("migration/Athena Canary.app")
        try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let legacy = URL(fileURLWithPath: CommandLine.arguments[2])
        let incompatible = URL(fileURLWithPath: CommandLine.arguments[3])
        let cef = "Contents/Frameworks/Chromium Embedded Framework.framework"
        guard files.fileExists(atPath: legacy.appendingPathComponent(cef).path),
              AgentPeerIdentity.verifiesCompanion(at: legacy, identifier: AthenaCanaryInstaller.identifier),
              AgentPeerIdentity.verifiesCompanion(at: incompatible, identifier: AthenaCanaryInstaller.identifier)
        else { throw CocoaError(.fileReadCorruptFile) }
        try files.copyItem(at: legacy, to: destination)
        var quitRequested = false
        do {
            _ = try await AthenaCanaryInstaller.prepare(bundle: bundle, candidates: [destination],
                destination: destination, runningInstance: { nil }, stopOlderInstances: { _ in
                    quitRequested = true
                    throw CancellationError()
                })
            throw CocoaError(.fileReadCorruptFile)
        } catch is CancellationError {}
        guard quitRequested, files.fileExists(atPath: destination.appendingPathComponent(cef).path)
        else { throw CocoaError(.fileReadCorruptFile) }
        let migrated = try await AthenaCanaryInstaller.prepare(bundle: bundle, candidates: [destination],
            destination: destination, runningInstance: { nil }, stopOlderInstances: { _ in true })
        guard migrated.stoppedOlderInstance, migrated.url == destination,
              !files.fileExists(atPath: destination.appendingPathComponent(cef).path)
        else { throw CocoaError(.fileReadCorruptFile) }
        print("Verified refusal leaves CEF intact and successful migration replaces only the staged copy")
        let selected = try await AthenaCanaryInstaller.prepare(bundle: bundle, candidates: [incompatible, destination],
            destination: destination, runningInstance: { nil }, stopOlderInstances: { _ in false })
        guard selected.url == destination else {
            print("FAIL: preferred an incompatible build over an installed paired companion")
            throw CocoaError(.fileReadCorruptFile)
        }
        print("Verified mixed installations select a paired companion")

        let candidate = try AthenaCanaryInstaller.Build(at: incompatible)
        let required = try AthenaCanaryInstaller.Build(at: destination)
        guard !candidate.paired, candidate.number > required.number,
              try !candidate.reusable(for: candidate.number) else { throw CocoaError(.fileReadCorruptFile) }
        for duringStop in [false, true] {
            let path = root.appendingPathComponent("guard-\(duringStop)/Athena Canary.app")
            try files.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !duringStop { try files.copyItem(at: incompatible, to: path) }
            var called = false
            do {
                _ = try await AthenaCanaryInstaller.prepare(bundle: bundle, candidates: [path], destination: path,
                    runningInstance: { nil }, stopOlderInstances: { _ in
                        called = true
                        if duringStop { try files.copyItem(at: incompatible, to: path) }
                        return false
                    })
                throw CocoaError(.fileReadCorruptFile)
            } catch AthenaCanaryInstaller.Failure.newerIncompatibleCompanion {}
            guard called == duringStop, try AthenaCanaryInstaller.Build(at: path) == candidate
                else { throw CocoaError(.fileReadCorruptFile) }
        }
        print("Verified no downgrade before quit or after a concurrent installation")
    }
}
