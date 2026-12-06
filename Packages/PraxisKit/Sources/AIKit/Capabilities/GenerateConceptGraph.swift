import Foundation
import LearningCore
import OSLog

/// `generate_concept_graph` — a skill description in, a reviewable concept DAG out.
///
/// The model proposes; this type decides what is safe to show. Nothing here writes to the
/// database: `UF-02` requires the user to accept the graph first, and a rejected generation
/// is quality signal rather than a wasted call.
public struct ConceptGraphGenerator: Sendable {

    /// The wire contract. Kept separate from `ConceptGraphDraft` so a change to what the
    /// model is asked for can never silently change what the app stores.
    struct Payload: Decodable {
        struct Concept: Decodable {
            let name: String
            let summary: String?
            let difficulty: String?
            let estMinutes: Int?

            enum CodingKeys: String, CodingKey {
                case name, summary, difficulty
                case estMinutes = "est_minutes"
            }
        }
        struct Edge: Decodable {
            let from: String
            let to: String
            let kind: String?
            let weight: Double?
        }
        let concepts: [Concept]
        let edges: [Edge]?
    }

    public struct Result: Sendable {
        public let draft: ConceptGraphDraft
        public let modelID: String
        public let tier: ModelTier
        public let isDegraded: Bool
        public let neededRepair: Bool
        public let promptVersion: String
    }

    public enum Failure: Error, Equatable {
        /// The model produced JSON that parsed but described no usable graph. Distinct from
        /// a transport failure: the answer is to author by hand or try a bigger model, not
        /// to retry.
        case emptyGraph
    }

    private let dispatcher: ProviderDispatcher
    private let prompts: PromptRegistry
    private let validator = OutputValidator()
    private let normalizer: ConceptGraphNormalizer
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "graph-gen")

    public init(dispatcher: ProviderDispatcher, prompts: PromptRegistry,
                normalizer: ConceptGraphNormalizer = .init()) {
        self.dispatcher = dispatcher
        self.prompts = prompts
        self.normalizer = normalizer
    }

    public func generate(skillName: String, goal: String?, depth: String = "practical working depth",
                         targetCount: Int = 8, existing: [String] = [],
                         context: RoutingContext) async throws -> Result {
        let rendered = try await prompts.render("generate_concept_graph", values: [
            "skill_name": skillName,
            "goal": goal?.isEmpty == false ? goal! : "not stated — infer a sensible one",
            "depth": depth,
            "target_count": "\(targetCount)",
            "existing_concepts": existing.isEmpty ? "(nothing yet)" : existing.joined(separator: ", "),
        ])

        let request = CompletionRequest(
            model: "", messages: [.init(role: .user, content: rendered.text)],
            // A compact first-pass graph keeps local models responsive. Asking an 8B CPU
            // model for a full syllabus routinely exceeds the user's patience before any
            // reviewable result appears.
            maxOutputTokens: 1024, temperature: 0.2, timeout: 240)

        let response = try await dispatcher.dispatch(
            capability: .generateConceptGraph, request: request, context: context)

        let outcome = try await validator.validate(
            Payload.self, text: response.text,
            semanticCheck: { payload in
                guard !payload.concepts.isEmpty else {
                    throw OutputValidator.Failure.semantic("no concepts were returned")
                }
            },
            repair: { complaint in
                let repairRequest = CompletionRequest(
                    model: "", messages: [
                        .init(role: .user, content: rendered.text),
                        .init(role: .assistant, content: response.text),
                        .init(role: .user, content: complaint),
                    ], maxOutputTokens: 1024, temperature: 0, timeout: 240)
                return try await dispatcher.dispatch(capability: .generateConceptGraph,
                                                     request: repairRequest,
                                                     context: context).text
            })

        let draft = normalizer.normalize(
            concepts: outcome.value.concepts.map {
                ConceptGraphDraft.DraftConcept(
                    name: $0.name, summary: $0.summary,
                    difficulty: DifficultyBand(rawValue: $0.difficulty?.lowercased() ?? "") ?? .medium,
                    estimatedMinutes: $0.estMinutes ?? 30)
            },
            edges: (outcome.value.edges ?? []).map {
                ConceptGraphDraft.DraftEdge(
                    from: $0.from, to: $0.to,
                    kind: EdgeKind(rawValue: $0.kind?.lowercased() ?? "") ?? .prerequisite,
                    weight: $0.weight ?? 1.0)
            },
            existing: existing)

        guard !draft.isEmpty else { throw Failure.emptyGraph }

        if !draft.repairs.isEmpty {
            logger.notice("graph needed \(draft.repairs.count) repairs from \(response.modelID)")
        }
        return Result(draft: draft, modelID: response.modelID, tier: response.tier,
                      isDegraded: response.isDegraded, neededRepair: outcome.neededRepair,
                      promptVersion: rendered.version)
    }
}
