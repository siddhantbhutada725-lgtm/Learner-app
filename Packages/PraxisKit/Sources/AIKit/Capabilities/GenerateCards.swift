import Foundation
import LearningCore
import Persistence
import OSLog

/// `generate_cards` — flashcards from material the learner has just studied (`FR-SRS-06`).
///
/// **Nothing this produces enters the schedule.** Every card comes back unapproved and waits
/// for the user, and that is not caution for its own sake: a card is reviewed on an expanding
/// interval, so a wrong one is re-taught at growing confidence for months, and the scheduler
/// working *correctly* is what makes the damage compound. It is the one place in this app
/// where a model's output would do lasting harm without a human in the loop, which is why
/// `CardRepository.insert` cannot mark a card approved and `approve` is a separate call.
public struct CardGenerator: Sendable {

    struct Payload: Decodable {
        struct GeneratedCard: Decodable {
            let front: String
            let back: String
        }
        let cards: [GeneratedCard]
    }

    public struct Result: Sendable {
        public let cards: [CardRepository.Card]
        public let modelID: String
        public let isDegraded: Bool
        public let promptVersion: String
        /// Cards thrown away, and why. A batch that quietly halved itself would otherwise
        /// show up only as a review queue that never grows.
        public let rejected: [String]
    }

    /// Cards per call. Smaller than the item batch on purpose: a card is a few dozen tokens,
    /// and the binding constraint is how many good ones the source material actually
    /// supports, not the model's output budget.
    public static let batchSize = 6

    private let dispatcher: ProviderDispatcher
    private let prompts: PromptRegistry
    private let validator = OutputValidator()
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "card-gen")

    public init(dispatcher: ProviderDispatcher, prompts: PromptRegistry) {
        self.dispatcher = dispatcher
        self.prompts = prompts
    }

    public func generate(skillName: String, concept: Concept, material: String,
                         count: Int = batchSize, avoidFronts: [String] = [],
                         context: RoutingContext) async throws -> Result {
        let rendered = try await prompts.render("generate_cards", values: [
            "skill_name": skillName,
            "concept_name": concept.name,
            "concept_summary": concept.summary ?? "no summary available",
            "count": "\(count)",
            "material": material,
            "avoid": avoidFronts.isEmpty
                ? "(nothing yet)"
                : avoidFronts.suffix(12).map { "- \($0)" }.joined(separator: "\n"),
        ])

        let response = try await dispatcher.dispatch(
            capability: .generateCards,
            request: CompletionRequest(
                model: "", messages: [.init(role: .user, content: rendered.text)],
                maxOutputTokens: 4096, temperature: 0.4, timeout: 420),
            context: context)

        let outcome = try await validator.validate(
            Payload.self, text: response.text,
            semanticCheck: { payload in
                guard !payload.cards.isEmpty else {
                    throw OutputValidator.Failure.semantic("no cards were returned")
                }
            },
            repair: { complaint in
                let repairRequest = CompletionRequest(
                    model: "", messages: [
                        .init(role: .user, content: rendered.text),
                        .init(role: .assistant, content: response.text),
                        .init(role: .user, content: complaint),
                    ], maxOutputTokens: 4096, temperature: 0, timeout: 420)
                return try await dispatcher.dispatch(capability: .generateCards,
                                                     request: repairRequest,
                                                     context: context).text
            })

        var cards: [CardRepository.Card] = []
        var rejected: [String] = []
        let existing = Set(avoidFronts.map(Self.frontKey))

        for generated in outcome.value.cards {
            let front = generated.front.trimmingCharacters(in: .whitespacesAndNewlines)
            let back = generated.back.trimmingCharacters(in: .whitespacesAndNewlines)

            guard !front.isEmpty, !back.isEmpty else {
                rejected.append("a card arrived with an empty side")
                continue
            }
            guard !existing.contains(Self.frontKey(front)) else {
                rejected.append("“\(front.prefix(40))…” repeats a card they already have")
                continue
            }
            // A back long enough to be a paragraph is a summary wearing a card's clothes.
            // It cannot be recalled in ten seconds, so it will be failed forever and become
            // a leech — the review queue's problem, created here.
            guard back.count <= 240 else {
                rejected.append("“\(front.prefix(40))…” had an answer too long to recall")
                continue
            }
            // Deliberately checked rather than trusted: the prompt forbids referring to the
            // material, and a card that says "the example above" is unanswerable in six
            // months, when the material is long gone and only the card remains.
            if let dangling = Self.danglingReference(in: front) {
                rejected.append("“\(front.prefix(40))…” refers to “\(dangling)”")
                continue
            }

            cards.append(CardRepository.Card(
                conceptID: concept.id, kind: .qa, front: front, back: back, origin: .ai))
        }

        if !rejected.isEmpty {
            logger.notice("dropped \(rejected.count) of \(outcome.value.cards.count) cards")
        }
        return Result(cards: cards, modelID: response.modelID,
                      isDegraded: response.isDegraded, promptVersion: rendered.version,
                      rejected: rejected)
    }

    /// Phrases that only mean something while the source material is in front of you.
    static func danglingReference(in front: String) -> String? {
        let phrases = ["the passage", "the example above", "the example below", "above,",
                       "mentioned above", "shown above", "the diagram", "this session",
                       "the text above", "as described above", "the code above",
                       "the snippet", "the previous question", "the following code"]
        let lowered = front.lowercased()
        return phrases.first { lowered.contains($0) }
    }

    /// Loose identity for a card front, so a reworded duplicate is still caught.
    static func frontKey(_ front: String) -> String {
        ConceptGraphNormalizer.key(front)
    }
}
