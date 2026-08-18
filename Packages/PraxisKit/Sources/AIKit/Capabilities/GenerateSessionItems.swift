import Foundation
import CryptoKit
import LearningCore
import Persistence
import OSLog

/// `generate_items`, for study material rather than calibration probes.
///
/// **One capability, two prompt files.** The closed registry (ADR-014) is about
/// capabilities, not templates, and `generate_items` covers both jobs — but they have
/// genuinely different contracts. A diagnostic probe is asked once, never reviewed, and
/// needs no explanation; a practice item needs distractor rationales, an explanation, and
/// variety across a batch. M3's evidence is the reason these stayed separate rather than
/// being merged into one prompt: a revision of `generate_concept_graph` that piled more
/// requirements onto an 8B model made its output measurably worse, not better
/// (`docs/17 § R3`). Two focused prompts beat one that hedges.
public struct SessionItemGenerator: Sendable {

    struct Payload: Decodable {
        struct Option: Decodable {
            let body: String
            let rationale: String?
        }
        struct GeneratedItem: Decodable {
            let kind: String?
            let prompt: String
            let options: [Option]?
            let correct: Int?
            let explanation: String?
            let difficulty: Double?
        }
        let items: [GeneratedItem]
    }

    public struct Result: Sendable {
        public let drafts: [ItemRepository.Draft]
        public let modelID: String
        public let isDegraded: Bool
        public let promptVersion: String
        /// Items thrown away, and why. A batch that quietly halved itself would show up
        /// only as a session that ran short.
        public let rejected: [String]
    }

    /// Items per call. Batching is what makes generation affordable under a free tier —
    /// eight items share one prompt's overhead — and small enough that a single bad batch
    /// doesn't waste a whole window.
    public static let batchSize = 8

    private let dispatcher: ProviderDispatcher
    private let prompts: PromptRegistry
    private let validator = OutputValidator()
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "item-gen")

    public init(dispatcher: ProviderDispatcher, prompts: PromptRegistry) {
        self.dispatcher = dispatcher
        self.prompts = prompts
    }

    /// The idempotency key for a generation request (`FR-ITM-10`).
    ///
    /// Deterministic in everything that shapes the request, so a retry after a timeout
    /// produces the same key and `ItemRepository.insert` drops the duplicate. The `nonce`
    /// is what deliberately *breaks* idempotency when the caller wants genuinely more items
    /// for the same slot rather than a retry of the last request.
    public static func seed(skillID: Int64, conceptID: Int64, band: DifficultyBand,
                            nonce: Int) -> String {
        let material = "\(skillID)|\(conceptID)|\(band.rawValue)|\(nonce)"
        return SHA256.hash(data: Data(material.utf8))
            .prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    public func generate(skillID: Int64, skillName: String, concept: Concept,
                         targetRating: Double, count: Int = batchSize, nonce: Int = 0,
                         avoidPrompts: [String] = [], recentMistakes: [String] = [],
                         learnerTraits: [LearnerTrait] = [],
                         context: RoutingContext) async throws -> Result {
        let rendered = try await prompts.render("generate_session_items", values: [
            "skill_name": skillName,
            "concept_name": concept.name,
            "concept_summary": concept.summary ?? "no summary available",
            "target_rating": "\(Int(targetRating.rounded()))",
            "count": "\(count)",
            // Truncated: a hundred previous stems would crowd out the instructions, and the
            // recent ones are the ones a model is actually likely to repeat.
            "avoid": avoidPrompts.isEmpty
                ? "(nothing yet)"
                : avoidPrompts.suffix(12).map { "- \($0)" }.joined(separator: "\n"),
            "recent_mistakes": recentMistakes.isEmpty
                ? "(nothing recorded yet)"
                : recentMistakes.suffix(5).map { "- \($0)" }.joined(separator: "\n"),
            // `FR-LMD-05`. Already filtered and budgeted by `LearnerModelPolicy` before it
            // arrives — this renders what was chosen, it does not choose.
            "learner": learnerTraits.isEmpty
                ? "(nothing established yet)"
                : learnerTraits.map { "- \($0.displayName): \($0.value.compactDescription)" }
                    .joined(separator: "\n"),
        ])

        let response = try await dispatcher.dispatch(
            capability: .generateItems,
            request: CompletionRequest(
                model: "", messages: [.init(role: .user, content: rendered.text)],
                // Measured, not generous: a six-item batch spends ~1,600 output tokens on
                // `qwen3:8b`, so eight lands near 2,100 and 4,096 is comfortable.
                //
                // This was 8,192 for a while, described in this comment as headroom that
                // "costs nothing". It does. `num_predict` sizes `num_ctx` in the Ollama
                // provider, `num_ctx` is allocated as KV cache whether it is used or not, and
                // a 10k window for 1,800 tokens of output made generation slow enough to hit
                // its own timeout. The ceiling is a claim about what the reply might be, and
                // claiming four times what it is has a price.
                maxOutputTokens: 4096, temperature: 0.5, timeout: 420),
            context: context)

        let outcome = try await validator.validate(
            Payload.self, text: response.text,
            semanticCheck: { payload in
                guard !payload.items.isEmpty else {
                    throw OutputValidator.Failure.semantic("no items were returned")
                }
            },
            // Measured, n=6 against `qwen3:8b`: two batches came back unparseable — one with
            // a stray `,"` closing every options array, one ending mid-structure with
            // `done_reason: stop` and 1,578 tokens spent, so malformation both times rather
            // than truncation. Roughly a third of batches, and without this the whole batch
            // is discarded — which shows up as a session that silently runs short rather
            // than as a generation problem. `GenerateConceptGraph` has had a repair pass
            // since M3; the capability that runs on every session did not.
            repair: { complaint in
                let repairRequest = CompletionRequest(
                    model: "", messages: [
                        .init(role: .user, content: rendered.text),
                        .init(role: .assistant, content: response.text),
                        .init(role: .user, content: complaint),
                    ], maxOutputTokens: 4096, temperature: 0, timeout: 420)
                return try await dispatcher.dispatch(capability: .generateItems,
                                                     request: repairRequest,
                                                     context: context).text
            })

        var drafts: [ItemRepository.Draft] = []
        var rejected: [String] = []
        let existingStems = Set(avoidPrompts.map { Self.stemKey($0) })

        for (index, generated) in outcome.value.items.enumerated() {
            let kind = ItemKind(rawValue: generated.kind?.lowercased() ?? "") ?? .mcq
            let prompt = generated.prompt.trimmingCharacters(in: .whitespacesAndNewlines)

            guard !prompt.isEmpty else {
                rejected.append("an item arrived with no question")
                continue
            }
            // The model was told to avoid these. Enforced here rather than trusted, because
            // a repeated stem inside the no-repeat window is precisely what makes practice
            // feel like padding.
            guard !existingStems.contains(Self.stemKey(prompt)) else {
                rejected.append("“\(prompt.prefix(40))…” repeats a question they've had")
                continue
            }

            var options: [ItemOption] = []
            if kind.isMultipleChoice {
                guard let raw = generated.options, raw.count >= 2,
                      let correct = generated.correct,
                      correct >= 0, correct < raw.count else {
                    // An out-of-range answer key would mark every response wrong and drag
                    // the learner's estimate down with nothing to catch it — the exact
                    // failure found in M3's probes (`docs/17 § R3`).
                    rejected.append("“\(prompt.prefix(40))…” had a missing or out-of-range answer key")
                    continue
                }
                options = raw.enumerated().map { offset, option in
                    ItemOption(sortOrder: offset, body: option.body,
                               isCorrect: offset == correct, rationale: option.rationale)
                }
            }

            let difficulty = min(max(generated.difficulty ?? targetRating, 600), 2000)
            drafts.append(ItemRepository.Draft(
                item: Item(
                    id: 0, uuid: UUID(), skillID: skillID, kind: kind,
                    difficulty: Self.band(forRating: difficulty),
                    eloRating: difficulty, prompt: prompt,
                    explanation: generated.explanation, origin: .ai,
                    modelID: response.modelID, promptVersion: rendered.version,
                    // One seed per item in the batch, or the second item would collide with
                    // the first and only one of the eight would ever be stored.
                    generationSeed: "\(Self.seed(skillID: skillID, conceptID: concept.id, band: Self.band(forRating: difficulty), nonce: nonce))-\(index)",
                    verification: .unverified),
                options: options,
                conceptIDs: [concept.id]))
        }

        if !rejected.isEmpty {
            logger.notice("dropped \(rejected.count) of \(outcome.value.items.count) items")
        }
        return Result(drafts: drafts, modelID: response.modelID,
                      isDegraded: response.isDegraded, promptVersion: rendered.version,
                      rejected: rejected)
    }

    /// Loose identity for a question stem, so a reworded repeat is still caught.
    static func stemKey(_ prompt: String) -> String {
        ConceptGraphNormalizer.key(prompt)
    }

    static func band(forRating rating: Double) -> DifficultyBand {
        DifficultyBand.allCases.min {
            abs($0.eloSeed - rating) < abs($1.eloSeed - rating)
        } ?? .medium
    }
}
