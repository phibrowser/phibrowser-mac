import Foundation
@main struct HistoryReleaseGate {
    static func main() {
        precondition(!NativeHistoryDemo.isEnabled, "Release must ignore the mock activation flag")
        print("PASS release excludes mock activation")
    }
}
