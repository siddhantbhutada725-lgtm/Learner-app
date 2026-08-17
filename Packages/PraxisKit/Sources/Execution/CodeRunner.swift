import Foundation
import OSLog

/// Runs code in a confined subprocess (`docs/14 § 7`).
///
/// **Never in-process.** There is no configuration, flag, or fast path that evaluates
/// generated code inside this app — the separate process is the outermost of the defences
/// and the only one that holds if the others are wrong.
///
/// The layers, outermost first: a separate process; a `sandbox-exec` profile with no network
/// and one writable directory; `setrlimit` on CPU, address space, and file size; a
/// wall-clock kill; an ephemeral working directory deleted afterwards; a closed runtime
/// allowlist; and a cap on how much output can come back.
///
/// `docs/14 § 7` states the residual risk plainly and so does this: `sandbox-exec` is
/// deprecated, and an escape is not impossible. For a single-user local app that trade is
/// accepted, with the container path available to anyone who wants real isolation.
public actor CodeRunner {

    public struct Limits: Sendable, Equatable {
        /// CPU seconds. Distinct from the wall clock: a process asleep on a lock burns no
        /// CPU, and a tight loop burns nothing but.
        public var cpuSeconds: Int
        /// Address space, bytes.
        public var addressSpaceBytes: Int
        /// Largest file the run may create, bytes.
        public var fileSizeBytes: Int
        /// Hard wall-clock ceiling. `SIGKILL`, not `SIGTERM` — code that ignores a polite
        /// signal is exactly the code this is for.
        public var wallClock: TimeInterval
        /// Captured output ceiling, per stream.
        public var outputBytes: Int

        public init(cpuSeconds: Int = 5, addressSpaceBytes: Int = 512 * 1024 * 1024,
                    fileSizeBytes: Int = 10 * 1024 * 1024, wallClock: TimeInterval = 10,
                    outputBytes: Int = 1024 * 1024) {
            self.cpuSeconds = cpuSeconds
            self.addressSpaceBytes = addressSpaceBytes
            self.fileSizeBytes = fileSizeBytes
            self.wallClock = wallClock
            self.outputBytes = outputBytes
        }
    }

    /// A defence that either applied to a run or did not. Reported rather than assumed:
    /// not every runtime can carry every layer, and claiming otherwise would misrepresent
    /// the guarantee.
    public enum Layer: String, Sendable, Equatable, CaseIterable {
        case separateProcess, sandboxProfile, resourceLimits, heapCeiling, wallClock
    }

    public struct Result: Sendable, Equatable {
        public let stdout: String
        public let stderr: String
        public let exitCode: Int32
        public let duration: TimeInterval
        public let outcome: Outcome
        /// Which defences were actually in force.
        public let layers: Set<Layer>

        public enum Outcome: Sendable, Equatable {
            case completed
            /// Killed at the wall-clock ceiling.
            case timedOut
            /// Killed by a signal — a resource limit, or a crash in the code itself.
            case killed(signal: Int32)
            /// Output exceeded the cap and was truncated.
            case truncated
        }

        public var succeeded: Bool { outcome == .completed && exitCode == 0 }

        /// What the user is shown when a run doesn't complete. Never "something went wrong".
        public var failureMessage: String? {
            switch outcome {
            case .completed:
                exitCode == 0 ? nil : "Exited with status \(exitCode)."
            case .timedOut:
                "Took longer than the time limit and was stopped."
            case .killed(let signal):
                signal == SIGXCPU ? "Used more CPU than allowed and was stopped."
                                  : "Stopped by the system (signal \(signal))."
            case .truncated:
                "Produced more output than can be shown; it was truncated."
            }
        }
    }

    public enum Failure: Error, Equatable {
        /// The language isn't on the allowlist. Shell always lands here.
        case runtimeNotAllowed(String)
        case runtimeNotInstalled(Runtime)
        case sandboxUnavailable
        case couldNotPrepare(String)
    }

    public struct Request: Sendable {
        public var runtime: Runtime
        public var source: String
        /// Fed to the process on stdin. Test inputs arrive this way rather than as
        /// arguments, so nothing from an item is ever interpreted as a flag.
        public var stdin: String
        public var limits: Limits

        public init(runtime: Runtime, source: String, stdin: String = "",
                    limits: Limits = Limits()) {
            self.runtime = runtime; self.source = source
            self.stdin = stdin; self.limits = limits
        }
    }

    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "execution")
    private static let sandboxExec = "/usr/bin/sandbox-exec"

    /// Where ephemeral working directories are created. Injected so tests don't depend on
    /// the app container existing.
    private let scratchRoot: URL

    public init(scratchRoot: URL = FileManager.default.temporaryDirectory) {
        self.scratchRoot = scratchRoot
    }

    public static var isSupported: Bool {
        FileManager.default.isExecutableFile(atPath: sandboxExec)
    }

    /// Fully resolved path, following every symlink component.
    static func realPath(_ url: URL) -> URL {
        guard let resolved = realpath(url.path(), nil) else { return url }
        defer { free(resolved) }
        return URL(filePath: String(cString: resolved))
    }

    // MARK: - Running

    public func run(_ request: Request) async throws -> Result {
        guard Self.isSupported else { throw Failure.sandboxUnavailable }
        // `isAvailable`, not `executableURL != nil`: a runtime that is installed but cannot
        // run confined is not one this app can offer, and letting it through means the
        // learner's correct code fails with a sandbox error that reads as their mistake.
        guard request.runtime.isAvailable, let executable = request.runtime.executableURL
        else {
            throw Failure.runtimeNotInstalled(request.runtime)
        }

        // A fresh directory per run, never reused, removed however this exits.
        let workingDirectory = scratchRoot
            .appending(path: "praxis-run-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: workingDirectory,
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw Failure.couldNotPrepare(String(describing: error))
        }
        defer { try? FileManager.default.removeItem(at: workingDirectory) }

        // **`realpath`, not `resolvingSymlinksInPath`.** The temp directory is under
        // `/var/folders/…`, `/var` is a symlink to `/private/var`, and the kernel matches
        // sandbox rules against the fully resolved path. `resolvingSymlinksInPath()` leaves
        // `/var` alone, so the profile granted writes to a path that does not exist as far
        // as the sandbox is concerned and every write inside the working directory was
        // denied — which reads as "generated code is broken" rather than as a profile bug.
        let resolved = Self.realPath(workingDirectory)

        let profile = SandboxProfile(workingDirectory: resolved, executable: executable)
        let profileURL = resolved.appending(path: "profile.sb")
        let sourceURL = resolved.appending(path: "main.\(request.runtime.fileExtension)")

        // The wrapper applies the resource limits to the child itself, then hands over. Kept
        // in its own file so tracebacks still point at the learner's line numbers.
        let entryURL: URL
        if let wrapper = ResourcePreamble.wrapper(for: request.runtime, limits: request.limits,
                                                  sourceFile: sourceURL.path()) {
            entryURL = resolved.appending(path: "entry.\(request.runtime.fileExtension)")
            do { try wrapper.write(to: entryURL, atomically: true, encoding: .utf8) }
            catch { throw Failure.couldNotPrepare(String(describing: error)) }
        } else {
            entryURL = sourceURL
        }

        do {
            try profile.text.write(to: profileURL, atomically: true, encoding: .utf8)
            try request.source.write(to: sourceURL, atomically: true, encoding: .utf8)
        } catch {
            throw Failure.couldNotPrepare(String(describing: error))
        }

        return try await execute(request: request, executable: executable,
                                 profileURL: profileURL, entryURL: entryURL,
                                 workingDirectory: resolved)
    }

    private func execute(request: Request, executable: URL, profileURL: URL,
                         entryURL: URL, workingDirectory: URL) async throws -> Result {
        let process = Process()
        process.executableURL = URL(filePath: Self.sandboxExec)
        process.arguments = ["-f", profileURL.path(), executable.path(), entryURL.path()]
        process.currentDirectoryURL = workingDirectory

        // A deliberately bare environment. Inheriting the app's would hand generated code
        // the user's `HOME`, their `PATH`, and anything else exported into this process —
        // including secrets that have no business being readable by an exercise.
        process.environment = [
            "PATH": "/usr/bin:/bin",
            "HOME": workingDirectory.path(),
            "TMPDIR": workingDirectory.path(),
            "LC_ALL": "en_US.UTF-8",
            // Keeps Python from writing .pyc files it cannot write anyway, and from
            // buffering output we may truncate mid-run.
            "PYTHONDONTWRITEBYTECODE": "1",
            "PYTHONUNBUFFERED": "1",
            "NODE_OPTIONS": "--max-old-space-size=256",
        ]

        // Resource limits are applied by the child to itself, in `ResourcePreamble`.
        // Calling `setrlimit` here would limit *this* process — a 5-second CPU cap on
        // Praxis, which is a crash rather than a sandbox.
        let limits = request.limits

        let outPipe = Pipe(), errPipe = Pipe(), inPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = inPipe

        // Termination is observed through the handler rather than by blocking a thread on
        // `waitUntilExit()`. Set before `run()`, or a process that exits immediately can
        // finish before there is anything listening.
        let exit = ExitSignal()
        process.terminationHandler = { _ in exit.signal() }

        let started = ContinuousClock.now
        do { try process.run() } catch {
            throw Failure.couldNotPrepare(String(describing: error))
        }

        // **Close the parent's copies of the write ends.** The child has its own dup'd
        // descriptors, and while the parent holds these open the pipes never reach EOF —
        // so the readers below block forever on a process that exited long ago. This is the
        // deadlock that made the first run of these tests hang indefinitely with no output
        // and no child process to point at.
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        inPipe.fileHandleForWriting.write(Data(request.stdin.utf8))
        try? inPipe.fileHandleForWriting.close()

        // Read both streams concurrently. Reading them in sequence deadlocks the moment a
        // run fills the pipe buffer of whichever stream is read second.
        async let outData = Self.read(outPipe, cap: limits.outputBytes)
        async let errData = Self.read(errPipe, cap: limits.outputBytes)

        let timedOut = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await exit.wait()
                return false
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(limits.wallClock))
                guard !Task.isCancelled, process.isRunning else { return false }
                // SIGKILL, not SIGTERM: code that ignores a polite signal is exactly the
                // code this exists for.
                kill(process.processIdentifier, SIGKILL)
                await exit.wait()
                return true
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }

        let (out, outTruncated) = await outData
        let (err, errTruncated) = await errData
        let duration = (started.duration(to: .now)).seconds

        let outcome: Result.Outcome
        if timedOut {
            outcome = .timedOut
        } else if process.terminationReason == .uncaughtSignal {
            let signal = process.terminationStatus
            // A SIGKILL we did not send, at the wall-clock boundary, is still a timeout as
            // far as the user is concerned.
            outcome = signal == SIGKILL && duration >= limits.wallClock * 0.95
                ? .timedOut : .killed(signal: signal)
        } else if outTruncated || errTruncated {
            outcome = .truncated
        } else {
            outcome = .completed
        }

        logger.info("""
            ran \(request.runtime.rawValue, privacy: .public) \
            exit=\(process.terminationStatus) \
            outcome=\(String(describing: outcome), privacy: .public) \
            duration=\(duration, format: .fixed(precision: 2))s
            """)

        return Result(stdout: out, stderr: err, exitCode: process.terminationStatus,
                      duration: duration, outcome: outcome,
                      layers: ResourcePreamble.appliedLayers(for: request.runtime))
    }

    /// Reads a stream up to a cap, then stops. An unbounded read is a way for generated
    /// code to exhaust *this* process's memory from inside its own limits.
    private static func read(_ pipe: Pipe, cap: Int) async -> (String, Bool) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var data = Data()
                var truncated = false
                while true {
                    let chunk = pipe.fileHandleForReading.availableData
                    if chunk.isEmpty { break }
                    if data.count + chunk.count > cap {
                        data.append(chunk.prefix(max(cap - data.count, 0)))
                        truncated = true
                        break
                    }
                    data.append(chunk)
                }
                continuation.resume(returning:
                    (String(decoding: data, as: UTF8.self), truncated))
            }
        }
    }
}

/// One-shot, multi-waiter exit latch.
///
/// `terminationHandler` fires once and may fire before anyone is waiting; both waiters here
/// must still be released, and resuming a continuation twice would trap.
private final class ExitSignal: @unchecked Sendable {
    // @unchecked: every access is under `lock`, and the surface is two methods.
    private let lock = NSLock()
    private var hasExited = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        lock.lock()
        hasExited = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        pending.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if hasExited {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }
}

private extension Duration {
    var seconds: TimeInterval {
        TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1e18
    }
}
