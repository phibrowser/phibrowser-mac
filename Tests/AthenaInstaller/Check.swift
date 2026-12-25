// Build the real installer and Security checks without starting either app.
import Foundation
import CryptoKit

enum FileSystemUtils {
    #if NIGHTLY_BUILD
    static let bundleId = "com.phibrowser.canary.Mac"
    #else
    static let bundleId = "com.phibrowser.Mac"
    #endif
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
        #if !NIGHTLY_BUILD
        ReplacedSentinelCheck.holdLockIfAsked()
        #endif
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
        checkIdentity()
        do {
            #if !NIGHTLY_BUILD
            try await ReplacedSentinelCheck.run()
            #endif
            try await exercise()
        }
        catch {
            print("Installer test failed: \(error)")
            exit(1)
        }
    }

    /// Literal values: the builder, Athena's build and the update server spell
    /// the same names, and each flavor must refuse the other one's companion.
    static func checkIdentity() {
        let accepted = AgentCompanion.folio.acceptedChannels(for: FileSystemUtils.bundleId).map(\.appIdentifier)
        let names = AthenaCanaryInstaller.candidateURLs.map(\.path)
        #if NIGHTLY_BUILD
        precondition(AthenaCanaryInstaller.identifier == "com.phibrowser.canary.athena")
        precondition(AthenaCanaryInstaller.installURL.path == NSHomeDirectory() + "/Applications/Athena Canary.app")
        precondition(names.contains("/Applications/Phi Athena Canary Trial/Athena Canary.app"))
        precondition(AthenaPairIdentity.pageGuestIdentifier == "com.phibrowser.canary.Mac.page-guest")
        precondition(AthenaPairIdentity.updateFeedURL
            == "https://ota.phibrowser.com/phi-athena-canary-nightly/appcast/PhiBrowserMacUpdate.xml")
        precondition(accepted == ["com.phibrowser.canary.athena", "com.phibrowser.canary.folio"])
        #else
        precondition(AthenaCanaryInstaller.identifier == "com.phibrowser.athena")
        precondition(AthenaCanaryInstaller.installURL.path == NSHomeDirectory() + "/Applications/Athena.app")
        precondition(names.allSatisfy { !$0.contains("Canary") })
        precondition(AthenaPairIdentity.pageGuestIdentifier == "com.phibrowser.Mac.page-guest")
        precondition(AthenaPairIdentity.updateFeedURL
            == "https://ota.phibrowser.com/phi-rc/appcast/PhiBrowserMacUpdate.xml")
        precondition(accepted == ["com.phibrowser.athena", "com.phibrowser.folio"])
        #endif
        print("Verified the \(AthenaPairIdentity.channel) pair")
    }

    static func exercise() async throws {
        try checkMetadata()
        try checkExtraction()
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
        let url = folder.appendingPathComponent(AthenaPairIdentity.appName + ".app")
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
              info["AthenaPhiQASibling"] == nil, !quarantined(installed) else { throw CocoaError(.fileReadCorruptFile) }
        let reused = try await prepare()
        let after = try reused.resourceValues(forKeys: [.fileResourceIdentifierKey])
        guard reused == installed, before.fileResourceIdentifier?.isEqual(after.fileResourceIdentifier) == true
            else { throw CocoaError(.fileReadCorruptFile) }
        print("Verified paired installation and reuse in an isolated directory")
        try await checkLocalTrial(installed: installed)
    }

    static func quarantined(_ url: URL) -> Bool {
        getxattr(url.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }

    /// A browser that came through a web download hands its quarantine to the
    /// ZIP inside it. The companion unpacked from that ZIP must not inherit it.
    static func checkExtraction() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = folder.appendingPathComponent("source/Companion.app/Contents/Info.plist")
        try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        try Data("test".utf8).write(to: file)
        let archive = folder.appendingPathComponent("Companion.zip")
        let pack = Process()
        pack.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        pack.arguments = ["-c", "-k", "--keepParent", folder.appendingPathComponent("source/Companion.app").path,
                          archive.path]
        try pack.run()
        pack.waitUntilExit()
        let downloaded = Array("0083;00000000;Browser;".utf8)
        guard pack.terminationStatus == 0,
              setxattr(archive.path, "com.apple.quarantine", downloaded, downloaded.count, 0, 0) == 0,
              quarantined(archive) else { throw CocoaError(.fileWriteUnknown) }
        let stage = folder.appendingPathComponent("stage")
        try files.createDirectory(at: stage, withIntermediateDirectories: false)
        let unpacked = stage.appendingPathComponent("Companion.app")
        guard try AthenaCanaryInstaller.extract(archive, into: stage),
              try Data(contentsOf: unpacked.appendingPathComponent("Contents/Info.plist")) == Data("test".utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let inherited = files.enumerator(at: unpacked, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter(quarantined) ?? []
        guard !quarantined(unpacked), inherited.isEmpty else {
            print("FAIL: the unpacked companion inherited the quarantine of its archive")
            throw CocoaError(.fileReadCorruptFile)
        }
        print("Verified an unpacked companion does not inherit the quarantine of its archive")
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
                if hasZip { try Data().write(to: resources.appendingPathComponent(AthenaPairIdentity.appName + ".zip")) }
                try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                    .write(to: contents.appendingPathComponent("Info.plist"))
                guard let bundle = Bundle(url: app), AthenaCanaryInstaller.isLocalTrial(bundle) == local,
                      (bundle.url(forResource: AthenaPairIdentity.appName, withExtension: "zip") != nil) == hasZip else {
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
            "CFBundleExecutable": "Athena", "AthenaChannel": AthenaPairIdentity.channel, "AthenaPhiRuntime": "paired",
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
        #if NIGHTLY_BUILD
        let other = (identifier: "com.phibrowser.athena", channel: "release")
        #else
        let other = (identifier: "com.phibrowser.canary.athena", channel: "canary")
        #endif
        // The other flavor's companion is not even parsed as a candidate.
        guard (try? build(["CFBundleIdentifier": other.identifier])) == nil,
              (try? build(["CFBundleIdentifier": other.identifier, "AthenaChannel": other.channel])) == nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
        for changes: [String: Any] in [["CFBundleExecutable": "Other"], ["AthenaChannel": other.channel],
                                       ["AthenaLocalPairedTrial": true], ["AthenaPhiRuntime": "standalone"],
                                       ["AthenaPhiQASibling": true], ["SUFeedURL": "test"]] {
            guard try !build(changes).paired else { throw CocoaError(.fileReadCorruptFile) }
        }
        print("Verified paired companion metadata and isolated local trial rejection")
    }

    static func checkMigration(bundle: Bundle, root: URL) async throws {
        let files = FileManager.default
        let destination = root.appendingPathComponent("migration/\(AthenaPairIdentity.appName).app")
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
            let path = root.appendingPathComponent("guard-\(duringStop)/\(AthenaPairIdentity.appName).app")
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
