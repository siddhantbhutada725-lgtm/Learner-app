import Testing
import Foundation
@testable import LearningCore

/// The `computeLocally` rung for `classify_mistake`.
///
/// The tests that matter most are the ones asserting it returns **nothing**. A fallback that
/// always answers looks more useful and is worse: three of the seven categories differ only
/// in what the answer says, and guessing between them files fabricated evidence into a
/// clustering step that groups by category.
@Suite("Mistake heuristic")
struct MistakeHeuristicTests {

    private let heuristic = MistakeHeuristic()

    private func signals(latency: Double, median: Double = 60, confidence: Int? = nil,
                         abandoned: Bool = false, priorSuccess: Bool = false,
                         established: Bool = false) -> MistakeHeuristic.Signals {
        .init(latencySeconds: latency, medianSeconds: median, confidence: confidence,
              wasAbandoned: abandoned, hasPriorSuccess: priorSuccess,
              isEstablished: established)
    }

    @Test("An abandoned answer is a time problem, whatever else is true")
    func abandoned() {
        #expect(heuristic.classify(signals(latency: 5, confidence: 5, abandoned: true,
                                           established: true)) == .timeManagement)
    }

    @Test("Fast and certain is a slip on established material")
    func fastConfidentEstablished() {
        #expect(heuristic.classify(signals(latency: 6, confidence: 5, established: true))
                == .careless)
    }

    /// The same signals, and the opposite reading. This pair is the discriminator the whole
    /// heuristic turns on: a fast confident wrong answer means a slip only if there was
    /// something to slip on.
    @Test("Fast and certain on unpractised material is overconfidence, not carelessness")
    func fastConfidentNew() {
        #expect(heuristic.classify(signals(latency: 6, confidence: 5, established: false))
                == .overconfidence)
    }

    @Test("Slow, unsure, and known before is a retrieval failure")
    func slowUnsureKnown() {
        #expect(heuristic.classify(signals(latency: 150, confidence: 2, priorSuccess: true))
                == .recall)
    }

    @Test("Slow and unsure on something never known is not called recall")
    func slowUnsureNeverKnown() {
        // Nothing was retrieved because nothing was there. Whatever else that is, it is
        // not a retrieval failure — prior success is the only thing separating the two.
        #expect(heuristic.classify(signals(latency: 150, confidence: 2, priorSuccess: false))
                != .recall)
    }

    @Test("A very long answer with no confidence in it is a time problem")
    func stalled() {
        #expect(heuristic.classify(signals(latency: 200, confidence: 1)) == .timeManagement)
    }

    /// Long *and* certain is someone working carefully, not someone running out of time.
    @Test("Taking a long time while confident is not a time problem")
    func slowButConfident() {
        #expect(heuristic.classify(signals(latency: 200, confidence: 5)) != .timeManagement)
    }

    // MARK: - What it refuses to say

    @Test("The three categories that need reading the answer are never guessed")
    func neverGuessesSemanticCategories() {
        // A sweep of every combination the signals can present. None may produce a label
        // that depends on what the answer actually says.
        let semantic: Set<MistakeCategory> = [.conceptual, .procedural, .misread]
        for latency in stride(from: 5.0, through: 300.0, by: 5) {
            for confidence in [nil, 1, 2, 3, 4, 5] as [Int?] {
                for priorSuccess in [true, false] {
                    for established in [true, false] {
                        let verdict = heuristic.classify(
                            signals(latency: latency, confidence: confidence,
                                    priorSuccess: priorSuccess, established: established))
                        #expect(verdict.map { !semantic.contains($0) } ?? true,
                                "guessed \(String(describing: verdict)) from signals alone")
                    }
                }
            }
        }
    }

    @Test("An ordinary wrong answer at ordinary speed gets no verdict")
    func declinesTheCommonCase() {
        #expect(heuristic.classify(signals(latency: 60, confidence: 3)) == nil)
        #expect(heuristic.classify(signals(latency: 55, confidence: 4)) == nil)
    }

    /// A learner with no history has no median, and dividing by it would make their first
    /// wrong answer a time-management problem every time.
    @Test("With no median to compare against, it declines rather than dividing by zero")
    func noMedian() {
        #expect(heuristic.classify(
            .init(latencySeconds: 90, medianSeconds: 0, confidence: 1)) == nil)
    }

    @Test("With no confidence recorded, fast answers are not called careless")
    func noConfidence() {
        // Confidence is what separates a slip from a fast correct instinct that missed.
        #expect(heuristic.classify(signals(latency: 6, confidence: nil, established: true))
                == nil)
    }
}
