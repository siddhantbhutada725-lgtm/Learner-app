import Foundation
import LearningCore
import OSLog

/// Builds the probe pool a diagnostic runs on, via `generate_items`.
///
/// Deliberately **not** a seventeenth capability. The registry is closed and adding to it is
/// a considered act (ADR-014); a diagnostic probe is an item with a narrower contract, so it
/// uses `generate_items` with a prompt scoped to placement. M4 versions that prompt up for
/// full session items rather than introducing a parallel one.
public struct ProbeGenerator: Sendable {

    struct Payload: Decodable {
        struct Item: Decodable {
            let concept: String
            let prompt: String
            let options: [String]
            let correct: Int
            let difficulty: Double?
        }
        let items: [Item]
    }

    public struct Result: Sendable {
        public let probes: [DiagnosticProbe]
        public let modelID: String
        public let isDegraded: Bool
        /// Items the model returned that were thrown away, and why. A pool that quietly
        /// halved itself would show up as a mysteriously short diagnostic.
        public let rejected: [String]
    }

    private let dispatcher: ProviderDispatcher
    private let prompts: PromptRegistry
    private let validator = OutputValidator()
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "probes")

    public init(dispatcher: ProviderDispatcher, prompts: PromptRegistry) {
        self.dispatcher = dispatcher
        self.prompts = prompts
    }

    /// Concepts worth probing, in the order they are worth probing.
    ///
    /// Breadth beats depth for placement: the pool should reach across the graph rather than
    /// exhaust one branch, so this takes the shallowest schedulable concepts first.
    public static func conceptsToProbe(graph: ConceptGraph, limit: Int = 12) -> [Concept] {
        let depths = graph.depths()
        return graph.concepts.values
            .filter(\.isSchedulable)
            .sorted { ((depths[$0.id] ?? 0), $0.difficulty, $0.id)
                    < ((depths[$1.id] ?? 0), $1.difficulty, $1.id) }
            .prefix(limit)
            .map { $0 }
    }

    public func generate(skillName: String, concepts: [Concept], perConcept: Int = 3,
                         context: RoutingContext) async throws -> Result {
        guard !concepts.isEmpty else {
            return Result(probes: [], modelID: "", isDegraded: false, rejected: [])
        }
        let count = concepts.count * perConcept

        let rendered = try await prompts.render("generate_items", values: [
            "skill_name": skillName,
            "count": "\(count)",
            "concepts": concepts.map {
                "- \($0.name) (\($0.difficulty.rawValue), around \(Int($0.difficulty.eloSeed)))"
            }.joined(separator: "\n"),
        ])

        let response = try await dispatcher.dispatch(
            capability: .generateItems,
            request: CompletionRequest(
                model: "", messages: [.init(role: .user, content: rendered.text)],
                maxOutputTokens: 4096, temperature: 0.4, timeout: 180),
            context: context)

        let outcome = try await validator.validate(
            Payload.self, text: response.text,
            semanticCheck: { payload in
                guard !payload.items.isEmpty else {
                    throw OutputValidator.Failure.semantic("no items were returned")
                }
            })

        let byKey = Dictionary(concepts.map { (ConceptGraphNormalizer.key($0.name), $0) },
                               uniquingKeysWith: { first, _ in first })
        var probes: [DiagnosticProbe] = []
        var rejected: [String] = []

        for item in outcome.value.items {
            guard let concept = byKey[ConceptGraphNormalizer.key(item.concept)] else {
                rejected.append("“\(item.concept)” isn't a concept in this skill")
                continue
            }
            let probe = DiagnosticProbe(
                id: Int64(probes.count + 1),
                conceptID: concept.id,
                // Fall back to the concept's own seed rather than dropping the probe: a
                // missing difficulty makes selection worse, not impossible.
                difficulty: min(max(item.difficulty ?? concept.difficulty.eloSeed, 600), 2000),
                prompt: item.prompt,
                options: item.options,
                correctOption: item.correct)

            // The one thing that cannot be repaired: a probe whose answer key is out of
            // range would silently mark every response wrong and place the user at the floor.
            guard probe.isWellFormed else {
                rejected.append("“\(item.prompt.prefix(40))…” was malformed")
                continue
            }
            probes.append(probe)
        }

        if !rejected.isEmpty {
            logger.notice("dropped \(rejected.count) of \(outcome.value.items.count) probes")
        }
        return Result(probes: probes, modelID: response.modelID,
                      isDegraded: response.isDegraded, rejected: rejected)
    }
}
