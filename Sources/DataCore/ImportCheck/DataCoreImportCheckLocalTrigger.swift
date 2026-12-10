// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if DEBUG
import Foundation

/// The local trigger of the import check, for test runs of a DEBUG build
/// (docs/data-core-import-check.md, "Local testing"). Launched with
/// `-PhiDataCoreImportCheckNow YES`, the app runs the check about 15 seconds
/// after a signed-in account is bound, without a PostHog configuration, the
/// remote flag or the once-per-build memory, and writes the finished event to
/// the app's log and to a JSON file instead of sending it. Every guard that
/// protects the user's data stays: the work directory, no write into the data
/// root, the cleanup, the guest migration, the size and free-space limits.
/// This file and every use of it exist only in DEBUG builds.
enum DataCoreImportCheckLocalTrigger {
    /// The argument that asks for a run: `-PhiDataCoreImportCheckNow YES`.
    static let argument = "PhiDataCoreImportCheckNow"
    /// The optional argument naming the JSON file:
    /// `-PhiDataCoreImportCheckOutput /path/event.json`.
    static let outputArgument = "PhiDataCoreImportCheckOutput"
    /// The file's name in the work root when no path is given.
    static let defaultFileName = "local-event.json"
    static let delay: TimeInterval = 15

    struct Request: Equatable {
        /// Where the finished event is written.
        let output: URL
    }

    /// The request that the argument domain holds, or nil. Only the
    /// argument domain counts, never a persisted default, so a run needs the
    /// argument at every launch.
    static func request(argumentDomain: [String: Any], workRoot: URL) -> Request? {
        let value = argumentDomain[argument]
        let asked: Bool
        switch value {
        case let text as String: asked = ["YES", "yes", "true", "1"].contains(text)
        case let number as NSNumber: asked = number.boolValue
        default: asked = false
        }
        guard asked else { return nil }
        if let path = argumentDomain[outputArgument] as? String, !path.isEmpty {
            return Request(output: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
        }
        return Request(output: workRoot.appendingPathComponent(defaultFileName))
    }

    /// The request of this process's launch arguments.
    static func launchRequest(workRoot: URL) -> Request? {
        request(argumentDomain: UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain),
                workRoot: workRoot)
    }

    /// `base` for a local run: always enabled, no memory, and the event goes
    /// to the log and to `request.output` instead of PostHog.
    static func environment(_ base: DataCoreImportCheck.Environment, request: Request) -> DataCoreImportCheck.Environment {
        var environment = base
        environment.isRemotelyEnabled = { true }
        environment.remembers = false
        let note = base.note
        environment.capture = { event, properties in
            let text = (try? render(event: event, properties: properties)).map { String(decoding: $0, as: UTF8.self) }
            note("[ImportCheck] local run finished: \(text ?? event)")
            do {
                try write(event: event, properties: properties, to: request.output)
                note("[ImportCheck] local run event written to \(request.output.path)")
            } catch {
                note("[ImportCheck] local run event not written: \(type(of: error))")
            }
        }
        return environment
    }

    /// The event as JSON: `{"event": name, "properties": {...}}`, keys sorted.
    static func render(event: String, properties: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["event": event, "properties": properties],
                                   options: [.sortedKeys, .prettyPrinted])
    }

    static func write(event: String, properties: [String: Any], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try render(event: event, properties: properties).write(to: url, options: .atomic)
    }
}
#endif
