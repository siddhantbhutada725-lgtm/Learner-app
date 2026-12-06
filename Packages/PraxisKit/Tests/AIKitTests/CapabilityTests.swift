import Testing
import Foundation
import GRDB
import LearningCore
import Persistence
import TestSupport
@testable import AIKit

private actor ScriptedProvider: ModelProvider {
    nonisolated let kind: ProviderKind = .ollama
    private var responses: [Result<String, ProviderError>]

    init(_ responses: [Result<String, ProviderError>]) { self.responses = responses }

    func availableModels() async throws -> [String] { ["local-model"] }
    func health() async -> ProviderHealth { ProviderHealth(isReachable: true) }

    func complete(_ request: CompletionRequest) async throws -> CompletionResponse {
        let next = responses.isEmpty ? .success("{}") : responses.removeFirst()
        switch next {
        case .success(let text):
            return CompletionResponse(text: text, usage: TokenUsage(input: 10, output: 10),
                                      modelID: request.model)
        case .failure(let error): throw error
        }
    }
}

private struct ScriptedFactory: ProviderFactory {
    let provider: ScriptedProvider
    func provider(for model: ModelDescriptor) throws -> any ModelProvider { provider }
}

/// Shared setup: a dispatcher wired to a scripted local model, and a `PromptRegistry`
/// pointed at the **real** `prompts/` directory — so a placeholder added to a template
/// without a matching value in the generator fails here rather than at runtime.
private struct CapabilityHarness {
    let fixture: Fixtures.TestDatabase
    let dispatcher: ProviderDispatcher
    let prompts: PromptRegistry

    static func repositoryRoot() -> URL {
        // .../Packages/PraxisKit/Tests/AIKitTests/CapabilityTests.swift
        URL(filePath: #filePath)
            .deletingLastPathComponent()    // AIKitTests
            .deletingLastPathComponent()    // Tests
            .deletingLastPathComponent()    // PraxisKit
            .deletingLastPathComponent()    // Packages
            .deletingLastPathComponent()    // repo root
    }

    static func make(_ responses: [Result<String, ProviderError>]) async throws -> Self {
        let fixture = try Fixtures.TestDatabase.make()
        let clock = TestClock()
        let catalogue = ModelCatalogue(database: fixture.database, clock: clock)
        try await catalogue.addProvider(.init(
            kind: .ollama, displayName: "Ollama",
            models: [.init(modelID: "local-model", tier: .local, supportsJSONSchema: true)]))

        let quota = QuotaLedger(database: fixture.database, clock: clock)
        let health = HealthCache(clock: clock)
        let cache = ResponseCache(database: fixture.database, clock: clock)

        return CapabilityHarness(
            fixture: fixture,
            dispatcher: ProviderDispatcher(
                router: ModelRouter(catalogue: catalogue, quota: quota, health: health),
                quota: quota, health: health, cache: cache,
                factory: ScriptedFactory(provider: ScriptedProvider(responses)),
                database: fixture.database, clock: clock),
            prompts: PromptRegistry(
                bundledDirectory: repositoryRoot().appending(path: "prompts/capabilities")))
    }

    func cleanUp() { fixture.cleanUp() }
}

@Suite("GenerateConceptGraph")
struct ConceptGraphGeneratorTests {

    private static let goodGraph = """
    {"concepts":[
      {"name":"Arrays","summary":"Contiguous storage","difficulty":"easy","est_minutes":30},
      {"name":"Sorting","summary":"Ordering elements","difficulty":"medium","est_minutes":45},
      {"name":"Binary search","summary":"Halve a sorted range","difficulty":"medium","est_minutes":40}
    ],
     "edges":[
      {"from":"Arrays","to":"Sorting","kind":"prerequisite","weight":1.0},
      {"from":"Sorting","to":"Binary search","kind":"prerequisite","weight":0.8}
    ]}
    """

    @Test("A well-formed generation becomes a reviewable draft")
    func happyPath() async throws {
        let harness = try await CapabilityHarness.make([.success(Self.goodGraph)])
        defer { harness.cleanUp() }

        let result = try await ConceptGraphGenerator(dispatcher: harness.dispatcher,
                                                     prompts: harness.prompts)
            .generate(skillName: "DSA", goal: "interview depth", context: RoutingContext())

        #expect(result.draft.concepts.count == 3)
        #expect(result.draft.edges.count == 2)
        #expect(result.draft.repairs.isEmpty)
        #expect(!result.neededRepair)
        #expect(result.promptVersion == "v2")
    }

    @Test("The shipped prompt template has no placeholder the generator forgets to fill")
    func promptPlaceholdersAreSatisfied() async throws {
        // `PromptRegistry.render` throws on any leftover `{{...}}`, and a stray placeholder
        // reaching a model produces a confidently wrong answer about a concept literally
        // called "skill_name".
        let harness = try await CapabilityHarness.make([.success(Self.goodGraph)])
        defer { harness.cleanUp() }

        // Deliberately passing the sparsest possible inputs.
        _ = try await ConceptGraphGenerator(dispatcher: harness.dispatcher,
                                            prompts: harness.prompts)
            .generate(skillName: "X", goal: nil, context: RoutingContext())
    }

    @Test("Prose and code fences around the JSON are recovered from")
    func toleratesFences() async throws {
        let wrapped = "Sure! Here's the graph:\n```json\n\(Self.goodGraph)\n```\nHope that helps."
        let harness = try await CapabilityHarness.make([.success(wrapped)])
        defer { harness.cleanUp() }

        let result = try await ConceptGraphGenerator(dispatcher: harness.dispatcher,
                                                     prompts: harness.prompts)
            .generate(skillName: "DSA", goal: nil, context: RoutingContext())
        #expect(result.draft.concepts.count == 3)
    }

    @Test("Bad JSON gets exactly one repair attempt, then succeeds")
    func repairsOnce() async throws {
        let harness = try await CapabilityHarness.make([
            .success("I'm not going to give you JSON."),
            .success(Self.goodGraph),
        ])
        defer { harness.cleanUp() }

        let result = try await ConceptGraphGenerator(dispatcher: harness.dispatcher,
                                                     prompts: harness.prompts)
            .generate(skillName: "DSA", goal: nil, context: RoutingContext())

        #expect(result.neededRepair)
        #expect(result.draft.concepts.count == 3)
    }

    @Test("A generation with no usable concepts fails loudly rather than storing nothing")
    func emptyGraphFails() async throws {
        let harness = try await CapabilityHarness.make([
            .success("{\"concepts\":[],\"edges\":[]}"),
            .success("{\"concepts\":[],\"edges\":[]}"),
        ])
        defer { harness.cleanUp() }

        await #expect(throws: (any Error).self) {
            try await ConceptGraphGenerator(dispatcher: harness.dispatcher,
                                            prompts: harness.prompts)
                .generate(skillName: "DSA", goal: nil, context: RoutingContext())
        }
    }

    @Test("A cyclic generation is repaired and the repair is reported to the user")
    func repairsCycles() async throws {
        let cyclic = """
        {"concepts":[{"name":"A"},{"name":"B"}],
         "edges":[{"from":"A","to":"B","weight":1.0},{"from":"B","to":"A","weight":0.3}]}
        """
        let harness = try await CapabilityHarness.make([.success(cyclic)])
        defer { harness.cleanUp() }

        let result = try await ConceptGraphGenerator(dispatcher: harness.dispatcher,
                                                     prompts: harness.prompts)
            .generate(skillName: "DSA", goal: nil, context: RoutingContext())

        #expect(result.draft.edges.count == 1)
        #expect(result.draft.repairs.contains(.brokeCycle(from: "B", to: "A")))
    }
}

@Suite("GenerateRoadmap")
struct RoadmapGeneratorTests {
    private let start = Date(timeIntervalSince1970: 1_767_225_600)
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    /// 1 → 2 → 3.
    private func graph() -> ConceptGraph {
        ConceptGraph(concepts: [
            Concept(id: 1, uuid: UUID(), skillID: 1, name: "Arrays", difficulty: .easy),
            Concept(id: 2, uuid: UUID(), skillID: 1, name: "Sorting"),
            Concept(id: 3, uuid: UUID(), skillID: 1, name: "Binary search", difficulty: .hard),
        ], edges: [ConceptEdge(fromID: 1, toID: 2), ConceptEdge(fromID: 2, toID: 3)])
    }

    private func generate(_ responses: [Result<String, ProviderError>])
        async throws -> RoadmapGenerator.Result {
        let harness = try await CapabilityHarness.make(responses)
        defer { harness.cleanUp() }

        return await RoadmapGenerator(dispatcher: harness.dispatcher, prompts: harness.prompts)
            .generate(skillName: "DSA", goal: "interviews", graph: graph(), masteries: [:],
                      placement: nil, startingAt: start, calendar: calendar,
                      context: RoutingContext())
    }

    @Test("A valid model order is used, and the app still packs the calendar")
    func usesModelOrder() async throws {
        let result = try await generate([.success("""
        {"nodes":[
          {"concept":"Arrays","title":"Arrays","kind":"learn","est_minutes":30},
          {"concept":"Sorting","title":"Sorting","kind":"learn","est_minutes":45},
          {"concept":null,"title":"Checkpoint","kind":"assessment","est_minutes":20,"is_milestone":true},
          {"concept":"Binary search","title":"Binary search","kind":"learn","est_minutes":40}
        ],"rationale":"Start with arrays because everything here rests on them."}
        """)])

        #expect(result.source == .model("local-model"))
        #expect(result.blueprint.nodes.count == 4)
        #expect(result.blueprint.rationale.contains("rests on them"))
        // The model never sees a calendar; the days come from RoadmapBuilder either way.
        #expect(result.blueprint.days.count == 30)
        #expect(result.blueprint.nodes.map(\.sortOrder) == [0, 1, 2, 3])
    }

    @Test("An order that breaks the prerequisite graph is rejected for the T0 order")
    func rejectsPrerequisiteViolation() async throws {
        let result = try await generate([.success("""
        {"nodes":[
          {"concept":"Binary search","kind":"learn","est_minutes":40},
          {"concept":"Arrays","kind":"learn","est_minutes":30},
          {"concept":"Sorting","kind":"learn","est_minutes":45}
        ],"rationale":"Straight to the interesting part."}
        """)])

        guard case .modelRejected(let model, let reason) = result.source else {
            Issue.record("expected the order to be rejected, got \(result.source)")
            return
        }
        #expect(model == "local-model")
        #expect(reason.contains("Binary search"))
        #expect(reason.contains("Sorting"))

        // Rejection is not failure: a correct plan still comes out.
        #expect(!result.blueprint.nodes.isEmpty)
        let learnOrder = result.blueprint.nodes.filter { $0.kind == .learn }.compactMap(\.conceptID)
        #expect(learnOrder == [1, 2, 3])
    }

    @Test("An unreachable model still produces a plan, and says why in the user's words")
    func fallsBackWhenOffline() async throws {
        let result = try await generate([.failure(.unreachable("no ollama"))])

        // Deliberately not asserting the exact sentence: which `RoutingFailure` surfaces
        // depends on what else is configured, and pinning it here would couple this test to
        // the router's candidate ordering. What must hold is that a plan comes out and the
        // user is given a real reason rather than a shrug.
        guard case .algorithmic(let reason) = result.source else {
            Issue.record("expected the algorithmic fallback, got \(result.source)")
            return
        }
        #expect(reason?.isEmpty == false)
        #expect(!result.blueprint.nodes.isEmpty)
        #expect(result.blueprint.days.count == 30)
    }

    @Test("Unusable output still produces a plan")
    func fallsBackWhenOutputIsJunk() async throws {
        let result = try await generate([.success("I'd rather not."), .success("Still no.")])

        guard case .algorithmic = result.source else {
            Issue.record("expected the algorithmic fallback, got \(result.source)")
            return
        }
        #expect(!result.blueprint.nodes.isEmpty)
    }

    @Test("Steps naming concepts that don't exist are dropped, not invented")
    func dropsUnknownConcepts() async throws {
        let result = try await generate([.success("""
        {"nodes":[
          {"concept":"Arrays","kind":"learn"},
          {"concept":"Quantum tunnelling","kind":"learn"},
          {"concept":"Sorting","kind":"learn"}
        ],"rationale":"..."}
        """)])

        let named = result.blueprint.nodes.compactMap(\.conceptID)
        #expect(Set(named) == [1, 2])
        #expect(result.blueprint.nodes.allSatisfy { $0.title != "Quantum tunnelling" })
    }

    @Test("A repeated concept is taught once")
    func dedupesRepeatedLearnSteps() async throws {
        let result = try await generate([.success("""
        {"nodes":[
          {"concept":"Arrays","kind":"learn"},
          {"concept":"arrays","kind":"learn"},
          {"concept":"Arrays","kind":"practice"}
        ],"rationale":"..."}
        """)])

        #expect(result.blueprint.nodes.filter { $0.kind == .learn }.count == 1)
        // Practising it again is legitimate; learning it twice is not.
        #expect(result.blueprint.nodes.filter { $0.kind == .practice }.count == 1)
    }

    @Test("A skill with nothing left to do returns the empty plan without calling a model")
    func nothingToPlan() async throws {
        let harness = try await CapabilityHarness.make([.failure(.unreachable("should not be called"))])
        defer { harness.cleanUp() }

        let mastered = Dictionary(uniqueKeysWithValues: (1...3).map {
            (Int64($0), Mastery(theta: 1800, evidenceCount: 20))
        })
        let result = await RoadmapGenerator(dispatcher: harness.dispatcher,
                                            prompts: harness.prompts)
            .generate(skillName: "DSA", goal: nil, graph: graph(), masteries: mastered,
                      placement: nil, startingAt: start, calendar: calendar,
                      context: RoutingContext())

        #expect(result.blueprint.nodes.isEmpty)
        #expect(result.source == .algorithmic(reason: nil))
    }
}
