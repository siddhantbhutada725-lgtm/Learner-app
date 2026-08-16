import Foundation
import LearningCore
import Persistence
import OSLog

/// `verify_item` — a second model sits the question blind and must agree with the key
/// (`docs/08 § 7`, `FR-ITM-04`).
///
/// **The verifier never sees the recorded answer.** That is the whole mechanism: a model
/// shown the key will agree with it, so being shown the key would turn verification into an
/// expensive way of confirming whatever the generator said. Blind is the only version of
/// this that measures anything.
///
/// **Disagreement is rejection, not a tie-break.** Two models produced different answers to
/// a question with exactly one defensible answer, so at least one of them is wrong and there
/// is no way to tell which. Discarding is cheap; teaching something false is not.
///
/// The capability floors at the free-cloud tier and **defers** rather than degrading — see
/// its entry in `CapabilityRegistry`. Two models from the same family agreeing is not
/// verification, so on a local-only setup this never runs at all, and items stay
/// `unverified` until the learner confirms them by hand.
public struct ItemAnswerVerifier: Sendable {

    struct Payload: Decodable {
        let answer: Int
        let confidence: Double?
        let flaw: String?
    }

    public struct Verdict: Sendable, Equatable {
        public let status: VerificationStatus
        /// Recorded on the item, so a later reader can see *why* it was rejected rather than
        /// just that it was.
        public let notes: String
        public let modelID: String
        public let agreed: Bool

        public init(status: VerificationStatus, notes: String, modelID: String,
                    agreed: Bool) {
            self.status = status; self.notes = notes
            self.modelID = modelID; self.agreed = agreed
        }
    }

    /// Below this, an agreement is not worth much. A model that picked the right option
    /// while unsure of it has not independently confirmed anything.
    public static let minimumConfidence = 0.6

    private let dispatcher: ProviderDispatcher
    private let prompts: PromptRegistry
    private let validator = OutputValidator()
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "verify")

    public init(dispatcher: ProviderDispatcher, prompts: PromptRegistry) {
        self.dispatcher = dispatcher
        self.prompts = prompts
    }

    /// Sits the question and compares. Throws only when the verifier could not be reached —
    /// a reachable verifier always produces a verdict, even if that verdict is rejection.
    public func verify(_ loaded: ItemRepository.Loaded,
                       context: RoutingContext) async throws -> Verdict {
        guard loaded.item.kind.isMultipleChoice else {
            throw Failure.unsupportedKind(loaded.item.kind)
        }
        let options = loaded.options.sorted { $0.sortOrder < $1.sortOrder }
        guard let keyIndex = options.firstIndex(where: \.isCorrect) else {
            // No key at all. Nothing to verify against, and nothing that could grade a
            // learner correctly either.
            return Verdict(status: .rejected, notes: "the item has no correct option",
                           modelID: "", agreed: false)
        }

        let rendered = try await prompts.render("verify_item", values: [
            "question": loaded.item.prompt,
            "options": options.enumerated()
                .map { "  \($0.offset). \($0.element.body)" }.joined(separator: "\n"),
        ])

        let response = try await dispatcher.dispatch(
            capability: .verifyItem,
            request: CompletionRequest(
                model: "", messages: [.init(role: .user, content: rendered.text)],
                // Short output — an index, a number, and at most a sentence. The prompt
                // forbids reasoning aloud precisely so this can stay small.
                maxOutputTokens: 512, temperature: 0, timeout: 120),
            context: context)

        let outcome = try await validator.validate(
            Payload.self, text: response.text,
            semanticCheck: { payload in
                guard payload.answer >= 0, payload.answer < options.count else {
                    throw OutputValidator.Failure.semantic(
                        "answer \(payload.answer) is outside 0..<\(options.count)")
                }
            },
            repair: { complaint in
                try await dispatcher.dispatch(
                    capability: .verifyItem,
                    request: CompletionRequest(
                        model: "", messages: [
                            .init(role: .user, content: rendered.text),
                            .init(role: .assistant, content: response.text),
                            .init(role: .user, content: complaint),
                        ], maxOutputTokens: 512, temperature: 0, timeout: 120),
                    context: context).text
            })

        let payload = outcome.value
        let confidence = payload.confidence ?? 1.0

        // A named flaw outranks agreement. A verifier that picks the same option *and* says
        // two options are defensible has found the thing that matters: the item will mark a
        // learner wrong for being right.
        if let flaw = payload.flaw?.trimmingCharacters(in: .whitespacesAndNewlines),
           !flaw.isEmpty, flaw.lowercased() != "null" {
            return Verdict(status: .rejected, notes: "verifier found a flaw: \(flaw)",
                           modelID: response.modelID, agreed: payload.answer == keyIndex)
        }

        guard payload.answer == keyIndex else {
            return Verdict(
                status: .rejected,
                notes: "verifier chose option \(payload.answer), the item's key is \(keyIndex)",
                modelID: response.modelID, agreed: false)
        }
        guard confidence >= Self.minimumConfidence else {
            // Agreement, but not confident agreement. Left unverified rather than rejected:
            // nothing was shown to be wrong, so discarding the item would be as unjustified
            // as promoting it.
            return Verdict(
                status: .unverified,
                notes: "verifier agreed at \(String(format: "%.2f", confidence)) confidence",
                modelID: response.modelID, agreed: true)
        }

        return Verdict(status: .crossModel,
                       notes: "verified blind by \(response.modelID)",
                       modelID: response.modelID, agreed: true)
    }

    public enum Failure: Error, Equatable {
        case unsupportedKind(ItemKind)
    }
}
