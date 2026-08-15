import Testing
import Foundation
import LearningCore
@testable import FeatureSession

@Suite("S02c code segment")
struct CodeSegmentModelTests {

    private func rows() -> [CodeSegmentModel.TestRow] {
        CodeSegmentModel.rows(from: [
            ItemTest(sortOrder: 0, input: "1", expected: "2"),
            ItemTest(sortOrder: 1, input: "5", expected: "10"),
            ItemTest(sortOrder: 2, input: "secret", expected: "answer", isHidden: true),
        ])
    }

    private func model(runState: CodeSegmentModel.RunState = .idle,
                       hints: [CodeSegmentModel.Hint] = []) -> CodeSegmentModel {
        CodeSegmentModel(prompt: "Double each number", language: "python",
                         starterCode: "# your code here", tests: rows(),
                         hints: hints, runState: runState)
    }

    @Test("Hidden cases are counted but never shown")
    func hiddenTestsAreOpaque() {
        let model = model()
        #expect(model.visibleTests.count == 2)
        #expect(model.hiddenTestCount == 1)

        let hidden = model.tests.first { $0.isHidden }!
        // Content stays concealed even after running.
        #expect(hidden.displayInput == "hidden")
        #expect(hidden.displayExpected == "hidden")
        #expect(!hidden.displayInput.contains("secret"))
    }

    @Test("Their existence is disclosed, though")
    func hiddenCountIsDisclosed() {
        // Concealing that hidden cases exist would be the dishonest version — the learner
        // should know they are judged on more than what is on screen.
        #expect(model().hiddenTestNotice?.contains("1 hidden test") == true)

        let noHidden = CodeSegmentModel(prompt: "p", language: "python", starterCode: "",
                                        tests: [], hints: [])
        #expect(noHidden.hiddenTestNotice == nil)
    }

    @Test("A hint's cost is stated before it is taken")
    func hintCostIsUpFront() {
        let hints = CodeSegmentModel.hints(["try a loop", "use a dict"], revealed: 0)
        // Mirrors Attempt.effectiveScore's 0.6 per hint, so the number shown is the number
        // actually applied.
        #expect(hints[0].costLabel.contains("60%"))
        #expect(hints[1].costLabel.contains("36%"))
        #expect(hints.allSatisfy { !$0.isRevealed })
        #expect(model(hints: hints).nextHint?.id == 0)
    }

    @Test("Revealed hints are not offered again")
    func revealedHintsAdvance() {
        let hints = CodeSegmentModel.hints(["a", "b"], revealed: 1)
        #expect(hints[0].isRevealed)
        #expect(model(hints: hints).nextHint?.id == 1)

        let allTaken = CodeSegmentModel.hints(["a", "b"], revealed: 2)
        #expect(model(hints: allTaken).nextHint == nil)
    }

    @Test("Run state gates the controls and summarises honestly")
    func runStates() {
        #expect(model().canRun)
        #expect(!model(runState: .running).canRun)
        #expect(model(runState: .running).resultSummary == "Running…")

        #expect(model(runState: .finished(passed: 3, total: 3)).resultSummary
                == "All 3 tests passed.")
        #expect(model(runState: .finished(passed: 1, total: 3)).resultSummary
                == "1 of 3 tests passed.")

        // Execution unavailable is stated, and the run button is off rather than misleading.
        let unavailable = model(runState: .unavailable("Python 3 isn't installed."))
        #expect(!unavailable.canRun)
        #expect(unavailable.resultSummary?.contains("isn't installed") == true)
    }

    @Test("A hidden case's pass state counts without exposing its detail")
    func hiddenResultsCount() {
        let row = CodeSegmentModel.TestRow(id: 2, input: "secret", expected: "answer",
                                           isHidden: true, state: .hiddenResult(passed: true))
        #expect(row.didPass)
        #expect(row.displayExpected == "hidden")
    }
}
