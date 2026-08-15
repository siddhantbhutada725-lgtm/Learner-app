import Foundation
import LearningCore

/// S02c — the code segment (`docs/05 § S02c`).
///
/// Two things this screen has to get right, and both are about honesty rather than layout.
/// **Hidden tests are visible as a count but never as content** — otherwise a solution can
/// be written to the cases on screen and patched against the rest. And **a hint's cost is
/// shown before it is taken**, because a hint with a hidden price is a trap.
public struct CodeSegmentModel: Sendable, Equatable {

    public struct TestRow: Sendable, Equatable, Identifiable {
        public let id: Int
        public let input: String
        public let expected: String
        public let isHidden: Bool
        public let state: State

        public enum State: Sendable, Equatable {
            case notRun
            case passed
            case failed(actual: String, message: String?)
            /// Ran, but the detail is withheld.
            case hiddenResult(passed: Bool)
        }

        public init(id: Int, input: String, expected: String, isHidden: Bool,
                    state: State = .notRun) {
            self.id = id; self.input = input; self.expected = expected
            self.isHidden = isHidden; self.state = state
        }

        public var didPass: Bool {
            switch state {
            case .passed: true
            case .hiddenResult(let passed): passed
            case .notRun, .failed: false
            }
        }

        /// What the row shows. A hidden case never reveals its input or expectation, even
        /// after it has run.
        public var displayInput: String { isHidden ? "hidden" : input }
        public var displayExpected: String { isHidden ? "hidden" : expected }
    }

    /// A hint the learner can reveal, with what it costs stated up front.
    public struct Hint: Sendable, Equatable, Identifiable {
        public let id: Int
        public let text: String
        public let isRevealed: Bool
        /// Credit remaining if the item is solved after taking this hint.
        public let creditAfter: Double

        public init(id: Int, text: String, isRevealed: Bool, creditAfter: Double) {
            self.id = id; self.text = text
            self.isRevealed = isRevealed; self.creditAfter = creditAfter
        }

        /// Shown on the button *before* it is pressed.
        public var costLabel: String {
            "worth \(Int(creditAfter * 100))% after this"
        }
    }

    public enum RunState: Sendable, Equatable {
        case idle
        case running
        case finished(passed: Int, total: Int)
        /// The run itself failed — a timeout, a crash, a missing runtime.
        case failed(String)
        /// Execution is unavailable on this machine, so the item can be read but not run.
        case unavailable(String)
    }

    public let prompt: String
    public let language: String
    public let starterCode: String
    public let tests: [TestRow]
    public let hints: [Hint]
    public let runState: RunState
    public let stdout: String
    public let stderr: String
    /// The defences that were actually in force for the last run, so the Diagnostics pane
    /// and the user can see what confined it rather than assuming.
    public let appliedLayers: [String]
    /// Set when the item itself was never verified — practise freely, but it will not move
    /// mastery (`FR-ITM-05`).
    public let verificationBadge: String?

    public init(prompt: String, language: String, starterCode: String,
                tests: [TestRow], hints: [Hint] = [], runState: RunState = .idle,
                stdout: String = "", stderr: String = "", appliedLayers: [String] = [],
                verificationBadge: String? = nil) {
        self.prompt = prompt; self.language = language; self.starterCode = starterCode
        self.tests = tests; self.hints = hints; self.runState = runState
        self.stdout = stdout; self.stderr = stderr
        self.appliedLayers = appliedLayers
        self.verificationBadge = verificationBadge
    }

    public var visibleTests: [TestRow] { tests.filter { !$0.isHidden } }
    public var hiddenTestCount: Int { tests.filter(\.isHidden).count }

    /// Stated so the learner knows they are being judged on more than what they can see.
    /// Concealing the *existence* of hidden cases would be the dishonest version.
    public var hiddenTestNotice: String? {
        guard hiddenTestCount > 0 else { return nil }
        return "\(hiddenTestCount) hidden test\(hiddenTestCount == 1 ? "" : "s") "
             + "will also run when you submit."
    }

    public var isRunning: Bool { runState == .running }
    public var canRun: Bool {
        if case .unavailable = runState { return false }
        return !isRunning
    }

    public var nextHint: Hint? { hints.first { !$0.isRevealed } }

    public var passedCount: Int { tests.filter(\.didPass).count }

    /// The one-line summary above the results.
    public var resultSummary: String? {
        switch runState {
        case .idle: nil
        case .running: "Running…"
        case .finished(let passed, let total):
            passed == total
                ? "All \(total) tests passed."
                : "\(passed) of \(total) tests passed."
        case .failed(let message): message
        case .unavailable(let reason): reason
        }
    }

    /// Builds the rows for an item, before anything has run.
    public static func rows(from tests: [ItemTest]) -> [TestRow] {
        tests.sorted { $0.sortOrder < $1.sortOrder }.map {
            TestRow(id: $0.sortOrder, input: $0.input, expected: $0.expected,
                    isHidden: $0.isHidden)
        }
    }

    /// Hints, with the credit each one leaves. Mirrors `Attempt.effectiveScore`'s 0.6 per
    /// hint so the number shown is the number actually applied.
    public static func hints(_ texts: [String], revealed: Int) -> [Hint] {
        texts.enumerated().map { index, text in
            Hint(id: index, text: text, isRevealed: index < revealed,
                 creditAfter: pow(0.6, Double(index + 1)))
        }
    }
}
