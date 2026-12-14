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
        do { try await exercise() }
        catch {
            print("Installer test failed: \(error)")
            exit(1)
        }
    }

    static func exercise() async throws {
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
