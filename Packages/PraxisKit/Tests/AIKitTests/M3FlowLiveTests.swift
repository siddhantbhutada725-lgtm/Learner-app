import Testing
import Foundation
import GRDB
import LearningCore
import Persistence
import TestSupport
@testable import AIKit

/// The whole M3 flow against a real model: a one-line description becomes a concept graph, a
/// probe pool, a placement, and a 30-day plan.
///
/// This is the milestone's acceptance criterion made runnable. It cannot judge whether the
/// placement is one *you'd* agree with — that is the dogfooding run — but it prints every
/// artifact so the judgement takes a minute rather than an afternoon, and it asserts the
/// structural properties that must hold whatever the model says.
///
/// **Opt-in, and deliberately not part of preflight.** Unlike `OllamaLiveTests` — which
/// asserts protocol-level facts a model cannot get wrong — this one is at the mercy of what
/// the model returns on the day. It has already failed a preflight run for no reason but a
/// slow call, and a milestone-close gate that depends on a model's mood is a gate that gets
/// switched off. It is a dogfooding instrument: run it when you want to look at the output.
///
/// ```bash
/// PRAXIS_RUN_FLOW=1 swift test --package-path Packages/PraxisKit --filter M3FlowLiveTests
/// ```
///
/// `PRAXIS_FLOW_MODEL` picks the model; the default is the smallest one likely to produce a
/// usable graph at all.
enum M3Flow {
    static let isEnabled = ProcessInfo.processInfo.environment["PRAXIS_RUN_FLOW"] != nil
    static let model = ProcessInfo.processInfo.environment["PRAXIS_FLOW_MODEL"] ?? "qwen3:8b"

    /// The skill under test. A real one, deliberately: a toy description produces a toy
    /// graph and tells you nothing about whether this works.
    static let skillName = "Swift concurrency"
    static let goal = "shipping production async code, and understanding actor isolation"

    /// The simulated learner. Answers by the same logistic the engine assumes, so the run
    /// exercises selection and termination the way a real one would, deterministically.
    static let trueTheta = 1150.0
}

/// Always returns a real Ollama provider. Simpler and clearer here than threading base URLs
/// through `LiveProviderFactory` by database id.
private struct DirectOllamaFactory: ProviderFactory {
    func provider(for model: ModelDescriptor) throws -> any ModelProvider {
        OllamaProvider(baseURL: Ollama.baseURL)
    }
}

@Suite("M3 flow (live)", .enabled(if: M3Flow.isEnabled && Ollama.isRunning), .serialized)
struct M3FlowLiveTests {

    private struct Harness {
        let fixture: Fixtures.TestDatabase
        let dispatcher: ProviderDispatcher
        let prompts: PromptRegistry
        let knowledge: KnowledgeRepository
        let diagnostics: DiagnosticRepository
        let roadmaps: RoadmapRepository
        let clock: TestClock
        func cleanUp() { fixture.cleanUp() }
    }

    private func harness() async throws -> Harness {
        let fixture = try Fixtures.TestDatabase.make()
        let clock = TestClock()
        let catalogue = ModelCatalogue(database: fixture.database, clock: clock)
        try await catalogue.addProvider(.init(
            kind: .ollama, displayName: "Ollama",
            models: [.init(modelID: M3Flow.model, tier: .local, contextTokens: 32_768,
                           supportsJSONSchema: true)]))

        let quota = QuotaLedger(database: fixture.database, clock: clock)
        let health = HealthCache(clock: clock)
        let events = SQLiteEventJournal(database: fixture.database)
        let undo = UndoCoordinator(database: fixture.database, clock: clock)

        return Harness(
            fixture: fixture,
            dispatcher: ProviderDispatcher(
                router: ModelRouter(catalogue: catalogue, quota: quota, health: health),
                quota: quota, health: health,
                cache: ResponseCache(database: fixture.database, clock: clock),
                factory: DirectOllamaFactory(),
                database: fixture.database, clock: clock),
            prompts: PromptRegistry(bundledDirectory: Self.repositoryRoot()
                .appending(path: "prompts/capabilities")),
            knowledge: KnowledgeRepository(database: fixture.database, undo: undo,
                                           events: events, clock: clock),
            diagnostics: DiagnosticRepository(database: fixture.database, undo: undo,
                                              events: events, clock: clock),
            roadmaps: RoadmapRepository(database: fixture.database, undo: undo,
                                        events: events, clock: clock),
            clock: clock)
    }

    private static func repositoryRoot() -> URL {
        URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    /// The acceptance criterion, end to end.
    @Test("A skill description produces a concept graph", .timeLimit(.minutes(5)))
    func graphOnly() async throws {
        let harness = try await harness()
        defer { harness.cleanUp() }

        let result = try await ConceptGraphGenerator(dispatcher: harness.dispatcher,
                                                     prompts: harness.prompts)
            .generate(skillName: M3Flow.skillName, goal: M3Flow.goal,
                      context: RoutingContext())

        #expect(result.draft.concepts.count >= 5)
        #expect(result.draft.topologicalNames().count == result.draft.concepts.count)
    }

    @Test("A description becomes a placement and a 30-day plan", .timeLimit(.minutes(10)))
    func fullFlow() async throws {
        let harness = try await harness()
        defer { harness.cleanUp() }
        let started = ContinuousClock.now
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt

        // ── 1. Concept graph ────────────────────────────────────────────────────────────
        let graphResult = try await ConceptGraphGenerator(dispatcher: harness.dispatcher,
                                                          prompts: harness.prompts)
            .generate(skillName: M3Flow.skillName, goal: M3Flow.goal, targetCount: 8,
                      context: RoutingContext())
        let graphElapsed = ContinuousClock.now - started

        print("\n═══ CONCEPT GRAPH ═══  \(M3Flow.model) · \(graphElapsed)")
        for name in graphResult.draft.topologicalNames() {
            guard let concept = graphResult.draft.concepts.first(where: { $0.name == name })
            else { continue }
            let after = graphResult.draft.edges
                .filter { $0.to == name && $0.kind.constrainsOrder }
                .map(\.from)
            print("  \(concept.name) [\(concept.difficulty.rawValue), \(concept.estimatedMinutes)m]"
                  + (after.isEmpty ? "" : "  ← \(after.joined(separator: ", "))"))
            if let summary = concept.summary { print("      \(summary)") }
        }
        if !graphResult.draft.repairs.isEmpty {
            print("  repairs:")
            for repair in graphResult.draft.repairs { print("    · \(repair.describedForUser)") }
        }

        #expect(graphResult.draft.concepts.count >= 5,
                "a graph this small isn't worth placing against")
        // Whatever the model produced, what comes out must be orderable.
        #expect(graphResult.draft.topologicalNames().count == graphResult.draft.concepts.count)

        // ── 2. Persist, exactly as accepting the draft does ─────────────────────────────
        let domains = try await harness.knowledge.domains()
        let skillID = try await harness.knowledge.createSkill(
            domainID: domains[0].id, name: M3Flow.skillName, goal: M3Flow.goal)

        var idsByName: [String: Int64] = [:]
        for concept in graphResult.draft.concepts {
            idsByName[concept.name] = try await harness.knowledge.createConcept(
                skillID: skillID, name: concept.name, summary: concept.summary,
                difficulty: concept.difficulty, estimatedMinutes: concept.estimatedMinutes,
                origin: .ai)
        }
        for edge in graphResult.draft.edges {
            guard let from = idsByName[edge.from], let to = idsByName[edge.to] else { continue }
            try? await harness.knowledge.addEdge(from: from, to: to, kind: edge.kind,
                                                 weight: edge.weight, skillID: skillID)
        }
        let (graph, _) = try await harness.knowledge.graph(forSkill: skillID)
        #expect(!graph.hasCycle, "a persisted graph must never be cyclic")

        // ── 3. Probes ───────────────────────────────────────────────────────────────────
        let probeResult = try await ProbeGenerator(dispatcher: harness.dispatcher,
                                                    prompts: harness.prompts)
            .generate(skillName: M3Flow.skillName,
                      concepts: ProbeGenerator.conceptsToProbe(graph: graph, limit: 8),
                      perConcept: 3, context: RoutingContext())

        print("\n═══ PROBES ═══  \(probeResult.probes.count) usable"
              + (probeResult.rejected.isEmpty ? "" : ", \(probeResult.rejected.count) rejected"))
        for reason in probeResult.rejected { print("    ! \(reason)") }
        for probe in probeResult.probes.prefix(3) {
            print("  [\(Int(probe.difficulty))] \(probe.prompt)")
            for (index, option) in probe.options.enumerated() {
                print("      \(index == probe.correctOption ? "✓" : " ") \(option)")
            }
        }
        try #require(!probeResult.probes.isEmpty, "no probes means no diagnostic")

        // ── 4. Diagnostic ───────────────────────────────────────────────────────────────
        let engine = DiagnosticEngine()
        var run = try await harness.diagnostics.startRun(skillID: skillID,
                                                         pool: probeResult.probes,
                                                         engine: engine)
        var asked = 0
        while true {
            let remaining = probeResult.probes
                .filter { !run.state.askedProbeIDs.contains($0.id) }.count
            if engine.termination(for: run.state, poolRemaining: remaining,
                                  at: harness.clock.now) != nil { break }
            guard let probe = engine.selectNext(from: probeResult.probes, state: run.state)
            else { break }

            let outcome: ProbeOutcome = probe.difficulty <= M3Flow.trueTheta ? .correct : .incorrect
            let response = DiagnosticResponse(
                probeID: probe.id, conceptID: probe.conceptID, difficulty: probe.difficulty,
                outcome: outcome, latencySeconds: 14, confidence: 3, at: harness.clock.now)

            run.state = engine.apply(response, to: run.state)
            try await harness.diagnostics.record(response, runID: run.id, state: run.state)
            harness.clock.advance(by: 14)          // a realistic pace, for the 12-minute cap
            asked += 1
        }

        let remaining = probeResult.probes
            .filter { !run.state.askedProbeIDs.contains($0.id) }.count
        let termination = engine.termination(for: run.state, poolRemaining: remaining,
                                             at: harness.clock.now) ?? .poolExhausted
        let placement = PlacementCalculator().placement(
            state: run.state, termination: termination, graph: graph,
            endedAt: harness.clock.now)
        try await harness.diagnostics.complete(runID: run.id, termination: termination,
                                               state: run.state)
        try await harness.diagnostics.apply(placement, skillID: skillID, runID: run.id)

        print("\n═══ PLACEMENT ═══  simulated learner at θ \(Int(M3Flow.trueTheta))")
        print("  estimated θ \(Int(placement.theta.rounded())) ±\(Int(placement.thetaSE.rounded()))"
              + " · \(placement.levelLabel) · \(asked) questions · \(termination)")
        for band in [Placement.Band.known, .shaky, .notMet] {
            let entries = placement.entries(in: band).filter(\.wasTested)
            guard !entries.isEmpty else { continue }
            print("  \(band.rawValue):")
            for entry in entries {
                print("    \(graph.concepts[entry.conceptID]?.name ?? "?") — \(entry.reasoning)")
            }
        }
        if !placement.inferred.isEmpty {
            print("  inferred (not tested):")
            for entry in placement.inferred {
                print("    \(graph.concepts[entry.conceptID]?.name ?? "?") — \(entry.reasoning)")
            }
        }
        if let start = placement.startingPointConceptID {
            print("  → start at: \(graph.concepts[start]?.name ?? "?")")
        }

        // The estimate should land near the ability that generated the answers. Loose, because
        // the probe difficulties are whatever the model chose.
        #expect(abs(placement.theta - M3Flow.trueTheta) < 350,
                "placement drifted far from the simulated ability")
        #expect(placement.startingPointConceptID != nil)
        #expect(placement.tested.allSatisfy { !$0.mastery.isPropagated })
        #expect(placement.inferred.allSatisfy { $0.mastery.isPropagated })

        // ── 5. Roadmap ──────────────────────────────────────────────────────────────────
        let (_, masteries) = try await harness.knowledge.graph(forSkill: skillID)
        let builder = RoadmapBuilder(configuration: .init(horizonDays: 30, weeklyMinutes: 300))
        let roadmap = await RoadmapGenerator(dispatcher: harness.dispatcher,
                                             prompts: harness.prompts, builder: builder)
            .generate(skillName: M3Flow.skillName, goal: M3Flow.goal, graph: graph,
                      masteries: masteries, placement: placement,
                      startingAt: harness.clock.now, calendar: calendar,
                      context: RoutingContext())
        try await harness.roadmaps.save(roadmap.blueprint, skillID: skillID, horizonDays: 30,
                                        generatedBy: roadmap.source.modelID,
                                        promptVersion: roadmap.promptVersion)

        print("\n═══ ROADMAP ═══  \(roadmap.source)")
        print("  \(roadmap.blueprint.rationale)")
        for day in roadmap.blueprint.days.prefix(7) {
            let items = day.items.map { "\($0.title) (\($0.estimatedMinutes)m)" }
            print("  \(day.dateKey.value): "
                  + (day.isRest ? "rest" : items.isEmpty ? "—" : items.joined(separator: " · ")))
        }
        if !roadmap.blueprint.unscheduled.isEmpty {
            print("  \(roadmap.blueprint.unscheduled.count) items didn't fit in the horizon")
        }

        #expect(roadmap.blueprint.days.count == 30)
        #expect(!roadmap.blueprint.nodes.isEmpty)

        // Whichever path produced the order, it must respect prerequisites — the model path
        // is rejected outright when it doesn't (ADR-023), so this holds either way.
        var taughtAt: [Int64: Int] = [:]
        for (index, node) in roadmap.blueprint.nodes.enumerated() where node.kind == .learn {
            if let conceptID = node.conceptID, taughtAt[conceptID] == nil {
                taughtAt[conceptID] = index
            }
        }
        for (conceptID, index) in taughtAt {
            for prerequisite in graph.prerequisites(of: conceptID) {
                if let prerequisiteIndex = taughtAt[prerequisite] {
                    let name = graph.concepts[conceptID]?.name ?? "?"
                    let before = graph.concepts[prerequisite]?.name ?? "?"
                    #expect(prerequisiteIndex < index,
                            "\(name) is scheduled before its prerequisite \(before)")
                }
            }
        }

        let total = ContinuousClock.now - started
        print("\n═══ TOTAL ═══  \(total) of model time "
              + "(the 10-minute bar also includes answering \(asked) questions)\n")
    }
}
