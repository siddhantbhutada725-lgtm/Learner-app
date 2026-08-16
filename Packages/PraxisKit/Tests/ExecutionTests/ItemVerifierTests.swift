import Testing
import Foundation
import LearningCore
@testable import Execution

@Suite("ItemVerifier")
struct ItemVerifierTests {

    private func tests(_ pairs: [(String, String)], hidden: Set<Int> = []) -> [ItemTest] {
        pairs.enumerated().map { index, pair in
            ItemTest(sortOrder: index, input: pair.0, expected: pair.1,
                     isHidden: hidden.contains(index))
        }
    }

    // MARK: - Refusals that need no interpreter

    @Test("An item with no reference solution is rejected")
    func noSolution() async {
        let outcome = await ItemVerifier().verify(
            solution: nil, language: "python",
            tests: tests([("1", "1"), ("2", "2"), ("3", "3")]))
        #expect(outcome.status == .rejected)
        #expect(outcome.notes.contains("FR-ITM-06"))
    }

    @Test("Fewer than three cases is not a verified item")
    func tooFewTests() async {
        // Two passing cases is a lucky item, not a checked one.
        let outcome = await ItemVerifier().verify(
            solution: "print(1)", language: "python", tests: tests([("", "1"), ("", "1")]))
        #expect(outcome.status == .rejected)
        #expect(outcome.notes.contains("at least three"))
    }

    @Test("A language off the allowlist is rejected, not attempted")
    func disallowedLanguage() async {
        for language in ["bash", "ruby", "sh", nil] {
            let outcome = await ItemVerifier().verify(
                solution: "echo hi", language: language,
                tests: tests([("a", "a"), ("b", "b"), ("c", "c")]))
            #expect(outcome.status == .rejected)
        }
    }

    @Test("Rejected is not merely unverified")
    func rejectedNeverCountsTowardMastery() async {
        let outcome = await ItemVerifier().verify(solution: nil, language: "python",
                                                  tests: [])
        // FR-ITM-05: rejected sorts below unverified precisely so a known-bad item can never
        // drive an estimate.
        #expect(!outcome.status.contributesToMastery)
        #expect(outcome.status < .unverified)
    }

    // MARK: - Output comparison

    @Test("Trailing whitespace and line endings are formatting, not correctness")
    func normalisation() {
        // A verifier that fails a right answer over a missing newline teaches the learner
        // to distrust it.
        #expect(ItemVerifier.normalise("42\n") == "42")
        #expect(ItemVerifier.normalise("42   ") == "42")
        #expect(ItemVerifier.normalise("a\r\nb\r\n") == "a\nb")
        #expect(ItemVerifier.normalise("  a  \n  b  ") == "a\nb")
        // But a genuine difference still differs.
        #expect(ItemVerifier.normalise("42") != ItemVerifier.normalise("4 2"))
    }
}

/// The tier that matters, against the real sandbox.
@Suite("ItemVerifier (live)",
       .enabled(if: Runtime.python3.isAvailable && CodeRunner.isSupported), .serialized)
struct ItemVerifierLiveTests {

    private func tests(_ pairs: [(String, String)], hidden: Set<Int> = []) -> [ItemTest] {
        pairs.enumerated().map { index, pair in
            ItemTest(sortOrder: index, input: pair.0, expected: pair.1,
                     isHidden: hidden.contains(index))
        }
    }

    private let doubler = """
        import sys
        for line in sys.stdin:
            line = line.strip()
            if line:
                print(int(line) * 2)
        """

    @Test("A correct reference solution reaches the executed tier", .timeLimit(.minutes(2)))
    func passingSolutionIsExecuted() async {
        let outcome = await ItemVerifier().verify(
            solution: doubler, language: "python",
            tests: tests([("1", "2"), ("5", "10"), ("0", "0"), ("-3", "-6")]))

        #expect(outcome.status == .executed)
        #expect(outcome.allPassed)
        #expect(outcome.passed == 4)
        // The only tier that isn't another opinion.
        #expect(outcome.status > .crossModel)
        #expect(outcome.status.contributesToMastery)
    }

    @Test("An item whose solution fails its own tests is rejected", .timeLimit(.minutes(2)))
    func selfInconsistentItemIsRejected() async {
        // FR-ITM-06's whole point: a coding item that disagrees with itself would mark a
        // correct answer wrong, and a learner marked wrong for being right stops believing
        // the app.
        let outcome = await ItemVerifier().verify(
            solution: doubler, language: "python",
            tests: tests([("1", "2"), ("5", "11"), ("0", "0")]))   // 5 → 11 is wrong

        #expect(outcome.status == .rejected)
        #expect(outcome.passed == 2)
        #expect(outcome.failures.count == 1)
        #expect(outcome.failures[0].contains("case 2"))
        #expect(outcome.notes.contains("disagrees with itself"))
    }

    @Test("A solution that crashes is rejected rather than shipped", .timeLimit(.minutes(2)))
    func crashingSolutionIsRejected() async {
        let outcome = await ItemVerifier().verify(
            solution: "raise RuntimeError('nope')", language: "python",
            tests: tests([("1", "2"), ("2", "4"), ("3", "6")]))
        #expect(outcome.status == .rejected)
        #expect(outcome.passed == 0)
    }

    /// The failure that took preflight down while a model was generating.
    ///
    /// A sandboxed `python3` that idles in ~80 ms took over two seconds to reach its first
    /// line under load, blew the default 2 s ceiling, and was reported as a *wrong answer* —
    /// so a correct reference solution got its item rejected, permanently, because
    /// generation happened to be running at the time.
    ///
    /// The distinction now: at least one case ran to completion, so the code halts and the
    /// others were unlucky. That is `unverified` — nothing was learned — not `rejected`.
    @Test("A case that times out while others pass leaves the item unverified",
          .timeLimit(.minutes(2)))
    func partialTimeoutIsNotRejection() async throws {
        // One case sleeps past any sane ceiling, the rest are instant. Stands in for a
        // machine where some cases got starved of CPU.
        let solution = """
            import sys, time
            data = sys.stdin.read().strip()
            if data == "slow":
                time.sleep(30)
            print(data)
            """
        let outcome = await ItemVerifier().verify(
            solution: solution, language: "python",
            tests: [ItemTest(sortOrder: 0, input: "a", expected: "a", timeoutMS: 5000),
                    ItemTest(sortOrder: 1, input: "b", expected: "b", timeoutMS: 5000),
                    ItemTest(sortOrder: 2, input: "slow", expected: "slow", timeoutMS: 5000)])

        #expect(outcome.status == .unverified,
                "a load-induced timeout rejected the item: \(outcome.notes)")
        #expect(outcome.passed == 2)
        #expect(outcome.notes.contains("did not finish"))
    }

    @Test("A solution that hangs is stopped and rejected", .timeLimit(.minutes(2)))
    func hangingSolutionIsRejected() async {
        let outcome = await ItemVerifier().verify(
            solution: "import time\ntime.sleep(600)", language: "python",
            tests: [ItemTest(sortOrder: 0, input: "", expected: "x", timeoutMS: 1000),
                    ItemTest(sortOrder: 1, input: "", expected: "x", timeoutMS: 1000),
                    ItemTest(sortOrder: 2, input: "", expected: "x", timeoutMS: 1000)])
        #expect(outcome.status == .rejected)
        #expect(outcome.passed == 0)
    }

    @Test("A hidden failure is reported without revealing what it checks",
          .timeLimit(.minutes(2)))
    func hiddenFailuresStayHidden() async {
        let outcome = await ItemVerifier().verify(
            solution: doubler, language: "python",
            tests: tests([("1", "2"), ("5", "10"), ("7", "99")], hidden: [2]))

        #expect(outcome.status == .rejected)
        #expect(outcome.failures.count == 1)
        // Naming it would let a solution be written to the visible cases and patched
        // against the rest.
        #expect(outcome.failures[0].contains("hidden case 3"))
        #expect(!outcome.failures[0].contains("99"))
    }

    @Test("Grading a learner's submission scores by cases passed", .timeLimit(.minutes(2)))
    func gradingSubmission() async {
        let verifier = ItemVerifier()
        let cases = tests([("1", "2"), ("5", "10"), ("0", "0"), ("4", "8")])

        let correct = await verifier.grade(submission: doubler, language: "python",
                                           tests: cases)
        #expect(correct.score == 1)
        #expect(correct.results.allSatisfy { $0.passed })

        // Off by a factor: passes only where doubling and tripling agree.
        let wrong = await verifier.grade(
            submission: doubler.replacingOccurrences(of: "* 2", with: "* 3"),
            language: "python", tests: cases)
        #expect(wrong.score < 1)
        #expect(wrong.score > 0)   // 0 → 0 still matches
    }

    @Test("A submission that reaches for the network fails its tests like any other",
          .timeLimit(.minutes(2)))
    func submissionIsSandboxed() async {
        // The verifier gets no special exemption — it runs through the same CodeRunner.
        let outcome = await ItemVerifier().verify(
            solution: """
                import socket
                s = socket.socket(); s.settimeout(2)
                s.connect(("1.1.1.1", 53))
                print("2")
                """,
            language: "python", tests: tests([("1", "2"), ("2", "2"), ("3", "2")]))
        #expect(outcome.status == .rejected)
    }
}
