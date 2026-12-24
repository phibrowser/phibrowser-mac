// Exercises the production AthenaSettings, which the test script cuts out of
// PhiPreferences.swift, against this process's own defaults domain.
import Foundation

final class ApplicationState {
    static let shared = ApplicationState()
    var isAuthenticated = false
}

enum AISettings: String { case phiAIEnabled }

extension UserDefaults {
    func bool(forKey key: String, default value: Bool) -> Bool {
        object(forKey: key) == nil ? value : bool(forKey: key)
    }
}

@main enum ModeTests {
    static let defaults = UserDefaults.standard
    static let legacyKey = "PhiAthenaEnabled"

    static func reset() {
        for key in [AthenaSettings.modeKey, legacyKey, "phiAIEnabled"] { defaults.removeObject(forKey: key) }
        AthenaSettings.publishBrowserAI(false)
    }

    static func main() {
        reset()
        defer { reset() }
        #if NIGHTLY_BUILD
        let unset = AthenaSettings.Mode.basic, legacy = [true: AthenaSettings.Mode.full, false: .basic]
        #else
        let unset = AthenaSettings.Mode.full, legacy = [true: AthenaSettings.Mode.full, false: .full]
        #endif
        precondition(AthenaSettings.mode == unset)
        defaults.set("unknown", forKey: AthenaSettings.modeKey)
        precondition(AthenaSettings.mode == unset)
        defaults.removeObject(forKey: AthenaSettings.modeKey)
        for (value, mode) in legacy {
            defaults.set(value, forKey: legacyKey)
            precondition(AthenaSettings.mode == mode)
        }
        defaults.removeObject(forKey: legacyKey)

        // The default gives a signed-out browser neither AI nor Athena.
        precondition(!AthenaSettings.athenaActive && !AthenaSettings.browserAIEnabled)
        ApplicationState.shared.isAuthenticated = true
        precondition(AthenaSettings.browserAIEnabled && AthenaSettings.athenaActive == (unset == .full))

        // What Phi 2.x saved for AI, published or not for this process. On is no
        // choice against anything; off is one, which the RC alone honors.
        for published in [true, false] {
            AthenaSettings.publishBrowserAI(published)
            precondition(AthenaSettings.mode == unset)
            defaults.set(true, forKey: "phiAIEnabled")
            precondition(AthenaSettings.mode == unset)
            defaults.set(false, forKey: "phiAIEnabled")
            #if NIGHTLY_BUILD
            precondition(AthenaSettings.mode == unset)
            #else
            precondition(AthenaSettings.mode == .off && !AthenaSettings.browserAIEnabled)
            #endif
            defaults.removeObject(forKey: "phiAIEnabled")
        }
        defaults.set(false, forKey: "phiAIEnabled")
        AthenaSettings.publishBrowserAI(true)
        let saved = defaults.persistentDomain(forName: ProcessInfo.processInfo.processName)
        precondition(defaults.bool(forKey: "phiAIEnabled") && saved?["phiAIEnabled"] as? Bool == false)
        #if !NIGHTLY_BUILD
        // At launch the saved off becomes a stored mode: Off for the person who
        // chose it, whoever signs out later, and Athena for a 2.x guest, whom
        // 2.x saved as off by itself.
        for (isGuest, mode) in [(false, AthenaSettings.Mode.off), (true, .full)] {
            defaults.removeObject(forKey: AthenaSettings.modeKey)
            AthenaSettings.adoptSavedAIChoice(isGuest: isGuest)
            AthenaSettings.adoptSavedAIChoice(isGuest: !isGuest)
            precondition(defaults.string(forKey: AthenaSettings.modeKey) == mode.rawValue && AthenaSettings.mode == mode)
        }
        // Without a saved off nothing is stored.
        defaults.removeObject(forKey: AthenaSettings.modeKey)
        defaults.set(true, forKey: "phiAIEnabled")
        AthenaSettings.adoptSavedAIChoice(isGuest: false)
        precondition(defaults.string(forKey: AthenaSettings.modeKey) == nil)
        defaults.set(false, forKey: "phiAIEnabled")
        #endif

        // A choice wins over the default, the older trial key and what 2.x saved.
        defaults.set(true, forKey: legacyKey)
        for mode in AthenaSettings.Mode.allCases {
            AthenaSettings.mode = mode
            precondition(defaults.string(forKey: "PhiAthenaMode") == mode.rawValue && AthenaSettings.mode == mode)
            precondition(AthenaSettings.browserAIEnabled == (mode != .off))
            precondition(AthenaSettings.athenaActive == (mode == .full))
        }
        print("Athena mode default passed: \(unset)")
    }
}
