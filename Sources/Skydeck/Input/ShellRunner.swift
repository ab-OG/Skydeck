import Foundation

/// Runs non-interactive shell commands for the `run_shell` tool. Approval is
/// enforced upstream by `AgentLoop`; this type only executes and captures.
struct ShellResult: Sendable, Equatable {
    var exitCode: Int32
    var stdout: String
    var stderr: String
    var timedOut: Bool

    func formatted(maxCharacters: Int = 8_000) -> String {
        var parts: [String] = ["exit_code: \(exitCode)"]
        if timedOut { parts.append("timed_out: true (command was terminated)") }
        let out = Self.clip(stdout, maxCharacters)
        let err = Self.clip(stderr, maxCharacters)
        parts.append("stdout:\n\(out.isEmpty ? "(empty)" : out)")
        if !err.isEmpty {
            parts.append("stderr:\n\(err)")
        }
        return parts.joined(separator: "\n")
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > limit ? String(trimmed.prefix(limit)) + "\n…(truncated)" : trimmed
    }
}

enum ShellRunner {
    /// Executes `command` with `/bin/zsh -lc` in the user's home directory.
    /// Cancelling the calling task terminates the child process.
    static func run(command: String, timeout: TimeInterval = 60) async -> ShellResult {
        let box = ProcessBox(command: command)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: box.run(timeout: timeout))
                }
            }
        } onCancel: {
            box.terminate()
        }
    }
}

/// Owns one Process. `@unchecked Sendable` is justified by the lock: the
/// cancellation handler may run on any thread while the runner thread polls.
private final class ProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private let process = Process()
    private let command: String
    private var cancelled = false

    init(command: String) {
        self.command = command
    }

    func terminate() {
        lock.lock()
        cancelled = true
        let running = process.isRunning
        lock.unlock()
        if running {
            process.terminate()
        }
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func run(timeout: TimeInterval) -> ShellResult {
        guard !isCancelled else {
            return ShellResult(exitCode: -1, stdout: "", stderr: "Cancelled before start.", timedOut: false)
        }

        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", command]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = "dumb"
        environment["PAGER"] = "cat"
        environment["GIT_PAGER"] = "cat"
        process.environment = environment

        do {
            try process.run()
        } catch {
            return ShellResult(exitCode: -1, stdout: "", stderr: "Failed to launch: \(error.localizedDescription)", timedOut: false)
        }
        if isCancelled {
            process.terminate()
        }

        // Read pipes on separate queues so a chatty command can never deadlock
        // on a full pipe buffer while we wait for exit.
        let group = DispatchGroup()
        let stdoutBox = DataBox()
        let stderrBox = DataBox()

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            stdoutBox.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            stderrBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        let deadline = Date().addingTimeInterval(timeout)
        var timedOut = false
        while process.isRunning {
            if isCancelled {
                process.terminate()
                break
            }
            if Date() > deadline {
                timedOut = true
                process.terminate()
                break
            }
            usleep(50_000)
        }
        process.waitUntilExit()
        group.wait()

        return ShellResult(
            exitCode: process.terminationStatus,
            stdout: String(data: stdoutBox.data, encoding: .utf8) ?? "",
            stderr: String(data: stderrBox.data, encoding: .utf8) ?? "",
            timedOut: timedOut
        )
    }
}

/// Small lock-protected data holder for the pipe-reading queues.
private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    var data: Data {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            storage = newValue
            lock.unlock()
        }
    }
}
