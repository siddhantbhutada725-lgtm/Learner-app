import Testing
import Foundation
import GRDB
import LearningCore
import Persistence
import TestSupport
@testable import AIKit

private actor Scripted: ModelProvider {
    nonisolated let kind: ProviderKind = .ollama
    private var responses: [Result<String, ProviderError>]
    private(set) var sawModels: [String] = []

    init(_ responses: [Result<String, ProviderError>]) { self.responses = responses }
    func availableModels() async throws -> [String] { ["local-model"] }
    func health() async -> ProviderHealth { ProviderHealth(isReachable: true) }

    func complete(_ request: CompletionRequest) async throws -> CompletionResponse {
        sawModels.append(request.model)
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
    let local: Scripted
    let cloud: Scripted
    func provider(for model: ModelDescriptor) throws -> any ModelProvider {
        model.tier == .freeCloud ? cloud : local
    }
}

private struct Harness {
    let fixture: Fixtures.TestDatabase
    let dispatcher: ProviderDispatcher
    let prompts: PromptRegistry
    let local: Scripted
    let cloud: Scripted
    func cleanUp() { fixture.cleanUp() }

    static func repositoryRoot() -> URL {
        URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    static func make(local localResponses: [Result<String, ProviderError>],
                     cloud cloudResponses: [Result<String, ProviderError>] = [],
                     withCloud: Bool = false) async throws -> Harness {
        let fixture = try Fixtures.TestDatabase.make()
        let clock = TestClock()
        let catalogue = ModelCatalogue(database: fixture.database, clock: clock)
        try await catalogue.addProvider(.init(
            kind: .ollama, displayName: "Ollama",
            models: [.init(modelID: "local-model", tier: .local, supportsJSONSchema: true)]))
        if withCloud {
            try await catalogue.addProvider(.init(
                kind: .gemini, displayName: "Gemini", keychainRef: "gemini",
                models: [.init(modelID: "cloud-model", tier: .freeCloud,
                               contextTokens: 128_000, supportsJSONSchema: true,
                               requestsPerMinute: 10, requestsPerDay: 250)]))
        }

        let quota = QuotaLedger(database: fixture.database, clock: clock)
        let health = HealthCache(clock: clock)
        let localStub = Scripted(localResponses)
        let cloudStub = Scripted(cloudResponses)

        return Harness(
            fixture: fixture,
            dispatcher: ProviderDispatcher(
                router: ModelRouter(catalogue: catalogue, quota: quota, health: health),
                quota: quota, health: health,
                cache: ResponseCache(database: fixture.database, clock: clock),
                factory: ScriptedFactory(local: localStub, cloud: cloudStub),
                database: fixture.database, clock: clock),
            prompts: PromptRegistry(bundledDirectory: repositoryRoot()
                .appending(path: "prompts/capabilities")),
            local: localStub, cloud: cloudStub)
    }
}

@Suite("GenerateSessionItems")
struct SessionItemGeneratorTests {

    private var concept: Concept {
        Concept(id: 7, uuid: UUID(), skillID: 1, name: "Binary search",
                summary: "Halves a sorted range each step")
    }

    private static let goodBatch = """
    {"items":[
      {"kind":"mcq","prompt":"What is the worst-case comparison count for binary search on 1000 items?",
       "options":[{"body":"about 10","rationale":"correct: log2(1000)"},
                  {"body":"about 500","rationale":"thinks it halves once"},
                  {"body":"about 1000","rationale":"confuses it with linear search"},
                  {"body":"about 100","rationale":"guesses a round fraction"}],
       "correct":0,"explanation":"Each step halves the range, so it is log2 n.","difficulty":1150},
      {"kind":"mcq","prompt":"Why does binary search require a sorted input?",
       "options":[{"body":"the midpoint comparison only rules out a half if order holds"},
                  {"body":"it is faster on sorted data"},
                  {"body":"unsorted arrays cannot be indexed"},
                  {"body":"it uses recursion"}],
       "correct":0,"explanation":"Discarding a half depends on order.","difficulty":1200}
    ]}
    """

    @Test("A well-formed batch becomes storable drafts")
    func happyPath() async throws {
        let h = try await Harness.make(local: [.success(Self.goodBatch)])
        defer { h.cleanUp() }

        let result = try await SessionItemGenerator(dispatcher: h.dispatcher, prompts: h.prompts)
            .generate(skillID: 1, skillName: "DSA", concept: concept, targetRating: 1150,
                      context: RoutingContext())

        #expect(result.drafts.count == 2)
        #expect(result.rejected.isEmpty)
        #expect(result.drafts[0].options.count == 4)
        #expect(result.drafts[0].options.filter(\.isCorrect).count == 1)
        #expect(result.drafts[0].options[0].isCorrect)
        // The distractor rationale is where most of the teaching in an MCQ happens.
        #expect(result.drafts[0].options[1].rationale?.contains("halves once") == true)
        #expect(result.drafts[0].item.explanation?.isEmpty == false)
        #expect(result.drafts.allSatisfy { $0.conceptIDs == [7] })
    }

    @Test("Generated items start unverified and cannot move mastery")
    func startsUnverified() async throws {
        let h = try await Harness.make(local: [.success(Self.goodBatch)])
        defer { h.cleanUp() }

        let result = try await SessionItemGenerator(dispatcher: h.dispatcher, prompts: h.prompts)
            .generate(skillID: 1, skillName: "DSA", concept: concept, targetRating: 1150,
                      context: RoutingContext())

        #expect(result.drafts.allSatisfy { $0.item.verification == .unverified })
        #expect(result.drafts.allSatisfy { !$0.item.contributesToMastery })
    }

    @Test("An out-of-range answer key is rejected, not stored")
    func rejectsBadAnswerKey() async throws {
        // The exact failure found in M3's probes: a bad key marks every response wrong and
        // drags the learner's estimate down with nothing to catch it.
        let h = try await Harness.make(local: [.success("""
        {"items":[
          {"kind":"mcq","prompt":"Fine question","options":[{"body":"a"},{"body":"b"}],"correct":7},
          {"kind":"mcq","prompt":"Also fine","options":[{"body":"a"},{"body":"b"}],"correct":1}
        ]}
        """)])
        defer { h.cleanUp() }

        let result = try await SessionItemGenerator(dispatcher: h.dispatcher, prompts: h.prompts)
            .generate(skillID: 1, skillName: "DSA", concept: concept, targetRating: 1150,
                      context: RoutingContext())

        #expect(result.drafts.count == 1)
        #expect(result.drafts[0].item.prompt == "Also fine")
        #expect(result.rejected.count == 1)
        #expect(result.rejected[0].contains("answer key"))
    }

    @Test("A repeated stem is dropped even though the model was told to avoid it")
    func enforcesAvoidList() async throws {
        let h = try await Harness.make(local: [.success("""
        {"items":[
          {"kind":"mcq","prompt":"What is the worst case of binary search?",
           "options":[{"body":"a"},{"body":"b"}],"correct":0},
          {"kind":"mcq","prompt":"Something genuinely new",
           "options":[{"body":"a"},{"body":"b"}],"correct":0}
        ]}
        """)])
        defer { h.cleanUp() }

        let result = try await SessionItemGenerator(dispatcher: h.dispatcher, prompts: h.prompts)
            .generate(skillID: 1, skillName: "DSA", concept: concept, targetRating: 1150,
                      // Same question, different punctuation and case.
                      avoidPrompts: ["what is the worst case of binary search"],
                      context: RoutingContext())

        #expect(result.drafts.count == 1)
        #expect(result.drafts[0].item.prompt == "Something genuinely new")
        #expect(result.rejected.contains { $0.contains("repeats") })
    }

    @Test("The shipped prompt has no placeholder the generator forgets to fill")
    func promptPlaceholders() async throws {
        let h = try await Harness.make(local: [.success(Self.goodBatch)])
        defer { h.cleanUp() }

        // Sparsest possible inputs: no summary, no avoid list, no mistakes.
        _ = try await SessionItemGenerator(dispatcher: h.dispatcher, prompts: h.prompts)
            .generate(skillID: 1, skillName: "X",
                      concept: Concept(id: 1, uuid: UUID(), skillID: 1, name: "Y"),
                      targetRating: 1000, context: RoutingContext())
    }

    // MARK: - FR-ITM-10

    @Test("The same request produces the same seed; a nonce breaks it deliberately")
    func seedIdempotency() {
        let a = SessionItemGenerator.seed(skillID: 1, conceptID: 7, band: .medium, nonce: 0)
        let b = SessionItemGenerator.seed(skillID: 1, conceptID: 7, band: .medium, nonce: 0)
        let c = SessionItemGenerator.seed(skillID: 1, conceptID: 7, band: .medium, nonce: 1)
        let d = SessionItemGenerator.seed(skillID: 1, conceptID: 8, band: .medium, nonce: 0)

        #expect(a == b)      // a retry after a timeout
        #expect(a != c)      // genuinely wanting more items for the same slot
        #expect(a != d)
    }

    @Test("Every item in a batch gets a distinct seed")
    func seedsAreUniqueWithinABatch() async throws {
        // One seed for the whole batch would collide on item two, and seven of the eight
        // would be silently dropped by the repository's idempotency check.
        let h = try await Harness.make(local: [.success(Self.goodBatch)])
        defer { h.cleanUp() }

        let result = try await SessionItemGenerator(dispatcher: h.dispatcher, prompts: h.prompts)
            .generate(skillID: 1, skillName: "DSA", concept: concept, targetRating: 1150,
                      context: RoutingContext())
        let seeds = result.drafts.compactMap(\.item.generationSeed)
        #expect(Set(seeds).count == seeds.count)
        #expect(seeds.count == 2)
    }

    @Test("The band always follows the difficulty the model gave")
    func bandFollowsRating() async throws {
        let h = try await Harness.make(local: [.success("""
        {"items":[{"kind":"mcq","prompt":"Hard one","options":[{"body":"a"},{"body":"b"}],
                   "correct":0,"difficulty":1800}]}
        """)])
        defer { h.cleanUp() }

        let result = try await SessionItemGenerator(dispatcher: h.dispatcher, prompts: h.prompts)
            .generate(skillID: 1, skillName: "DSA", concept: concept, targetRating: 900,
                      context: RoutingContext())
        #expect(result.drafts[0].item.difficulty == .expert)
        #expect(result.drafts[0].item.eloRating == 1800)
    }
}

@Suite("GradeFreeText")
struct FreeTextGraderTests {

    private static let goodGrade = """
    {"score":0.75,
     "criteria":[{"name":"Reaches the correct conclusion","met":true,"note":"yes, via a different route"},
                 {"name":"Gives the reason","met":false,"note":"stated it without justifying it"}],
     "feedback":"You correctly identified that it halves each step. You didn't say why that requires sorted input, which is the part that matters.",
     "misconception":null}
    """

    @Test("A grade carries itemised criteria, not a bare verdict")
    func itemisedGrade() async throws {
        let h = try await Harness.make(local: [.success(Self.goodGrade)])
        defer { h.cleanUp() }

        let grade = try await FreeTextGrader(dispatcher: h.dispatcher, prompts: h.prompts)
            .grade(question: "Why does binary search need sorted input?",
                   referenceAnswer: "Because discarding a half depends on order.",
                   rubric: ["Reaches the correct conclusion", "Gives the reason"],
                   answer: "It halves the range each step.", context: RoutingContext())

        // FR-ITM-07: a learner told only "0.75" has learned nothing and cannot disagree.
        #expect(grade.score == 0.75)
        #expect(grade.isCorrect)
        #expect(grade.criteria.count == 2)
        #expect(grade.criteria[0].met)
        #expect(!grade.criteria[1].met)
        #expect(grade.feedback.contains("halves each step"))
        #expect(grade.misconception == nil)
    }

    @Test("The string \"null\" is not a misconception")
    func nullMisconception() async throws {
        let h = try await Harness.make(local: [.success("""
        {"score":1.0,"criteria":[],"feedback":"Correct.","misconception":"null"}
        """)])
        defer { h.cleanUp() }

        let grade = try await FreeTextGrader(dispatcher: h.dispatcher, prompts: h.prompts)
            .grade(question: "q", referenceAnswer: nil, rubric: [], answer: "a",
                   context: RoutingContext())
        #expect(grade.misconception == nil)
    }

    @Test("An empty answer scores zero without troubling a model")
    func emptyAnswer() async throws {
        let h = try await Harness.make(local: [.failure(.unreachable("must not be called"))])
        defer { h.cleanUp() }

        let grade = try await FreeTextGrader(dispatcher: h.dispatcher, prompts: h.prompts)
            .grade(question: "q", referenceAnswer: nil, rubric: [], answer: "   ",
                   context: RoutingContext())

        // Asking a model to grade nothing invites it to invent partial credit.
        #expect(grade.score == 0)
        #expect(!grade.isCorrect)
        #expect(await h.local.sawModels.isEmpty)
    }

    @Test("Feedback is never empty, even when the model gives none")
    func feedbackAlwaysPresent() async throws {
        let h = try await Harness.make(local: [.success("""
        {"score":0.4,"criteria":[],"feedback":"","misconception":null}
        """)])
        defer { h.cleanUp() }

        let grade = try await FreeTextGrader(dispatcher: h.dispatcher, prompts: h.prompts)
            .grade(question: "q", referenceAnswer: nil, rubric: [], answer: "something",
                   context: RoutingContext())
        #expect(!grade.feedback.isEmpty)
        #expect(grade.isBorderline)
    }

    @Test("An out-of-range score is refused rather than trusted")
    func rejectsImpossibleScore() async throws {
        let h = try await Harness.make(local: [
            .success("{\"score\":4.0,\"criteria\":[],\"feedback\":\"x\"}"),
            .success("{\"score\":4.0,\"criteria\":[],\"feedback\":\"x\"}"),
        ])
        defer { h.cleanUp() }

        await #expect(throws: (any Error).self) {
            try await FreeTextGrader(dispatcher: h.dispatcher, prompts: h.prompts)
                .grade(question: "q", referenceAnswer: nil, rubric: [], answer: "a",
                       context: RoutingContext())
        }
    }

    // MARK: - FR-ITM-08

    @Test("A dispute re-grades at a higher tier, not the same one again")
    func disputeEscalates() async throws {
        let h = try await Harness.make(local: [.success(Self.goodGrade)],
                                       cloud: [.success("""
        {"score":1.0,"criteria":[{"name":"Reaches the correct conclusion","met":true}],
         "feedback":"On reflection this is right.","misconception":null}
        """)], withCloud: true)
        defer { h.cleanUp() }

        let grader = FreeTextGrader(dispatcher: h.dispatcher, prompts: h.prompts)
        let escalated = try await grader.grade(
            question: "q", referenceAnswer: nil, rubric: [], answer: "a",
            context: RoutingContext(), escalate: true)

        // Re-asking the same model the same question is not a second opinion.
        #expect(escalated.modelID == "cloud-model")
        #expect(escalated.score == 1.0)
        #expect(await h.local.sawModels.isEmpty)
    }

    @Test("Raising the floor cannot reach a model that isn't there")
    func escalationCannotInventATier() async throws {
        // No cloud provider configured: the escalation has nowhere to go, and saying so is
        // better than quietly re-grading with the model that was just disputed.
        let h = try await Harness.make(local: [.success(Self.goodGrade)])
        defer { h.cleanUp() }

        await #expect(throws: (any Error).self) {
            try await FreeTextGrader(dispatcher: h.dispatcher, prompts: h.prompts)
                .grade(question: "q", referenceAnswer: nil, rubric: [], answer: "a",
                       context: RoutingContext(), escalate: true)
        }
        #expect(await h.local.sawModels.isEmpty)
    }
}
