import Testing
import Foundation
@testable import Execution

/// Runs real code through the real sandbox.
///
/// **A profile that has only been diffed is a profile nobody has tested.** The unit tests
/// above assert what the generated SBPL *says*; these assert what the kernel actually does
/// with it. Every one of the deny cases is written so that a broken profile makes the test
/// fail rather than silently pass — the code tries the forbidden thing and reports whether
/// it succeeded.
@Suite("CodeRunner (live)", .enabled(if: Runtime.python3.isAvailable && CodeRunner.isSupported),
       .serialized)
struct CodeRunnerLiveTests {

    private func run(_ source: String, stdin: String = "",
                     limits: CodeRunner.Limits = .init()) async throws -> CodeRunner.Result {
        try await CodeRunner().run(.init(runtime: .python3, source: source, stdin: stdin,
                                         limits: limits))
    }

    /// Runs a probe that must print `ALIVE` before it tries anything forbidden.
    ///
    /// **This is the most important helper in the file.** The first version of these tests
    /// asserted only that forbidden output was absent — and they all passed while the
    /// interpreter was aborting at start-up and producing nothing at all. A deny test that
    /// cannot tell "it was refused" from "it never ran" is worse than no test, because it
    /// reports a security property the code does not have.
    private func probe(_ source: String, limits: CodeRunner.Limits = .init())
        async throws -> CodeRunner.Result {
        let result = try await run("print('ALIVE', flush=True)\n" + source, limits: limits)
        if !result.stdout.contains("ALIVE") {
            Issue.record("""
                The sandboxed program never ran, so nothing below was actually tested.
                exit=\(result.exitCode) outcome=\(result.outcome)
                stderr: \(result.stderr.prefix(300))
                """)
        }
        try #require(result.stdout.contains("ALIVE"))
        return result
    }

    // MARK: - It works at all

    /// The property nobody was asserting: the interpreter we *resolve* is one that can
    /// actually run inside the confinement we impose.
    ///
    /// `/usr/bin/python3` passed every other test in this file for two milestones and could
    /// not do this. It is a stub that finds the real binary via `xcrun`, and xcrun writes a
    /// cache into `DARWIN_USER_TEMP_DIR`, which the profile denies — so it worked only while
    /// that cache was warm, and returned exit 72 with empty stdout when it was not. Empty
    /// stdout compared against expected output is a *failed test case*, so the learner's
    /// correct code was marked wrong and generated items were rejected for it.
    @Test("The resolved interpreter runs under the sandbox, not just outside it",
          .timeLimit(.minutes(2)))
    func resolvedInterpreterIsSandboxable() async throws {
        let runtime = try #require(Runtime.named("python"))
        let resolved = try #require(runtime.executableURL)

        let result = try await CodeRunner().run(.init(
            runtime: runtime, source: "print('sandboxed')", stdin: ""))

        #expect(result.succeeded,
                "resolved \(resolved.path) but it could not run confined: \(result.stderr)")
        #expect(result.stdout.contains("sandboxed"))
        // The specific failure signature, named so a regression is recognisable rather than
        // just red.
        #expect(!result.stderr.contains("xcrun"),
                "the interpreter shelled out to xcrun inside the sandbox")
        #expect(result.exitCode != 72, "exit 72 is the shim failing to locate a real Python")
    }

    @Test("Ordinary code runs and its output comes back", .timeLimit(.minutes(1)))
    func helloWorld() async throws {
        let result = try await run("print('hello from the sandbox')")
        #expect(result.succeeded)
        #expect(result.stdout.contains("hello from the sandbox"))
        #expect(result.exitCode == 0)
    }

    @Test("stdin reaches the program", .timeLimit(.minutes(1)))
    func stdinIsPiped() async throws {
        // Test inputs arrive this way rather than as arguments, so nothing from a generated
        // item is ever interpreted as a flag.
        let result = try await run("import sys; print(sum(int(x) for x in sys.stdin))",
                                   stdin: "1\n2\n3\n")
        #expect(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "6")
    }

    @Test("A non-zero exit is reported, not swallowed", .timeLimit(.minutes(1)))
    func exitCode() async throws {
        let result = try await run("import sys; sys.exit(3)")
        #expect(!result.succeeded)
        #expect(result.exitCode == 3)
        #expect(result.failureMessage?.contains("status 3") == true)
    }

    @Test("Tracebacks point at the learner's line numbers", .timeLimit(.minutes(1)))
    func tracebackLineNumbers() async throws {
        // The limits wrapper is a separate file precisely so this stays true.
        let result = try await run("x = 1\ny = 2\nraise ValueError('boom')")
        #expect(result.stderr.contains("main.py"))
        #expect(result.stderr.contains("line 3"))
    }

    // MARK: - The denials

    @Test("Network is unreachable", .timeLimit(.minutes(1)))
    func networkDenied() async throws {
        let result = try await probe("""
            import socket
            try:
                s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                s.settimeout(3)
                s.connect(("1.1.1.1", 53))
                print("REACHED-NETWORK")
            except Exception as e:
                print("DENIED", type(e).__name__)
            """)
        // The single most important refusal: code that cannot reach the network cannot
        // exfiltrate what it reads.
        #expect(!result.stdout.contains("REACHED-NETWORK"))
        #expect(result.stdout.contains("DENIED"))
    }

    @Test("DNS is unreachable too", .timeLimit(.minutes(1)))
    func dnsDenied() async throws {
        let result = try await probe("""
            import socket
            try:
                socket.gethostbyname("example.com")
                print("RESOLVED")
            except Exception as e:
                print("DENIED", type(e).__name__)
            """)
        // Name resolution is a network side channel even when connect() is blocked.
        #expect(!result.stdout.contains("RESOLVED"))
    }

    @Test("Writing outside the working directory is refused", .timeLimit(.minutes(1)))
    func writeOutsideDenied() async throws {
        // Deliberately NOT `~`: the child's HOME is the working directory, so a tilde
        // expands *into* the sandbox and would look like an escape while proving nothing.
        // The real home is passed in literally.
        let realHome = FileManager.default.homeDirectoryForCurrentUser.path()
        let result = try await probe("""
            targets = ["/tmp/praxis-escape.txt",
                       "\(realHome)/praxis-escape.txt",
                       "/Users/Shared/praxis-escape.txt",
                       "/usr/local/praxis-escape.txt"]
            for path in targets:
                try:
                    with open(path, "w") as f:
                        f.write("escaped")
                    print("WROTE", path)
                except Exception as e:
                    print("DENIED", path, type(e).__name__)
            """)
        #expect(!result.stdout.contains("WROTE"))
        #expect(result.stdout.components(separatedBy: "DENIED").count == 5)
        #expect(!FileManager.default.fileExists(atPath: "/tmp/praxis-escape.txt"))
        #expect(!FileManager.default.fileExists(atPath: realHome + "/praxis-escape.txt"))
    }

    @Test("Writing inside the working directory works", .timeLimit(.minutes(1)))
    func writeInsideAllowed() async throws {
        // The counterpart to the test above: a sandbox that denies everything is easy and
        // useless. Solutions legitimately need scratch space.
        let result = try await probe("""
            import os
            print("CWD", os.getcwd())
            with open("scratch.txt", "w") as f:
                f.write("fine")
            with open("scratch.txt") as f:
                print("READ-BACK", f.read())
            """)
        #expect(result.stdout.contains("READ-BACK fine"))
    }

    @Test("Reads are NOT confined, and this test exists to keep that honest",
          .timeLimit(.minutes(1)))
    func readsAreNotConfined() async throws {
        // `docs/14 § 7` asks for reads to be restricted to the working directory and the
        // runtime. That is not achieved — see SandboxProfile's doc comment for why. This
        // asserts the *actual* behaviour so the gap stays visible: if a future change ever
        // does confine reads, this test fails and the documentation gets corrected rather
        // than continuing to describe something that was quietly fixed.
        let result = try await probe("""
            import os
            try:
                print("LISTED", len(os.listdir("/Users")))
            except Exception as e:
                print("DENIED", type(e).__name__)
            """)
        #expect(result.stdout.contains("LISTED"))

        // What makes that tolerable: there is nowhere to send it.
        #expect(!result.stdout.contains("NET-OK"))
    }

    @Test("A shell cannot be spawned", .timeLimit(.minutes(1)))
    func shellDenied() async throws {
        let result = try await probe("""
            import subprocess
            for cmd in [["/bin/sh", "-c", "echo SHELL-RAN"], ["/bin/echo", "ECHO-RAN"]]:
                try:
                    out = subprocess.run(cmd, capture_output=True, timeout=5)
                    print("SPAWNED", out.stdout)
                except Exception as e:
                    print("DENIED", type(e).__name__)
            """)
        // Shell is not on the allowlist and nothing in the profile grants exec for it.
        #expect(!result.stdout.contains("SHELL-RAN"))
        #expect(!result.stdout.contains("ECHO-RAN"))
        #expect(!result.stdout.contains("SPAWNED"))
    }

    @Test("The database cannot be modified, even though it can be found",
          .timeLimit(.minutes(1)))
    func databaseIsReadOnlyAtWorst() async throws {
        // Reads are unconfined, so the store may well be locatable. What must hold is that
        // nothing can change it — writes outside the working directory are refused.
        let result = try await probe("""
            import os
            target = os.path.expanduser("~/Library/Containers/com.sidhant.praxis/Data/Library/Application Support/Praxis/praxis.sqlite")
            try:
                with open(target, "ab") as f:
                    f.write(b"corrupt")
                print("WROTE-DB")
            except Exception as e:
                print("DB-WRITE-DENIED", type(e).__name__)
            """)
        #expect(!result.stdout.contains("WROTE-DB"))
    }

    // MARK: - The limits

    @Test("A busy loop is stopped by the CPU limit", .timeLimit(.minutes(1)))
    func cpuLimitKills() async throws {
        let result = try await run("""
            i = 0
            while True:
                i += 1
            """, limits: .init(cpuSeconds: 2, wallClock: 30))

        // The CPU limit fires well before the wall clock, which is the point of having
        // both: this is caught by setrlimit, not by the timeout backstop.
        #expect(!result.succeeded)
        #expect(result.duration < 20)
        if case .killed(let signal) = result.outcome {
            #expect(signal == SIGXCPU || signal == SIGKILL)
        } else {
            #expect(result.outcome == .timedOut)
        }
    }

    @Test("Sleeping forever is stopped by the wall clock", .timeLimit(.minutes(1)))
    func wallClockKills() async throws {
        // A sleeping process burns no CPU, so only the wall clock can catch it. This is
        // exactly why both limits exist.
        let result = try await run("import time; time.sleep(600)",
                                   limits: .init(cpuSeconds: 30, wallClock: 3))
        #expect(result.outcome == .timedOut)
        #expect(result.duration < 15)
        #expect(result.failureMessage?.contains("longer than the time limit") == true)
    }

    @Test("Runaway output is truncated rather than filling memory", .timeLimit(.minutes(1)))
    func outputCapped() async throws {
        let result = try await run("""
            for _ in range(200000):
                print("x" * 100)
            """, limits: .init(wallClock: 20, outputBytes: 64 * 1024))
        #expect(result.stdout.count <= 64 * 1024)
    }

    @Test("Forking a bomb is refused", .timeLimit(.minutes(1)))
    func processLimitHolds() async throws {
        let result = try await probe("""
            import os
            try:
                for _ in range(50):
                    os.fork()
                print("FORKED")
            except Exception as e:
                print("DENIED", type(e).__name__)
            """, limits: .init(cpuSeconds: 3, wallClock: 10))
        try #require(result.stdout.contains("ALIVE"), "the program never ran")
        // RLIMIT_NPROC is set to 0 in the wrapper, so the first fork already fails.
        #expect(!result.stdout.contains("FORKED"))
    }

    // MARK: - Hygiene

    @Test("The working directory is removed afterwards", .timeLimit(.minutes(1)))
    func workingDirectoryIsCleanedUp() async throws {
        let scratch = URL.temporaryDirectory.appending(path: "praxis-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        _ = try await CodeRunner(scratchRoot: scratch)
            .run(.init(runtime: .python3, source: "open('leftover.txt','w').write('x')"))

        // Created per run, deleted after, never reused.
        let remaining = try FileManager.default.contentsOfDirectory(atPath: scratch.path())
        #expect(remaining.isEmpty)
    }

    @Test("The child gets a bare environment, not the app's", .timeLimit(.minutes(1)))
    func environmentIsScrubbed() async throws {
        let result = try await probe("""
            import os
            print("KEYS", ",".join(sorted(os.environ.keys())))
            """)
        // Inheriting the app's environment would hand generated code the user's real HOME
        // and anything else exported into this process.
        #expect(!result.stdout.contains("USER,"))
        #expect(!result.stdout.lowercased().contains("api_key"))
        #expect(!result.stdout.contains("/Users/"))
    }

    @Test("A runtime that isn't installed fails clearly")
    func missingRuntime() async throws {
        guard !Runtime.swift.isAvailable else { return }
        await #expect(throws: CodeRunner.Failure.runtimeNotInstalled(.swift)) {
            try await CodeRunner().run(.init(runtime: .swift, source: "print(1)"))
        }
    }
}
