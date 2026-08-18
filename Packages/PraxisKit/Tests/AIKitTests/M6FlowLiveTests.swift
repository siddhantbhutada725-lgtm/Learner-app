import Testing
import Foundation
import GRDB
import LearningCore
import Persistence
import TestSupport
@testable import AIKit

/// The whole M6 flow against a real model: wrong answers become classified mistakes, mistakes
/// become patterns, and behaviour becomes traits.
///
/// **This is the milestone's acceptance criterion made runnable.** M6 is done when "the top
/// three patterns are ones you recognise as genuinely yours", which no test can judge — so
/// this prints every artifact and asserts only what must hold whatever the model says.
///
/// It is expected to show the local tier failing. `classify_mistake` measures at 18% macro
/// on `qwen3:8b` and answers `conceptual` for 192 of 203 cases (`docs/17 § R7`), so the
/// interesting output here is *how much of the pipeline that ruins* — a taxonomy collapsed
/// to one label still clusters, and the patterns it produces are the thing to look at.
///
/// **Opt-in, and deliberately not in preflight**, for the same reason as `M3FlowLiveTests`:
/// a gate that depends on a model's mood is a gate that gets switched off.
///
/// ```bash
/// PRAXIS_RUN_FLOW=1 swift test --package-path Packages/PraxisKit --filter M6FlowLiveTests
/// ```
enum M6Flow {
    static let isEnabled = ProcessInfo.processInfo.environment["PRAXIS_RUN_FLOW"] != nil
    static let model = ProcessInfo.processInfo.environment["PRAXIS_FLOW_MODEL"] ?? "qwen3:8b"

    /// Wrong answers with a known shape, so the classifications can be read against what
    /// actually happened rather than against a guess.
    ///
    /// Deliberately spread across the taxonomy and deliberately *repetitive in two places*:
    /// the two average-vs-worst-case answers are one misunderstanding twice, and the two
    /// loop-bound answers are another. If clustering works, those are the patterns.
    struct Case {
        let concept: String
        let question: String
        let correct: String
        let answer: String
        let latency: Double
        let median: Double
        let confidence: Int
        let established: Bool
        let priorSuccess: Bool
        /// What a person reading this would call it. Not asserted — printed beside the
        /// model's answer so the two can be compared at a glance.
        let expected: MistakeCategory
    }

    static let cases: [Case] = [
        .init(concept: "Quicksort",
              question: "What is the worst-case time complexity of quicksort?",
              correct: "O(n^2)",
              answer: "O(n log n) — the partitioning guarantees it splits evenly each time.",
              latency: 55, median: 50, confidence: 4, established: true, priorSuccess: false,
              expected: .conceptual),
        .init(concept: "Hash Tables",
              question: "What is the worst-case lookup time of a hash table?",
              correct: "O(n), when every key collides into one bucket.",
              answer: "O(1) — hashing is constant time, that is the whole point of a hash.",
              latency: 48, median: 50, confidence: 4, established: true, priorSuccess: false,
              expected: .conceptual),
        .init(concept: "Binary Search",
              question: "Given lo = 3 and hi = 8, what is the midpoint?",
              correct: "5",
              answer: "6 — I did (3 + 8) / 2 and rounded up.",
              latency: 52, median: 48, confidence: 3, established: true, priorSuccess: true,
              expected: .procedural),
        .init(concept: "Binary Search",
              question: "In a loop with lo <= hi, what should hi become on a large mid?",
              correct: "hi = mid - 1",
              answer: "hi = mid — which made the loop spin forever on a two-element range.",
              latency: 60, median: 50, confidence: 3, established: true, priorSuccess: true,
              expected: .procedural),
        .init(concept: "Merge Sort",
              question: "What is the SPACE complexity of merge sort?",
              correct: "O(n)",
              answer: "O(n log n), because it splits log n times and merges n per level.",
              latency: 58, median: 55, confidence: 4, established: true, priorSuccess: false,
              expected: .misread),
        .init(concept: "Binary Search",
              question: "Time complexity of binary search on a sorted array?",
              correct: "O(log n)",
              answer: "O(n log n)",
              latency: 4, median: 45, confidence: 5, established: true, priorSuccess: true,
              expected: .careless),
        .init(concept: "Recurrences",
              question: "State the Master Theorem case for T(n) = 2T(n/2) + n.",
              correct: "O(n log n)",
              answer: "I know we covered this. Something with n^log_b(a) — it has gone.",
              latency: 140, median: 30, confidence: 1, established: true, priorSuccess: true,
              expected: .recall),
        .init(concept: "Suffix Automata",
              question: "What is the state count bound of a suffix automaton?",
              correct: "At most 2n - 1 states.",
              answer: "n states, one per character — obviously.",
              latency: 14, median: 55, confidence: 5, established: false, priorSuccess: false,
              expected: .overconfidence),
    ]
}

private struct DirectOllamaFactory: ProviderFactory {
    func provider(for model: ModelDescriptor) throws -> any ModelProvider {
        OllamaProvider(baseURL: Ollama.baseURL)
    }
}

@Suite("M6 flow (live)", .enabled(if: M6Flow.isEnabled && Ollama.isRunning), .serialized)
struct M6FlowLiveTests {

    private struct Harness {
        let fixture: Fixtures.TestDatabase
        let dispatcher: ProviderDispatcher
        let prompts: PromptRegistry
        let clock: TestClock
        func cleanUp() { fixture.cleanUp() }
    }

    private func harness() async throws -> Harness {
        let fixture = try Fixtures.TestDatabase.make()
        let clock = TestClock()
        let catalogue = ModelCatalogue(database: fixture.database, clock: clock)
        try await catalogue.addProvider(.init(
            kind: .ollama, displayName: "Ollama",
            models: [.init(modelID: M6Flow.model, tier: .local, contextTokens: 32_768,
                           supportsJSONSchema: true)]))
        let quota = QuotaLedger(database: fixture.database, clock: clock)
        let health = HealthCache(clock: clock)

        return Harness(
            fixture: fixture,
            dispatcher: ProviderDispatcher(
                router: ModelRouter(catalogue: catalogue, quota: quota, health: health),
                quota: quota, health: health,
                cache: ResponseCache(database: fixture.database, clock: clock),
                factory: DirectOllamaFactory(),
                database: fixture.database, clock: clock),
            prompts: PromptRegistry(bundledDirectory: URL(filePath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent()
                .appending(path: "prompts/capabilities")),
            clock: clock)
    }

    @Test("Wrong answers become classified mistakes, patterns, and traits",
          .timeLimit(.minutes(10)))
    func flow() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let classifier = MistakeClassifier(dispatcher: h.dispatcher, prompts: h.prompts)

        print("\n\u{1B}[1mM6 flow — \(M6Flow.model)\u{1B}[0m\n")
        print("\u{1B}[1mCLASSIFICATION\u{1B}[0m")

        var classified: [(M6Flow.Case, MistakeClassifier.Classification)] = []
        var agreed = 0
        let started = ContinuousClock.now

        for (index, testCase) in M6Flow.cases.enumerated() {
            let signals = MistakeHeuristic.Signals(
                latencySeconds: testCase.latency, medianSeconds: testCase.median,
                confidence: testCase.confidence, hasPriorSuccess: testCase.priorSuccess,
                isEstablished: testCase.established)
            do {
                let verdict = try await classifier.classify(
                    question: testCase.question, correctAnswer: testCase.correct,
                    theirAnswer: testCase.answer, concept: testCase.concept,
                    signals: signals, context: RoutingContext())
                classified.append((testCase, verdict))
                let matches = verdict.category == testCase.expected
                if matches { agreed += 1 }
                print("  \(matches ? "✓" : "✗") \(index + 1). expected \(testCase.expected.rawValue), "
                      + "got \(verdict.category.rawValue)"
                      + (verdict.isApproximate ? " (heuristic)" : ""))
                print("      “\(verdict.summary)”")
            } catch {
                print("  ! \(index + 1). \(testCase.expected.rawValue): "
                      + "not classifiable — \(String(describing: error))")
            }
        }

        let elapsed = ContinuousClock.now - started
        print("\n  agreement with a human reading: \(agreed)/\(M6Flow.cases.count)")
        print("  classified \(classified.count) of \(M6Flow.cases.count) in "
              + "\(Int(elapsed.inMilliseconds / 1000))s\n")

        // ── Clustering ──────────────────────────────────────────────────────────────
        print("\u{1B}[1mCLUSTERING\u{1B}[0m")
        let clusterable = classified.filter {
            LexicalVectoriser.isClusterable(classifiedBy: $0.1.source.modelID ?? "heuristic")
        }
        print("  \(clusterable.count) of \(classified.count) were read by a model and can "
              + "be grouped")

        let vectoriser = LexicalVectoriser()
        // Fitted to what the model actually wrote, as `MistakeCoordinator` does.
        let weights = vectoriser.weights(over: clusterable.map { $0.1.summary })
        let clusters = PatternClusterer(threshold: LexicalVectoriser.clusteringThreshold)
            .cluster(clusterable.enumerated().map { index, pair in
                .init(id: Int64(index), category: pair.1.category,
                      embedding: vectoriser.vector(for: pair.1.summary, weights: weights),
                      summary: pair.1.summary)
            })

        if clusters.isEmpty {
            print("  no patterns — nothing resembled anything else closely enough")
        }
        for cluster in clusters {
            print("  · \(cluster.category.rawValue) ×\(cluster.occurrences): “\(cluster.label)”")
            for member in cluster.members.dropFirst() {
                print("      with: “\(member.summary)”")
            }
        }

        // ── Traits ──────────────────────────────────────────────────────────────────
        print("\n\u{1B}[1mTRAITS\u{1B}[0m")
        let observations = TraitExtractor.Observations(
            completedMinutes: [25, 24, 26, 25, 23],
            abandonedMinutes: [45, 50, 42, 48],
            accuracyByHour: [9: .init(correct: 17, total: 20),
                             10: .init(correct: 16, total: 20),
                             21: .init(correct: 10, total: 20),
                             22: .init(correct: 9, total: 20)],
            early: .init(correct: 84, total: 100), late: .init(correct: 62, total: 100))
        let traits = TraitExtractor().candidates(from: observations)
        for trait in traits {
            let use = LearnerTrait(key: trait.key, value: trait.value,
                                   firstSeenAt: Timestamp(millis: 0),
                                   updatedAt: Timestamp(millis: 0)).use
            print("  · \(trait.key) = \(trait.value.compactDescription)  [\(use.rawValue)]")
            print("      \(trait.evidence)")
        }
        print("")

        // Structural only. What the model *says* is the thing being looked at, and asserting
        // it would make this a gate on a model's mood rather than an instrument.
        #expect(!classified.isEmpty, "the model classified nothing at all")
        for (_, verdict) in classified {
            #expect(!verdict.summary.isEmpty)
            #expect(MistakeCategory.allCases.contains(verdict.category))
        }
        #expect(traits.count == 3)
    }
}
