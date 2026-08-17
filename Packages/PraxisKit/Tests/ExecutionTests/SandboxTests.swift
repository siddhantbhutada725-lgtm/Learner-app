import Testing
import Foundation
@testable import Execution

@Suite("SandboxProfile")
struct SandboxProfileTests {

    private func profile(work: String = "/private/tmp/praxis-run-abc",
                         exe: String = "/usr/bin/python3") -> SandboxProfile {
        SandboxProfile(workingDirectory: URL(filePath: work),
                       executable: URL(filePath: exe))
    }

    @Test("The profile denies by default, and says so first")
    func denyDefaultIsFirst() {
        let text = profile().text
        let denyIndex = text.range(of: "(deny default)")
        let allowIndex = text.range(of: "(allow")

        #expect(denyIndex != nil)
        // Order matters in SBPL. An allow above the default deny is an allow that a later
        // deny does not revoke.
        #expect(denyIndex!.lowerBound < allowIndex!.lowerBound)
    }

    @Test("Network is denied in every form")
    func networkDenied() {
        let text = profile().text
        #expect(text.contains("(deny network*)"))
        #expect(text.contains("(deny system-socket)"))
        // And nothing anywhere grants it back.
        #expect(!text.contains("(allow network"))
    }

    /// The profile with its comments stripped. Assertions about what is *granted* have to
    /// read the rules — a comment naming `/bin/sh` to explain why it is unreachable is not
    /// a grant, and a test that cannot tell the difference would fail on prose.
    private func rules(_ profile: SandboxProfile) -> String {
        profile.text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix(";;") }
            .joined(separator: "\n")
    }

    @Test("Exec is limited to interpreter locations, and shells are not among them")
    func execIsLimited() {
        let granted = rules(profile(exe: "/usr/bin/python3"))
        #expect(granted.contains("(literal \"/usr/bin/python3\")"))
        #expect(granted.contains("(allow process-exec"))
        // A shell is never reachable — not by an explicit deny, but because /bin and /sbin
        // are not among the interpreter roots and the default is to refuse.
        #expect(!granted.contains("\"/bin\""))
        #expect(!granted.contains("/bin/sh"))
        // The wildcard form would permit any exec at all.
        #expect(!granted.contains("(allow process-exec*"))
    }

    @Test("Exactly one directory is writable")
    func singleWritablePath() {
        let granted = rules(profile(work: "/private/tmp/praxis-run-abc"))
        let writeSection = granted.components(separatedBy: "(allow file-write*")[1]
            .components(separatedBy: "\n\n")[0]

        #expect(writeSection.contains("(subpath \"/private/tmp/praxis-run-abc\")"))
        // Nothing else. This is the denial that still holds after reads were given up on.
        #expect(!writeSection.contains("/usr"))
        #expect(!writeSection.contains("/Users"))
        #expect(!writeSection.contains("/System"))
    }

    @Test("Reads are deliberately unconfined, and the profile says so")
    func readsAreOpen() {
        // Recorded as a test so the gap against docs/14 §7 cannot be forgotten. If reads are
        // ever confined, this fails and the documentation is corrected with it.
        #expect(rules(profile()).contains("(allow file-read*)"))
        #expect(profile().text.contains("Reads are NOT confined"))
    }

    @Test("Shell directories are not among the interpreter roots")
    func shellRootsExcluded() {
        // This, not an explicit deny, is what makes every shell on the machine unreachable.
        #expect(!SandboxProfile.interpreterRoots.contains("/bin"))
        #expect(!SandboxProfile.interpreterRoots.contains("/sbin"))
        #expect(SandboxProfile.interpreterRoots.allSatisfy { !$0.hasSuffix("/bin") || $0 == "/usr/bin" })
    }

    @Test("The user's home is never granted")
    func homeIsNotReachable() {
        let text = profile().text
        #expect(!text.contains("/Users"))
        #expect(!text.contains("(allow file-read* (subpath \"/\")"))
    }

    @Test("Paths are escaped, so one cannot rewrite the profile")
    func quotingIsSafe() {
        // App-generated paths make this belt-and-braces, but a path that escaped its
        // quoting would rewrite the security boundary rather than merely break it.
        #expect(SandboxProfile.quote("/tmp/a\"b") == "\"/tmp/a\\\"b\"")
        #expect(SandboxProfile.quote("/tmp/a\\b") == "\"/tmp/a\\\\b\"")

        let sneaky = profile(work: "/tmp/x\") (allow network*) (subpath \"/")
        // The injected text lands inside a string literal rather than becoming a rule.
        #expect(!sneaky.text.contains("\n(allow network*)"))
    }

}

@Suite("Runtime allowlist")
struct RuntimeTests {

    @Test("Shell is not a runtime, under any name")
    func shellIsNeverAllowed() {
        // The whole sandbox is an argument about what generated code can reach, and a shell
        // is a general-purpose tool for reaching things.
        for name in ["sh", "bash", "zsh", "shell", "/bin/sh", "fish", "powershell"] {
            #expect(Runtime.named(name) == nil)
        }
        #expect(Runtime.allCases.count == 3)
    }

    @Test("Known language names map; unknown ones are refused, not guessed")
    func languageMapping() {
        #expect(Runtime.named("Python") == .python3)
        #expect(Runtime.named("python3") == .python3)
        #expect(Runtime.named(" JS ") == .node)
        #expect(Runtime.named("JavaScript") == .node)
        #expect(Runtime.named("Swift") == .swift)
        // Resolving the name is not the same as being able to run it. Swift is present on
        // any machine with Xcode and cannot execute under this profile — the driver needs a
        // module cache outside the per-run working directory, which is the only writable
        // location. Offering it would give the learner a sandbox error to read as their bug.
        #expect(Runtime.swift.runsConfined == false)
        #expect(Runtime.swift.isAvailable == false,
                "swift is being offered as runnable")
        #expect(Runtime.python3.runsConfined)

        #expect(Runtime.named("ruby") == nil)
        #expect(Runtime.named("c++") == nil)
        #expect(Runtime.named(nil) == nil)
        #expect(Runtime.named("") == nil)
    }

    @Test("Runtimes are found by fixed path, never by PATH")
    func fixedSearchPaths() {
        // "Run whatever is first on the user's PATH" is precisely the behaviour this type
        // exists to prevent.
        for runtime in Runtime.allCases {
            #expect(runtime.searchPaths.allSatisfy { $0.hasPrefix("/") })
        }
    }
}

@Suite("ResourcePreamble")
struct ResourcePreambleTests {
    private let limits = CodeRunner.Limits(cpuSeconds: 5, addressSpaceBytes: 512 * 1024 * 1024,
                                           fileSizeBytes: 10 * 1024 * 1024)

    @Test("Python lowers hard limits before any user code runs")
    func pythonLimits() {
        let wrapper = ResourcePreamble.wrapper(for: .python3, limits: limits,
                                               sourceFile: "/tmp/w/main.py")!
        // Hard limits, not soft: an unprivileged process can never raise them again.
        #expect(wrapper.contains("RLIMIT_CPU, (5, 5)"))
        #expect(wrapper.contains("RLIMIT_CORE, (0, 0)"))
        #expect(wrapper.contains("RLIMIT_NPROC, (0, 0)"))
        // Limits are set before the handover, or they protect nothing.
        #expect(wrapper.range(of: "setrlimit")!.lowerBound
                < wrapper.range(of: "run_path")!.lowerBound)
    }

    @Test("Swift honestly has no in-process limits, and says so")
    func swiftHasNoPreamble() {
        #expect(ResourcePreamble.wrapper(for: .swift, limits: limits, sourceFile: "x") == nil)
        // Reported rather than assumed — claiming a layer that isn't there is worse than
        // not having it.
        #expect(!ResourcePreamble.appliedLayers(for: .swift).contains(.resourceLimits))
        #expect(ResourcePreamble.appliedLayers(for: .swift).contains(.sandboxProfile))
        #expect(ResourcePreamble.appliedLayers(for: .swift).contains(.wallClock))
    }

    @Test("Every runtime always carries the process and sandbox layers")
    func universalLayers() {
        for runtime in Runtime.allCases {
            let layers = ResourcePreamble.appliedLayers(for: runtime)
            #expect(layers.contains(.separateProcess))
            #expect(layers.contains(.sandboxProfile))
            #expect(layers.contains(.wallClock))
        }
    }

    @Test("The source path is escaped into the wrapper")
    func wrapperQuoting() {
        let wrapper = ResourcePreamble.wrapper(for: .python3, limits: limits,
                                               sourceFile: "/tmp/a\"b.py")!
        #expect(wrapper.contains("\\\"b.py"))
    }
}
