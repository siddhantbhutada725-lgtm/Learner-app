import Foundation
import LearningCore
import OSLog

/// `grade_free_text` — a rubric score with itemised reasons, never a bare verdict
/// (`FR-ITM-07`).
///
/// The itemisation is the requirement. A learner who is told "0.4" has learned nothing and
/// has no grounds to disagree; a learner told which criteria they met and which they missed
/// can either fix the gap or dispute the call — and `FR-ITM-08` guarantees they can dispute
/// it in one action.
public struct FreeTextGrader: Sendable {

    struct Payload: Decodable {
        struct Criterion: Decodable {
            let name: String
            let met: Bool
            let note: String?
        }
        let score: Double
        let criteria: [Criterion]?
        let feedback: String?
        let misconception: String?
    }

    public struct Grade: Sendable, Equatable {
        public let score: Double
        public let isCorrect: Bool
        public let criteria: [Criterion]
        public let feedback: String
        /// The specific false belief, when there is one. Feeds the mistake ledger in M6.
        public let misconception: String?
        public let modelID: String
        public let isDegraded: Bool

        public struct Criterion: Sendable, Equatable, Identifiable {
            public var id: String { name }
            public let name: String
            public let met: Bool
            public let note: String?
        }

        /// Shown when a grade is close to the line, because that is exactly when a learner
        /// is most likely to disagree and most entitled to.
        public var isBorderline: Bool { score > 0.35 && score < 0.65 }
    }

    /// At or above this, the attempt counts as correct for streaks and session tallies.
    ///
    /// A single threshold on a continuous score is a simplification, and it is the one the
    /// difficulty adaptation needs — `SessionPolicy` counts answers, not fractions.
    public var correctThreshold: Double

    private let dispatcher: ProviderDispatcher
    private let prompts: PromptRegistry
    private let validator = OutputValidator()
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "grading")

    public init(dispatcher: ProviderDispatcher, prompts: PromptRegistry,
                correctThreshold: Double = 0.6) {
        self.dispatcher = dispatcher
        self.prompts = prompts
        self.correctThreshold = correctThreshold
    }

    public func grade(question: String, referenceAnswer: String?, rubric: [String],
                      answer: String, context: RoutingContext,
                      escalate: Bool = false) async throws -> Grade {
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)

        // An empty answer needs no model, and asking one to grade nothing invites it to
        // invent partial credit.
        guard !trimmed.isEmpty else {
            return Grade(score: 0, isCorrect: false, criteria: [],
                         feedback: "Nothing was submitted for this one.",
                         misconception: nil, modelID: "", isDegraded: false)
        }

        let effectiveRubric = rubric.isEmpty ? Self.defaultRubric : rubric
        let rendered = try await prompts.render("grade_free_text", values: [
            "question": question,
            "reference_answer": referenceAnswer ?? "(none supplied — judge on the merits)",
            "rubric": effectiveRubric.map { "- \($0)" }.joined(separator: "\n"),
            "their_answer": trimmed,
        ])

        var routing = context
        // A dispute re-grades at a higher tier (`FR-ITM-08`). Re-asking the same model the
        // same question is not a second opinion, it is the same opinion.
        if escalate { routing.minimumTier = .freeCloud }

        let response = try await dispatcher.dispatch(
            capability: .gradeFreeText,
            request: CompletionRequest(
                model: "", messages: [.init(role: .user, content: rendered.text)],
                maxOutputTokens: 1024, temperature: 0.1, timeout: 120),
            context: routing)

        let outcome = try await validator.validate(
            Payload.self, text: response.text,
            semanticCheck: { payload in
                guard payload.score >= 0, payload.score <= 1 else {
                    throw OutputValidator.Failure.semantic(
                        "score \(payload.score) is outside 0...1")
                }
            })

        let score = min(max(outcome.value.score, 0), 1)
        return Grade(
            score: score,
            isCorrect: score >= correctThreshold,
            criteria: (outcome.value.criteria ?? []).map {
                Grade.Criterion(name: $0.name, met: $0.met, note: $0.note)
            },
            // Never leave this empty: a score with no reasons is the bare verdict
            // `FR-ITM-07` exists to forbid.
            feedback: outcome.value.feedback?.isEmpty == false
                ? outcome.value.feedback!
                : "Graded \(Int(score * 100))% against the rubric.",
            misconception: outcome.value.misconception.flatMap {
                // Models return the string "null" surprisingly often.
                let cleaned = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                return (cleaned.isEmpty || cleaned.lowercased() == "null") ? nil : cleaned
            },
            modelID: response.modelID,
            isDegraded: response.isDegraded)
    }

    /// Used when an item shipped without one. Generic, and deliberately so — a wrong
    /// specific rubric grades confidently against the wrong thing.
    static let defaultRubric = [
        "Reaches the correct conclusion",
        "Gives the reason it is true, not just the result",
        "Uses the concept correctly rather than only naming it",
    ]
}
