// The RC's hand-over from a replaced Phi 2.x's Sentinel, with a stand-in for the
// app and a real process for its Runner. No Sentinel is asked or stopped.
#if ATHENA_CANARY_TRIAL && !NIGHTLY_BUILD
import Foundation

@MainActor
enum ReplacedSentinelCheck {
    nonisolated static let holdArgument = "--hold-runner-lock"

    static func run() async throws {
        // Asked once, it quits or it stays.
        for quits in [true, false] {
            var running = true, asked = 0
            let result = await ReplacedSentinel(
                isRunning: { running }, askToQuit: { asked += 1; if quits { running = false } },
                runners: { [] }, patience: .milliseconds(300)).stop()
            precondition(result == (quits ? .exited : .stillRunning) && asked == 1 && running != quits)
        }
        // No Sentinel at all: nothing is asked.
        let nothing = await ReplacedSentinel(isRunning: { false }, askToQuit: { fatalError() }, runners: { [] }).stop()
        precondition(nothing == .exited)
        try await checkRunner()
        print("Verified the hand-over from a replaced Sentinel")
    }

    /// A Runner that outlives its Sentinel is stopped too, or keeps Athena out.
    static func checkRunner() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let ipc = folder.appendingPathComponent("account/state/ipc")
        try FileManager.default.createDirectory(at: ipc, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = folder.appendingPathComponent("runner")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[0]), to: executable)

        for obeys in [true, false] {
            let process = Process()
            process.executableURL = executable
            process.arguments = [holdArgument, ipc.appendingPathComponent("runner.lock").path, obeys ? "obey" : "ignore"]
            let ready = Pipe()
            process.standardOutput = ready
            try process.run()
            defer { kill(process.processIdentifier, SIGKILL); process.waitUntilExit() }
            _ = ready.fileHandleForReading.readData(ofLength: 1)
            let record = ipc.appendingPathComponent("runner.pid")
            // This process is alive but is no Runner, as after a reused pid.
            try Data("{\"pid\":\(getpid()),\"storage_path\":\"\"}".utf8).write(to: record)
            precondition(ReplacedSentinel.runners(in: folder).isEmpty)
            try Data("{\"pid\":\(process.processIdentifier),\"storage_path\":\"\"}".utf8).write(to: record)
            precondition(ReplacedSentinel.runners(in: folder) == [process.processIdentifier])

            // Beside a Sentinel that stays, the Runner is left alone.
            let busy = await ReplacedSentinel(
                isRunning: { true }, askToQuit: {}, runners: { ReplacedSentinel.runners(in: folder) },
                patience: .milliseconds(300)).stop()
            try await Task.sleep(for: .milliseconds(300))
            precondition(busy == .stillRunning && process.isRunning)

            var running = true
            let result = await ReplacedSentinel(
                isRunning: { running }, askToQuit: { running = false },
                runners: { ReplacedSentinel.runners(in: folder) }, runnerPatience: .seconds(obeys ? 10 : 1)).stop()
            precondition(result == (obeys ? .exited : .stillRunning))
            precondition(ReplacedSentinel.runners(in: folder).isEmpty == obeys)
        }
        // A record left behind by a Runner that is gone.
        precondition(ReplacedSentinel.runners(in: folder).isEmpty)
    }

    /// The stand-in Runner: holds the lock until SIGTERM, or ignores that.
    nonisolated static func holdLockIfAsked() {
        let arguments = CommandLine.arguments
        guard arguments.count == 4, arguments[1] == holdArgument else { return }
        let lock = open(arguments[2], O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { exit(1) }
        if arguments[3] == "ignore" { signal(SIGTERM, SIG_IGN) }
        FileHandle.standardOutput.write(Data("r".utf8))
        sleep(60)
        exit(0)
    }
}
#endif
