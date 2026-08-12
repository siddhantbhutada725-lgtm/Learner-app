import Foundation
import LearningCore
import OSLog

/// `generate_roadmap` — the model proposes an order, the app owns the calendar.
///
/// The degraded behaviour for this capability is `computeLocally` (`CapabilityRegistry`),
/// and `RoadmapBuilder` is that floor. So this type has an unusual property worth stating:
/// **it cannot fail.** Offline, out of quota, invalid JSON, or an order that violates the
/// prerequisite graph — every path ends in a usable plan, and the result says which one
/// produced it.
public struct RoadmapGenerator: Sendable {

    struct Payload: Decodable {
        struct Node: Decodable {
            let concept: String?
            let title: String?
            let kind: String?
            let estMinutes: Int?
            let isMilestone: Bool?

            enum CodingKeys: String, CodingKey {
                case concept, title, kind
                case estMinutes = "est_minutes"
                case isMilestone = "is_milestone"
            }
        }
        let nodes: [Node]
        let rationale: String?
    }

    /// Which path produced the plan. Surfaced in the UI, because "a model ordered this" and
    /// "arithmetic ordered this" deserve different amounts of scrutiny from the user.
    public enum Source: Sendable, Equatable {
        case model(String)
        /// The model's order broke the prerequisite graph and was rejected.
        case modelRejected(String, reason: String)
        case algorithmic(reason: String?)

        public var modelID: String? {
            if case .model(let id) = self { return id }
            return nil
        }
    }

    public struct Result: Sendable {
        public let blueprint: RoadmapBuilder.Blueprint
        public let source: Source
        public let promptVersion: String?
    }

    private let dispatcher: ProviderDispatcher
    private let prompts: PromptRegistry
    private let validator = OutputValidator()
    private let builder: RoadmapBuilder
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "roadmap-gen")

    public init(dispatcher: ProviderDispatcher, prompts: PromptRegistry,
                builder: RoadmapBuilder = .init()) {
        self.dispatcher = dispatcher
        self.prompts = prompts
        self.builder = builder
    }

    public func generate(skillName: String, goal: String?, graph: ConceptGraph,
                         masteries: [Int64: Mastery], placement: Placement?,
                         startingAt start: Date, calendar: Calendar,
                         context: RoutingContext) async -> Result {
        let fallback = builder.build(graph: graph, masteries: masteries,
                                     startingAt: start, calendar: calendar)
        guard !fallback.nodes.isEmpty else {
            return Result(blueprint: fallback, source: .algorithmic(reason: nil),
                          promptVersion: nil)
        }

        do {
            let rendered = try await prompts.render("generate_roadmap", values: [
                "skill_name": skillName,
                "goal": goal?.isEmpty == false ? goal! : "not stated",
                "horizon_days": "\(builder.configuration.horizonDays)",
                "weekly_minutes": "\(builder.configuration.weeklyMinutes)",
                "placement_summary": Self.summarise(placement),
                "concepts": Self.describe(graph: graph, masteries: masteries,
                                          placement: placement),
            ])

            let response = try await dispatcher.dispatch(
                capability: .generateRoadmap,
                request: CompletionRequest(
                    model: "", messages: [.init(role: .user, content: rendered.text)],
                    maxOutputTokens: 3072, temperature: 0.3, timeout: 150),
                context: context)

            let outcome = try await validator.validate(
                Payload.self, text: response.text,
                semanticCheck: { payload in
                    guard !payload.nodes.isEmpty else {
                        throw OutputValidator.Failure.semantic("no nodes were returned")
                    }
                })

            let nodes = resolve(outcome.value, graph: graph, masteries: masteries)
            guard !nodes.isEmpty else {
                return Result(blueprint: fallback,
                              source: .modelRejected(response.modelID,
                                                     reason: "none of its steps named a real concept"),
                              promptVersion: rendered.version)
            }

            // The one check that cannot be waived. An order that teaches something before
            // its prerequisite is not a plan with a flaw, it is a plan that fails in week
            // one — and the app already knows a correct order, so there is nothing to gain
            // by shipping a broken one.
            if let violation = firstPrerequisiteViolation(in: nodes, graph: graph) {
                logger.notice("rejected model roadmap: \(violation, privacy: .public)")
                return Result(blueprint: fallback,
                              source: .modelRejected(response.modelID, reason: violation),
                              promptVersion: rendered.version)
            }

            let rationale = outcome.value.rationale?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return Result(
                blueprint: builder.plan(nodes: nodes, startingAt: start, calendar: calendar,
                                        rationale: rationale?.isEmpty == false
                                            ? rationale! : fallback.rationale),
                source: .model(response.modelID),
                promptVersion: rendered.version)

        } catch {
            // Every failure lands here and every failure still produces a plan.
            logger.notice("roadmap fell back to T0: \(String(describing: error), privacy: .public)")
            return Result(blueprint: fallback,
                          source: .algorithmic(reason: Self.reason(for: error)),
                          promptVersion: nil)
        }
    }

    // MARK: - Resolving the model's order

    private func resolve(_ payload: Payload, graph: ConceptGraph,
                         masteries: [Int64: Mastery]) -> [RoadmapNode] {
        let byKey = Dictionary(
            graph.concepts.values.map { (ConceptGraphNormalizer.key($0.name), $0) },
            uniquingKeysWith: { first, _ in first })

        var nodes: [RoadmapNode] = []
        var seen: Set<Int64> = []

        for node in payload.nodes {
            let kind = RoadmapNodeKind(rawValue: node.kind?.lowercased() ?? "") ?? .learn
            let concept = node.concept.flatMap { byKey[ConceptGraphNormalizer.key($0)] }

            // A step that names a concept the graph does not have is dropped rather than
            // guessed at; a step with no concept (assessment, review) is legitimate.
            if node.concept != nil, concept == nil { continue }
            if let concept, kind == .learn {
                guard seen.insert(concept.id).inserted else { continue }
            }

            nodes.append(RoadmapNode(
                conceptID: concept?.id,
                title: node.title?.isEmpty == false ? node.title! : (concept?.name ?? "Checkpoint"),
                kind: kind, sortOrder: nodes.count,
                estimatedMinutes: min(max(node.estMinutes ?? concept?.estimatedMinutes ?? 30, 5), 240),
                isMilestone: node.isMilestone ?? (kind == .assessment)))
        }
        return nodes
    }

    /// The first place the order teaches something before a prerequisite it schedules later.
    private func firstPrerequisiteViolation(in nodes: [RoadmapNode],
                                            graph: ConceptGraph) -> String? {
        var taughtAt: [Int64: Int] = [:]
        for (index, node) in nodes.enumerated() where node.kind == .learn {
            if let conceptID = node.conceptID, taughtAt[conceptID] == nil {
                taughtAt[conceptID] = index
            }
        }

        for (conceptID, index) in taughtAt.sorted(by: { $0.value < $1.value }) {
            for prerequisite in graph.prerequisites(of: conceptID) {
                // A prerequisite the plan never teaches is fine — it is already known, or
                // out of scope. Only teaching it *later* is the contradiction.
                guard let prerequisiteIndex = taughtAt[prerequisite],
                      prerequisiteIndex > index else { continue }
                let name = graph.concepts[conceptID]?.name ?? "#\(conceptID)"
                let before = graph.concepts[prerequisite]?.name ?? "#\(prerequisite)"
                return "it placed “\(name)” before its prerequisite “\(before)”"
            }
        }
        return nil
    }

    // MARK: - Prompt inputs

    private static func summarise(_ placement: Placement?) -> String {
        guard let placement else { return "no diagnostic has been run yet" }
        let provisional = placement.isProvisional ? " (provisional — the run was cut short)" : ""
        return "overall θ \(Int(placement.theta.rounded())) ±\(Int(placement.thetaSE.rounded())), "
             + "\(placement.levelLabel), from \(placement.probeCount) questions\(provisional)"
    }

    private static func describe(graph: ConceptGraph, masteries: [Int64: Mastery],
                                 placement: Placement?) -> String {
        graph.concepts.values.sorted { ($0.name, $0.id) < ($1.name, $1.id) }.map { concept in
            let prerequisites = graph.prerequisites(of: concept.id)
                .compactMap { graph.concepts[$0]?.name }
            let standing = placement?.entry(concept.id).map { entry in
                entry.wasTested ? entry.band.rawValue : "\(entry.band.rawValue) (inferred)"
            } ?? Self.standing(masteries[concept.id])

            return "- \(concept.name) · \(concept.difficulty.rawValue) · \(standing)"
                 + (prerequisites.isEmpty ? "" : " · after: \(prerequisites.joined(separator: ", "))")
        }.joined(separator: "\n")
    }

    private static func standing(_ mastery: Mastery?) -> String {
        guard let mastery, mastery.hasAbilityData else { return "not met" }
        return switch mastery.score {
        case 70...: "known"
        case 35..<70: "shaky"
        default: "not met"
        }
    }

    /// The sentence shown under the plan when no model shaped it.
    ///
    /// Cast explicitly rather than pattern-matching the existential: a `switch` over
    /// `any Error` silently fails to match enum cases that carry associated values, so the
    /// specific reasons all collapse into the default and the user is told "no model could
    /// be used" when the truth was "your quota is spent".
    private static func reason(for error: any Error) -> String {
        if let error = error as? ProviderError {
            return switch error {
            case .unreachable, .timeout, .modelNotFound: "no model was reachable"
            case .rateLimited: "the free-tier quota is spent"
            case .outputBudgetExhausted: "the model ran out of output budget before answering"
            case .unauthorized: "the provider rejected the credentials"
            case .cancelled: "the request was cancelled"
            case .badRequest, .serverError, .malformedResponse: "the model call failed"
            }
        }
        if error is OutputValidator.Failure {
            return "the model's answer didn't match the required shape"
        }
        // `RoutingFailure` already owns the user-facing phrasing for every way routing can
        // decline, including the quota reset time. Reusing it keeps one vocabulary.
        if let error = error as? RoutingFailure {
            return error.userMessage
        }
        return "ordered here because no model could be used"
    }
}
