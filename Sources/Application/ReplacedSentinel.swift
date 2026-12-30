// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if ATHENA_CANARY_TRIAL
import Darwin
import Foundation

/// Asks the Phi Sentinel of the browser that this one replaced to quit, before
/// Athena may start on the same account: the 2.x that the 3.0 RC replaced, or
/// the nightly with Sentinel that the nightly with Athena replaced. Never by
/// force: Sentinel ignores the request while it restores, resets or erases
/// data, which Phi cannot see and must not interrupt. See
/// docs/companion-apps.md.
struct ReplacedSentinel {
    enum Outcome { case exited, stillRunning }

    let isRunning: @MainActor () -> Bool
    let askToQuit: @MainActor () -> Void
    let runners: () -> [pid_t]
    /// Sentinel gives its Runner 45 seconds to stop, then kills it.
    var patience = Duration.seconds(60)
    var runnerPatience = Duration.seconds(45)

    @MainActor
    func stop() async -> Outcome {
        if isRunning() {
            askToQuit()
            guard await becomesTrue(within: patience, { !isRunning() }) else { return .stillRunning }
        }
        // A Runner does not notice that its Sentinel is gone, as after a crash:
        // it keeps its services and the database going. SIGTERM is how Sentinel
        // itself stops it. Never kill it: the database server would outlive it.
        let left = runners()
        if left.isEmpty { return .exited }
        for pid in left { kill(pid, SIGTERM) }
        return await becomesTrue(within: runnerPatience, { !isRunning() && runners().isEmpty }) ? .exited : .stillRunning
    }

    @MainActor
    private func becomesTrue(within limit: Duration, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return true
    }

    /// The live Runners of the accounts under Sentinel's data folder. A record
    /// can outlive its process, so the process must have the Runner's name and
    /// something must hold the lock that a Runner holds until it exits.
    static func runners(in folder: URL) -> [pid_t] {
        struct Record: Decodable { let pid: pid_t }
        let accounts = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return accounts.compactMap { account in
            let ipc = account.appendingPathComponent("state/ipc", isDirectory: true)
            guard let data = try? Data(contentsOf: ipc.appendingPathComponent("runner.pid")),
                  let pid = try? JSONDecoder().decode(Record.self, from: data).pid, pid > 1 else { return nil }
            var name = [CChar](repeating: 0, count: 64)
            guard proc_name(pid, &name, UInt32(name.count)) > 0, String(cString: name) == "runner" else { return nil }
            let lock = open(ipc.appendingPathComponent("runner.lock").path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard lock >= 0 else { return nil }
            defer { close(lock) }
            return flock(lock, LOCK_SH | LOCK_NB) != 0 && errno == EWOULDBLOCK ? pid : nil
        }
    }
}
#endif
