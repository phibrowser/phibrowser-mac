// Hostless substitutes for the app and unrelated broker clients. No account,
// Keychain, companion, Chromium or socket operations run in these tests.
import Foundation

final class MemoryDefaults: UserDefaults {
    override func bool(forKey key: String) -> Bool { false }
    override func set(_ value: Bool, forKey key: String) {}
}

struct Account { let userID: String }
@MainActor final class AccountController {
    static let shared = AccountController()
    var account: Account?
}
enum PhiPreferences {
    enum AthenaSettings { static var athenaActive = false }
}
struct ExtensionMessageContext { let type, payload, senderId: String }
func AppLogDebug(_ message: String) {}
enum SentinelTransportMode: String { case uds, legacy; static let fallback = Self.uds }
struct SentinelComponentExports { let exportsJSON: String; let transportMode: SentinelTransportMode }
struct SentinelIPCClient {
    static let shared = Self()
    func getComponentExports() async throws -> SentinelComponentExports { fatalError() }
}
enum APIClient {
    static func sendSiteMemoryLoopbackRequest(
        _ request: BrokerHTTPRequest, exportsJSON: String
    ) async throws -> BrokerHTTPResponse { fatalError() }
}
enum SiteMemoryError: Error { case accountUnavailable, serviceRejected(Int), invalidResponse }
enum SiteMemorySettingsStore {
    static func normalizedHost(_ host: String) throws -> String { fatalError() }
    static func validateProfileID(_ profileID: String) throws { fatalError() }
}
struct SiteMemoryRemovalScope: Codable, Equatable {
    init(host: String, includeSubdomains: Bool) {}
    init(profileID: String) {}
}
struct SiteMemoryRemovalRequest: Encodable { let scope: SiteMemoryRemovalScope }
struct SiteMemoryRemovalResult: Decodable { let ok, dryRun: Bool; let scope: SiteMemoryRemovalScope }
