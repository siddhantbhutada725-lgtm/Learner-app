import Foundation
import LearningCore
import OSLog

/// `classify_mistake` — reads a wrong answer and names what kind of wrong it was
/// (`FR-MIS-01`, `FR-MIS-02`).
///
/// **This capability is measured as inadequate at its own preferred tier**, and it was
/// measured before it was built rather than after. `qwen3:8b` scores 30% macro against the
/// 0.80 bar and `llama3.2:1b` scores 20%, both with full schema validity (`docs/17 § R7`) —
/// the contracts layer is fine and the models simply cannot make a seven-way distinction
/// that turns on reading latency and confidence as evidence. So the degraded path here is
/// not an afterthought reached when the network is down; it is reached routinely, and
/// `MistakeHeuristic` is a real classifier rather than a stub.
///
/// Which means the interesting property of this type is what it does when it does not know.
/// **It declines.** The model's answer is rejected outright if the category is not in the
/// closed `FR-MIS-02` taxonomy, the heuristic answers `nil` for the three categories that
/// can only be read off the text, and `classify` throws rather than defaulting. Nothing
/// writes a guessed category: `mistake.category` is what `PatternClusterer` groups on, so a
/// fabricated label does not fail to help — it manufactures a pattern that is not there.
public struct MistakeClassifier: Sendable {

    struct Payload: Decodable {
        let category: String
        let summary: String
        let why: String?
        let fix: String?
    }

    /// Which path produced the classification. Surfaced so the UI can mark a heuristic
    /// reading as approximate — `docs/17 § R7` names that labelling as the condition for
    /// shipping the fallback at all.
    public enum Source: Sendable, Equatable {
        case model(String)
        /// The model answered outside the taxonomy or could not be reached, and signals
        /// alone carried the verdict.
        case heuristic(reason: String)

        public var modelID: String? {
            if case .model(let id) = self { return id }
            return nil
        }
        /// True when no model read the answer, so the category rests on timing and
        /// confidence alone.
        public var isApproximate: Bool {
            if case .heuristic = self { return true }
            return false
        }
    }

    public struct Classification: Sendable, Equatable {
        public let category: MistakeCategory
        /// The specific false belief, in one line. "Treated X as if it were Y", not
        /// "misunderstood BFS" — a summary that vague is invisible to clustering.
        public let summary: String
        public let why: String?
        public let fix: String?
        public let source: Source

        public var isApproximate: Bool { source.isApproximate }
    }

    public enum Failure: Error, Equatable {
        /// Neither the model nor the signals could say. Deliberately an error rather than a
        /// default category: no mistake row is better than a wrong one.
        case notClassifiable
    }

    private let dispatcher: ProviderDispatcher
    private let prompts: PromptRegistry
    private let heuristic: MistakeHeuristic
    private let validator = OutputValidator()
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "mistakes")

    public init(dispatcher: ProviderDispatcher, prompts: PromptRegistry,
                heuristic: MistakeHeuristic = MistakeHeuristic()) {
        self.dispatcher = dispatcher
        self.prompts = prompts
        self.heuristic = heuristic
    }

    public func classify(question: String, correctAnswer: String, theirAnswer: String,
                         concept: String, signals: MistakeHeuristic.Signals,
                         context: RoutingContext) async throws -> Classification {
        let rendered = try? await prompts.render("classify_mistake", values: [
            "question": question,
            "correct_answer": correctAnswer,
            "their_answer": theirAnswer,
            "concept": concept,
            "latency_seconds": String(Int(signals.latencySeconds.rounded())),
            "median_seconds": String(Int(signals.medianSeconds.rounded())),
            "confidence": signals.confidence.map(String.init) ?? "not asked",
        ])

        guard let rendered else { return try fallback(signals, reason: "prompt unavailable") }

        do {
            let response = try await dispatcher.dispatch(
                capability: .classifyMistake,
                request: CompletionRequest(
                    model: "", messages: [.init(role: .user, content: rendered.text)],
                    // Short by design. The output is a label and two lines; a larger budget
                    // buys nothing and, on a reasoning model, buys an empty string.
                    maxOutputTokens: 300, temperature: 0, timeout: 90),
                context: context)

            let outcome = try await validator.validate(
                Payload.self, text: response.text,
                semanticCheck: { payload in
                    // The taxonomy is closed by `FR-MIS-02`. A model inventing an eighth
                    // category must fail here rather than widening it by writing to it —
                    // the database CHECK would refuse the row anyway, later and less
                    // legibly.
                    guard MistakeCategory(rawValue: payload.category
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()) != nil else {
                        throw OutputValidator.Failure.semantic(
                            "`\(payload.category)` is not one of the seven categories")
                    }
                    guard !payload.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                        .isEmpty else {
                        throw OutputValidator.Failure.semantic("summary was empty")
                    }
                })

            let category = MistakeCategory(rawValue: outcome.value.category
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased())!
            return Classification(
                category: category,
                summary: outcome.value.summary.trimmingCharacters(in: .whitespacesAndNewlines),
                why: Self.cleaned(outcome.value.why),
                fix: Self.cleaned(outcome.value.fix),
                source: .model(response.modelID))
        } catch {
            logger.notice("classify_mistake fell back to signals: \(String(describing: error))")
            return try fallback(signals, reason: Self.describe(error))
        }
    }

    private func fallback(_ signals: MistakeHeuristic.Signals,
                          reason: String) throws -> Classification {
        guard let category = heuristic.classify(signals) else { throw Failure.notClassifiable }
        return Classification(
            category: category,
            // **The evidence, not the verdict restated.** A summary here that imitated the
            // model's ("treated X as if it were Y") would be a fabrication — nothing read
            // the answer. Naming the category again would be worse than useless: S08 already
            // shows it in a picker and tags the row "from timing", so a summary that said
            // "careless — inferred from how it was answered" put the same word on screen
            // three times and added nothing. Stating the two numbers the verdict rests on
            // is the one thing this path actually knows.
            summary: Self.evidence(signals),
            why: nil, fix: nil,
            source: .heuristic(reason: reason))
    }

    /// What was observed, in the learner's own terms. Never empty: `classify` rejects an
    /// empty summary from the model and must not produce one itself.
    static func evidence(_ signals: MistakeHeuristic.Signals) -> String {
        var parts: [String] = []
        if signals.wasAbandoned {
            parts.append("Left blank")
        } else if let ratio = signals.latencyRatio {
            let seconds = Int(signals.latencySeconds.rounded())
            let median = Int(signals.medianSeconds.rounded())
            let pace = ratio < 1 ? "faster than" : ratio > 1 ? "slower than" : "level with"
            parts.append("Answered in \(seconds)s, \(pace) your \(median)s median")
        } else {
            parts.append("Answered with no history to compare against")
        }
        if let confidence = signals.confidence {
            parts.append("marked \(confidence)/5 confident")
        }
        if !signals.isEstablished { parts.append("on material you have not practised") }
        else if signals.hasPriorSuccess { parts.append("on something you have had right before") }
        return parts.joined(separator: ", ") + "."
    }

    private static func cleaned(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, trimmed.lowercased() != "null" else { return nil }
        return trimmed
    }

    private static func describe(_ error: any Error) -> String {
        if let failure = error as? OutputValidator.Failure {
            switch failure {
            case .notJSON:         return "model output was not JSON"
            case .schemaMismatch:  return "model output did not match the contract"
            case .semantic(let m): return m
            }
        }
        return "\(error)"
    }
}
