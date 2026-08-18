import Testing
import Foundation
import LearningCore
@testable import AIKit

/// `classify_mistake`, and mostly what it does when it cannot classify.
///
/// This capability is measured below its own bar at the local tier (`docs/17 § R7`), so the
/// degraded path is not an edge case — it is the common case, and it needs to be as tested
/// as the happy one.
/// `FR-LMD-05` — what the learner model actually changes.
///
/// Until this existed the whole learner model was a screen: traits were extracted, stored,
/// decayed and displayed, and no prompt ever saw one. These assert the text reaches the
/// model, and that the beliefs which are not about teaching do not.
@Suite("Trait injection", .serialized)
struct TraitInjectionTests {

    private func trait(_ key: String, _ value: JSONValue,
                       _ confidence: Double) -> LearnerTrait {
        LearnerTrait(key: key, value: value, confidence: confidence, source: .observed,
                     firstSeenAt: Timestamp(millis: 0), updatedAt: Timestamp(Date()))
    }

    private func generate(traits: [LearnerTrait], mistakes: [String] = []) async throws
        -> String {
        let batch = #"{"items":[{"kind":"mcq","prompt":"Q?","options":[{"body":"a"},{"body":"b"},{"body":"c"},{"body":"d"}],"correct":0,"explanation":"because","difficulty":1200}]}"#
        let h = try await SharedHarness.make(local: [.success(batch)])
        defer { h.cleanUp() }

        _ = try await SessionItemGenerator(dispatcher: h.dispatcher, prompts: h.prompts)
            .generate(skillID: 1, skillName: "DSA",
                      concept: Concept(id: 1, uuid: UUID(), skillID: 1, name: "Hash Tables",
                                       summary: "key-value storage"),
                      targetRating: 1200, recentMistakes: mistakes, learnerTraits: traits,
                      context: RoutingContext())
        return await h.local.sawPrompts.first ?? ""
    }

    @Test("A teaching belief reaches the prompt, in words")
    func traitsReachThePrompt() async throws {
        let prompt = try await generate(traits: [
            trait("prefers_analogies", .bool(true), 0.8),
        ])
        #expect(prompt.contains("Prefers analogies"))
        #expect(!prompt.contains("(nothing established yet)"))
    }

    /// The block has to be present and honest when there is nothing to say, or the model
    /// sees a dangling header and invents something to fill it.
    @Test("With no beliefs the block says so rather than being empty")
    func noTraitsStillRenders() async throws {
        let prompt = try await generate(traits: [])
        #expect(prompt.contains("(nothing established yet)"))
    }

    /// The mistakes block had a slot and no source since M4, so it rendered
    /// "(nothing recorded yet)" on every batch ever generated.
    @Test("What they got wrong reaches the prompt too")
    func mistakesReachThePrompt() async throws {
        let prompt = try await generate(traits: [],
                                        mistakes: ["treated the average case as the worst"])
        #expect(prompt.contains("treated the average case as the worst"))
        #expect(!prompt.contains("(nothing recorded yet)"))
    }
}

@Suite("Classify mistake", .serialized)
struct ClassifyMistakeTests {

    private func signals(latency: Double = 60, median: Double = 60, confidence: Int? = 3,
                         abandoned: Bool = false, priorSuccess: Bool = false,
                         established: Bool = false) -> MistakeHeuristic.Signals {
        .init(latencySeconds: latency, medianSeconds: median, confidence: confidence,
              wasAbandoned: abandoned, hasPriorSuccess: priorSuccess,
              isEstablished: established)
    }

    private func classify(_ h: SharedHarness,
                          signals s: MistakeHeuristic.Signals) async throws
        -> MistakeClassifier.Classification {
        try await MistakeClassifier(dispatcher: h.dispatcher, prompts: h.prompts)
            .classify(question: "Worst case of quicksort?", correctAnswer: "O(n^2)",
                      theirAnswer: "O(n log n)", concept: "Quicksort",
                      signals: s, context: RoutingContext())
    }

    @Test("A well-formed classification is taken from the model")
    func modelPath() async throws {
        let h = try await SharedHarness.make(local: [.success(#"""
            {"category":"conceptual","summary":"treated the average case as the worst case",
             "why":"read O(n log n) as a guarantee rather than a typical result"}
            """#)])
        defer { h.cleanUp() }

        let result = try await classify(h, signals: signals())
        #expect(result.category == .conceptual)
        #expect(result.summary == "treated the average case as the worst case")
        #expect(result.why != nil)
        #expect(result.isApproximate == false)
    }

    /// The taxonomy is closed (`FR-MIS-02`). A model inventing an eighth category must be
    /// refused here — the database CHECK would refuse the row anyway, later and with a much
    /// worse error.
    @Test("A category outside the taxonomy is rejected, not stored")
    func inventedCategoryIsRejected() async throws {
        let h = try await SharedHarness.make(local: [
            .success(#"{"category":"sloppiness","summary":"was sloppy"}"#),
            .success(#"{"category":"sloppiness","summary":"was sloppy"}"#),   // repair pass
        ])
        defer { h.cleanUp() }

        // Signals say `careless`, so the fallback carries it — but the model's invented
        // label must not survive.
        let result = try await classify(h, signals: signals(latency: 5, confidence: 5,
                                                            established: true))
        #expect(result.category == .careless)
        #expect(result.isApproximate)
    }

    @Test("When the model is unreachable, the signals carry it and say so")
    func fallsBackToHeuristic() async throws {
        let h = try await SharedHarness.make(local: [.failure(.timeout)])
        defer { h.cleanUp() }

        let result = try await classify(h, signals: signals(latency: 6, confidence: 5,
                                                            established: false))
        #expect(result.category == .overconfidence)
        #expect(result.isApproximate)
        #expect(result.source.modelID == nil)
    }

    /// The property the whole design turns on. With no model and no discriminating signals,
    /// it must refuse — because `mistake.category` is what patterns cluster on, so a guessed
    /// label does not merely fail to help, it manufactures a pattern that is not there.
    @Test("With no model and no signal, it declines rather than defaulting to a category")
    func declinesRatherThanGuessing() async throws {
        let h = try await SharedHarness.make(local: [.failure(.timeout)])
        defer { h.cleanUp() }

        await #expect(throws: MistakeClassifier.Failure.notClassifiable) {
            _ = try await classify(h, signals: signals(latency: 60, confidence: 3))
        }
    }

    @Test("Unparseable output falls back rather than propagating")
    func unparseableFallsBack() async throws {
        let h = try await SharedHarness.make(local: [
            .success("I think this one is conceptual, personally."),
            .success("still not JSON"),
        ])
        defer { h.cleanUp() }

        let result = try await classify(h, signals: signals(latency: 5, confidence: 5,
                                                            established: true))
        #expect(result.category == .careless)
        #expect(result.isApproximate)
    }

    /// A heuristic verdict must not read like a model's — "treated X as if it were Y" from
    /// something that never saw the answer is a fabrication. It must not restate the
    /// category either: S08 shows that in a picker and tags the row "from timing", so a
    /// summary naming it again puts the same word on screen three times. What it can
    /// honestly say is the evidence.
    @Test("A heuristic summary states the evidence rather than restating the category")
    func heuristicSummaryIsEvidence() async throws {
        let h = try await SharedHarness.make(local: [.failure(.timeout)])
        defer { h.cleanUp() }

        let result = try await classify(h, signals: signals(latency: 5, median: 50,
                                                            confidence: 5, established: true))
        #expect(result.category == .careless)
        #expect(result.summary.contains("5s"))
        #expect(result.summary.contains("50s median"))
        #expect(result.summary.contains("5/5 confident"))
        // The word the picker already shows.
        #expect(!result.summary.lowercased().contains("careless"))
        #expect(!result.summary.isEmpty)
    }

    @Test("An abandoned answer says so rather than quoting a latency")
    func abandonedEvidence() async throws {
        let h = try await SharedHarness.make(local: [.failure(.timeout)])
        defer { h.cleanUp() }

        let result = try await classify(h, signals: signals(latency: 300, median: 60,
                                                            confidence: 1, abandoned: true))
        #expect(result.category == .timeManagement)
        #expect(result.summary.hasPrefix("Left blank"))
    }

    @Test("An empty summary is refused even when the category is valid")
    func emptySummaryIsRejected() async throws {
        let h = try await SharedHarness.make(local: [
            .success(#"{"category":"conceptual","summary":"   "}"#),
            .success(#"{"category":"conceptual","summary":""}"#),
        ])
        defer { h.cleanUp() }

        // A category with no description is invisible to clustering and useless on S08.
        await #expect(throws: MistakeClassifier.Failure.notClassifiable) {
            _ = try await classify(h, signals: signals(latency: 60, confidence: 3))
        }
    }
}
