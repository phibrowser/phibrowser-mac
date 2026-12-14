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
}
