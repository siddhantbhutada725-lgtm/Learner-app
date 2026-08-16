import Foundation
import LearningCore

/// Runs a coding item's reference solution against its own tests (`FR-ITM-06`).
///
/// This is the `executed` verification tier, and the reason the sandbox could not be
/// deferred out of M4. Every other tier is an opinion: `self_consistent` is one model
/// agreeing with itself, `cross_model` is two models agreeing — and two models from the same
/// family agreeing about code is precisely the correlated failure mode
/// (`docs/17 § W7`). Running the tests is the only check that isn't another opinion.
///
/// **An item whose own reference solution fails its own tests is rejected, not shipped
/// unverified.** A coding item that disagrees with itself will mark a correct answer wrong,
/// and a learner who is marked wrong for being right stops believing the app — which is a
/// worse outcome than having fewer items.
public struct ItemVerifier: Sendable {

    public struct Outcome: Sendable, Equatable {
        public let status: VerificationStatus
        public let passed: Int
        public let total: Int
        /// One line per failing case, for the verification log and Diagnostics.
        public let failures: [String]
        public let notes: String

        public var allPassed: Bool { total > 0 && passed == total }
    }

    /// Result of running one test case.
    public struct CaseResult: Sendable, Equatable {
        public let index: Int
        public let passed: Bool
        public let expected: String
        public let actual: String
        public let isHidden: Bool
        public let failureMessage: String?
        /// The case never produced an answer — it hit the wall clock or was killed.
        ///
        /// Tracked separately because "your code is wrong" and "this machine was too busy to
        /// find out" are different facts, and reporting the second as the first is how a
        /// correct reference solution gets an item rejected.
        public let didNotFinish: Bool

        public init(index: Int, passed: Bool, expected: String, actual: String,
                    isHidden: Bool, failureMessage: String? = nil,
                    didNotFinish: Bool = false) {
            self.index = index; self.passed = passed
            self.expected = expected; self.actual = actual
            self.isHidden = isHidden; self.failureMessage = failureMessage
            self.didNotFinish = didNotFinish
        }
    }

    private let runner: CodeRunner

    public init(runner: CodeRunner = CodeRunner()) {
        self.runner = runner
    }

    // MARK: - Verifying an item

    /// Verifies a generated coding item before it is ever shown.
    public func verify(solution: String?, language: String?,
                       tests: [ItemTest]) async -> Outcome {
        guard let solution, !solution.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return Outcome(status: .rejected, passed: 0, total: tests.count, failures: [],
                           notes: "No reference solution was generated, so nothing could be "
                                + "checked. FR-ITM-06 requires one.")
        }
        guard let runtime = Runtime.named(language) else {
            return Outcome(status: .rejected, passed: 0, total: tests.count, failures: [],
                           notes: "Language “\(language ?? "unspecified")” is not one this "
                                + "app will execute.")
        }
        // Fewer than three cases is not a verified item, it is a lucky one.
        guard tests.count >= 3 else {
            return Outcome(status: .rejected, passed: 0, total: tests.count, failures: [],
                           notes: "Only \(tests.count) test case\(tests.count == 1 ? "" : "s") "
                                + "— FR-ITM-06 requires at least three.")
        }

        let results = await run(source: solution, runtime: runtime, tests: tests)
        let passed = results.filter(\.passed).count

        // A *partial* timeout says nothing about the item. The sandboxed subprocess competes
        // with whatever else is running, and a local model saturating the CPU makes even a
        // trivial program miss a tight ceiling — so rejecting would delete a good question
        // because generation happened to be running, and the rejection is permanent while
        // the load is not.
        //
        // `passed > 0` is what separates that from a solution that simply does not
        // terminate: at least one case demonstrably ran to completion, so the code halts and
        // the others were unlucky. A reference solution with an infinite loop times out on
        // every case however generous the ceiling, lands here with `passed == 0`, and is
        // rejected below — which is right, because that item is broken.
        //
        // The residual ambiguity is a machine so loaded that *every* case times out. It is
        // treated as a broken item, which is the wrong call in that case; the 5-second floor
        // is what keeps it rare.
        let unfinished = results.filter(\.didNotFinish).count
        if unfinished > 0, passed > 0, passed + unfinished == tests.count {
            return Outcome(
                status: .unverified, passed: passed, total: tests.count,
                failures: results.filter { !$0.passed }.map(Self.describe),
                notes: "\(unfinished) of \(tests.count) cases did not finish in time. That is "
                     + "a fact about this machine, not about the item, so it stays unverified "
                     + "rather than being rejected.")
        }

        guard passed == tests.count else {
            return Outcome(
                status: .rejected, passed: passed, total: tests.count,
                failures: results.filter { !$0.passed }.map(Self.describe),
                notes: "The reference solution failed \(tests.count - passed) of its own "
                     + "\(tests.count) tests. An item that disagrees with itself would mark "
                     + "a correct answer wrong.")
        }
        return Outcome(status: .executed, passed: passed, total: tests.count, failures: [],
                       notes: "Reference solution passed all \(tests.count) tests in the "
                            + "sandbox.")
    }

    // MARK: - Grading a learner's submission

    /// Runs the learner's code against the item's tests.
    ///
    /// Hidden cases run but are not reported individually — only that they ran and whether
    /// they passed. Naming them would let a solution be written to the visible cases and
    /// then patched against the hidden ones.
    public func grade(submission: String, language: String?,
                      tests: [ItemTest]) async -> (score: Double, results: [CaseResult]) {
        guard let runtime = Runtime.named(language), !tests.isEmpty else {
            return (0, [])
        }
        let results = await run(source: submission, runtime: runtime, tests: tests)
        let passed = results.filter(\.passed).count
        return (Double(passed) / Double(tests.count), results)
    }

    // MARK: - Running

    private func run(source: String, runtime: Runtime,
                     tests: [ItemTest]) async -> [CaseResult] {
        var results: [CaseResult] = []

        for test in tests.sorted(by: { $0.sortOrder < $1.sortOrder }) {
            let request = CodeRunner.Request(
                runtime: runtime, source: source, stdin: test.input,
                // Per-case wall clock from the item, floored so a zero can't make every
                // case fail instantly, and capped so one item can't hold the queue.
                //
                // The floor is 5s rather than 1s because the ceiling has to cover interpreter
                // *startup* on a loaded machine, not just the code. Measured: with a local
                // model generating, a sandboxed `python3` that idles in ~80 ms took over two
                // seconds to reach the first line of the program — which failed the default
                // 2 s limit and read as a wrong answer.
                limits: .init(wallClock: min(max(Double(test.timeoutMS) / 1000, 5), 15)))

            do {
                let result = try await runner.run(request)
                let actual = Self.normalise(result.stdout)
                let expected = Self.normalise(test.expected)

                results.append(CaseResult(
                    index: test.sortOrder, passed: result.succeeded && actual == expected,
                    expected: expected, actual: actual, isHidden: test.isHidden,
                    failureMessage: result.failureMessage
                        ?? (actual == expected ? nil : "Output did not match."),
                    didNotFinish: result.outcome == .timedOut))
            } catch {
                results.append(CaseResult(
                    index: test.sortOrder, passed: false, expected: test.expected,
                    actual: "", isHidden: test.isHidden,
                    failureMessage: Self.describe(error)))
            }
        }
        return results
    }

    /// Trailing whitespace and line endings are formatting, not correctness. A verifier that
    /// fails a right answer over a missing newline teaches the learner to distrust it.
    static func normalise(_ output: String) -> String {
        output
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func describe(_ result: CaseResult) -> String {
        // Hidden cases are reported as failing without revealing what they check.
        guard !result.isHidden else {
            return "hidden case \(result.index + 1) failed"
        }
        return "case \(result.index + 1): expected “\(result.expected.prefix(60))”, "
             + "got “\(result.actual.prefix(60))”"
    }

    private static func describe(_ error: any Error) -> String {
        guard let error = error as? CodeRunner.Failure else { return "could not run" }
        return switch error {
        case .runtimeNotInstalled(let runtime):
            "\(runtime.displayName) isn't installed on this machine."
        case .runtimeNotAllowed(let name):
            "“\(name)” is not a language this app will execute."
        case .sandboxUnavailable:
            "The sandbox isn't available, so nothing will be run."
        case .couldNotPrepare(let detail):
            "Couldn't prepare the run: \(detail)"
        }
    }
}
