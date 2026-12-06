import Foundation
import LearningCore
import Persistence
import AIKit
import FeatureSkills
import FeatureDiagnostic
import FeaturePlan
import OSLog

/// Drives `UF-02` end to end: a one-line description becomes a reviewed concept graph, a
/// placement, and a 30-day plan.
///
/// The orchestration lives here rather than in any feature target, because the flow crosses
/// three screens that must not import one another. Each screen gets a finished, pure model.
@MainActor
@Observable
public final class PlanningStore {
    private let knowledge: KnowledgeRepository
    private let diagnostics: DiagnosticRepository
    private let roadmaps: RoadmapRepository
    private let ai: AIStore
    private let clock: any Clock
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "planning")

    private let engine = DiagnosticEngine()
    private let placementCalculator = PlacementCalculator()

    public private(set) var newSkill = NewSkillModel()
    public private(set) var diagnostic: DiagnosticScreenModel?
    public private(set) var plan: PlanScreenModel?
    public private(set) var lastError: String?

    /// Live diagnostic state, kept out of the screen model so the view can stay pure.
    private var run: DiagnosticRepository.Run?
    private var pendingDraft: ConceptGraphDraft?
    private var pendingGraphModelID: String?
    private var questionShownAt: Date?
    private var activeSkillID: Int64?

    public init(knowledge: KnowledgeRepository, diagnostics: DiagnosticRepository,
                roadmaps: RoadmapRepository, ai: AIStore, clock: any Clock) {
        self.knowledge = knowledge
        self.diagnostics = diagnostics
        self.roadmaps = roadmaps
        self.ai = ai
        self.clock = clock
    }

    // MARK: - S19, new skill

    public func prepareNewSkill(domains: [Domain]) {
        newSkill = NewSkillModel(domains: domains)
        pendingDraft = nil
        pendingGraphModelID = nil
    }

    public func generateGraph(description: String, goal: String, domainID: Int64) async {
        newSkill = NewSkillModel(description: description, goal: goal, domainID: domainID,
                                 step: .generating(note: "Building a focused set of core concepts. "
                                     + "A local model may take a few minutes; nothing is saved yet."),
                                 domains: newSkill.domains)
        do {
            let result = try await ConceptGraphGenerator(dispatcher: ai.dispatcher,
                                                         prompts: ai.prompts)
                .generate(skillName: description, goal: goal, context: RoutingContext())

            pendingDraft = result.draft
            pendingGraphModelID = result.modelID
            newSkill = NewSkillModel(
                description: description, goal: goal, domainID: domainID,
                step: .reviewing(NewSkillModel.review(result.draft, modelID: result.modelID,
                                                      isDegraded: result.isDegraded)),
                domains: newSkill.domains)
        } catch {
            logger.error("graph generation failed: \(String(describing: error))")
            newSkill = NewSkillModel(
                description: description, goal: goal, domainID: domainID,
                step: .unavailable(reason: Self.describe(error), canAuthorManually: true),
                domains: newSkill.domains)
        }
    }

    /// Persists the accepted subset and returns the new skill's id.
    ///
    /// Nothing before this point has touched the database (`UF-02`).
    @discardableResult
    public func acceptGraph(includedNames: [String]) async -> Int64? {
        guard let draft = pendingDraft, let domainID = newSkill.domainID else { return nil }
        let included = Set(includedNames)

        do {
            let skillID = try await knowledge.createSkill(
                domainID: domainID,
                name: newSkill.description.trimmingCharacters(in: .whitespacesAndNewlines),
                goal: newSkill.goal.isEmpty ? nil : newSkill.goal)

            var idsByName: [String: Int64] = [:]
            for concept in draft.concepts where included.contains(concept.name) {
                idsByName[concept.name] = try await knowledge.createConcept(
                    skillID: skillID, name: concept.name, summary: concept.summary,
                    difficulty: concept.difficulty,
                    estimatedMinutes: concept.estimatedMinutes, origin: .ai)
            }
            for edge in draft.edges {
                guard let from = idsByName[edge.from], let to = idsByName[edge.to] else { continue }
                // The repository refuses an edge that would create a cycle. The draft is
                // already acyclic, so this is belt-and-braces — and if it ever fires, one
                // dropped edge is better than a skill that cannot be ordered.
                try? await knowledge.addEdge(from: from, to: to, kind: edge.kind,
                                             weight: edge.weight, skillID: skillID)
            }

            activeSkillID = skillID
            return skillID
        } catch {
            logger.error("accepting graph failed: \(String(describing: error))")
            lastError = Self.describe(error)
            return nil
        }
    }

    // MARK: - S05, diagnostic

    public func startDiagnostic(skillID: Int64, skillName: String) async {
        activeSkillID = skillID
        diagnostic = DiagnosticScreenModel(skillName: skillName, phase: .preparing)

        do {
            // Resume rather than restart: a diagnostic interrupted at question twenty is
            // twelve minutes of the user's attention, and it is already durable.
            if let existing = try await diagnostics.activeRun(skillID: skillID),
               !existing.pool.isEmpty {
                run = existing
                advance(skillName: skillName)
                return
            }

            let (graph, _) = try await knowledge.graph(forSkill: skillID)
            let concepts = ProbeGenerator.conceptsToProbe(graph: graph)
            let result = try await ProbeGenerator(dispatcher: ai.dispatcher, prompts: ai.prompts)
                .generate(skillName: skillName, concepts: concepts, context: RoutingContext())

            guard !result.probes.isEmpty else {
                diagnostic = DiagnosticScreenModel(
                    skillName: skillName,
                    phase: .unavailable(reason: "No questions could be generated. "
                                        + "You can still set your own levels on the skill overview."))
                return
            }
            run = try await diagnostics.startRun(skillID: skillID, pool: result.probes,
                                                 engine: engine)
            advance(skillName: skillName)
        } catch {
            if error is CancellationError || Task.isCancelled {
                diagnostic = nil
                return
            }
            logger.error("diagnostic start failed: \(String(describing: error))")
            diagnostic = DiagnosticScreenModel(skillName: skillName,
                                               phase: .unavailable(reason: Self.describe(error)))
        }
    }

    /// Records an answer and moves to the next question, or to the result.
    ///
    /// - Parameter option: the chosen index, or `nil` for "I don't know".
    public func answer(option: Int?, confidence: Int?, skillName: String) async {
        guard var current = run,
              case .asking(let question) = diagnostic?.phase,
              let probe = current.pool.first(where: { $0.id == question.id }) else { return }

        let outcome: ProbeOutcome = option == nil
            ? .dontKnow
            : (option == probe.correctOption ? .correct : .incorrect)

        let now = clock.now
        let response = DiagnosticResponse(
            probeID: probe.id, conceptID: probe.conceptID, difficulty: probe.difficulty,
            guessing: probe.guessing, outcome: outcome,
            latencySeconds: questionShownAt.map { now.timeIntervalSince($0) } ?? 0,
            confidence: confidence, at: now)

        current.state = engine.apply(response, to: current.state)
        run = current

        do {
            // Durable before the UI advances (`CLAUDE.md` invariant 3).
            try await diagnostics.record(response, runID: current.id, state: current.state)
        } catch {
            logger.error("recording response failed: \(String(describing: error))")
            lastError = Self.describe(error)
        }
        advance(skillName: skillName)
    }

    private func advance(skillName: String) {
        guard let current = run else { return }
        let now = clock.now
        let remaining = current.pool.filter { !current.state.askedProbeIDs.contains($0.id) }.count

        if let termination = engine.termination(for: current.state, poolRemaining: remaining,
                                                at: now) {
            Task { await finish(termination: termination, skillName: skillName) }
            return
        }
        guard let next = engine.selectNext(from: current.pool, state: current.state) else {
            Task { await finish(termination: .poolExhausted, skillName: skillName) }
            return
        }

        questionShownAt = now
        Task {
            let name = (try? await knowledge.concept(id: next.conceptID))?.name ?? ""
            diagnostic = DiagnosticScreenModel.asking(
                skillName: skillName, probe: next, conceptName: name,
                state: current.state, engine: engine, now: now)
        }
    }

    private func finish(termination: DiagnosticEngine.Termination, skillName: String) async {
        guard let current = run, let skillID = activeSkillID else { return }
        do {
            let (graph, _) = try await knowledge.graph(forSkill: skillID)
            let placement = placementCalculator.placement(
                state: current.state, termination: termination, graph: graph,
                endedAt: clock.now)

            try await diagnostics.complete(runID: current.id, termination: termination,
                                           state: current.state)
            try await diagnostics.apply(placement, skillID: skillID, runID: current.id)

            diagnostic = DiagnosticScreenModel.finished(skillName: skillName,
                                                        placement: placement, graph: graph)
        } catch {
            logger.error("finishing diagnostic failed: \(String(describing: error))")
            lastError = Self.describe(error)
        }
    }

    public func abandonDiagnostic() async {
        guard let current = run else { return }
        try? await diagnostics.abandon(runID: current.id)
        run = nil
        diagnostic = nil
    }

    // MARK: - S15, plan

    public func generateRoadmap(skillID: Int64, skillName: String) async {
        do {
            let skill = try await knowledge.skill(id: skillID)
            let (graph, masteries) = try await knowledge.graph(forSkill: skillID)

            let builder = RoadmapBuilder(configuration: .init(
                horizonDays: 30, weeklyMinutes: skill?.weeklyMinutesTarget ?? 300))
            let result = await RoadmapGenerator(dispatcher: ai.dispatcher, prompts: ai.prompts,
                                                builder: builder)
                .generate(skillName: skillName, goal: skill?.goal, graph: graph,
                          masteries: masteries, placement: currentPlacement,
                          startingAt: clock.now, calendar: clock.calendar,
                          context: RoutingContext())

            try await roadmaps.save(result.blueprint, skillID: skillID, horizonDays: 30,
                                    generatedBy: result.source.modelID,
                                    promptVersion: result.promptVersion)
            await loadPlan(skillID: skillID, skillName: skillName)
        } catch {
            logger.error("roadmap generation failed: \(String(describing: error))")
            lastError = Self.describe(error)
        }
    }

    public func loadPlan(skillID: Int64, skillName: String) async {
        do {
            guard let loaded = try await roadmaps.current(forSkill: skillID) else {
                plan = nil
                return
            }
            try await roadmaps.markMissedDays(before: DateKey(clock.now, calendar: clock.calendar),
                                              roadmapID: loaded.roadmap.id)
            let refreshed = try await roadmaps.current(forSkill: skillID) ?? loaded

            plan = PlanScreenModel(skillName: skillName, roadmap: refreshed.roadmap,
                                   days: refreshed.days, today: DateKey(clock.now, calendar: clock.calendar),
                                   calendar: clock.calendar)
        } catch {
            logger.error("loading plan failed: \(String(describing: error))")
            lastError = Self.describe(error)
        }
    }

    public func toggle(item: PlanScreenModel.Item, skillID: Int64, skillName: String) async {
        do {
            try await roadmaps.setItemStatus(item.isDone ? .pending : .done,
                                             itemID: item.id, title: item.title)
            await loadPlan(skillID: skillID, skillName: skillName)
        } catch {
            lastError = Self.describe(error)
        }
    }

    private var currentPlacement: Placement? {
        guard case .finished(let outcome)? = diagnostic?.phase else { return nil }
        return outcome.placement
    }

    private static func describe(_ error: any Error) -> String {
        if let error = error as? RoutingFailure { return error.userMessage }
        if let error = error as? ProviderError {
            switch error {
            case .unreachable: return "No model is reachable. Start Ollama, or add a free-tier provider in Settings."
            case .timeout: return "The model took too long to answer."
            case .outputBudgetExhausted: return "The model ran out of output budget before answering."
            default: break
            }
        }
        return String(describing: error)
    }
}
