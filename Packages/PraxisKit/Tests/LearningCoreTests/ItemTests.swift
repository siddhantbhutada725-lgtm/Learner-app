import Testing
import Foundation
@testable import LearningCore

@Suite("Item and verification")
struct ItemTests {
    private let now = Timestamp(millis: 1_767_225_600_000)

    private func item(_ verification: VerificationStatus = .unverified,
                      kind: ItemKind = .mcq,
                      difficulty: DifficultyBand = .medium) -> Item {
        Item(id: 1, uuid: UUID(), kind: kind, difficulty: difficulty,
             prompt: "q", verification: verification)
    }

    // MARK: - FR-ITM-04 / FR-ITM-05

    @Test("Only cross-model and above may move mastery")
    func masteryGate() {
        #expect(!VerificationStatus.unverified.contributesToMastery)
        #expect(!VerificationStatus.selfConsistent.contributesToMastery)
        #expect(VerificationStatus.crossModel.contributesToMastery)
        #expect(VerificationStatus.executed.contributesToMastery)
        #expect(VerificationStatus.userConfirmed.contributesToMastery)
    }

    @Test("A rejected item never counts, despite coming last in the case list")
    func rejectedSortsLowest() {
        // A ranking derived from `allCases.firstIndex` would put `rejected` at the top and
        // let known-bad items drive mastery. It is ordered by hand for exactly this reason.
        #expect(!VerificationStatus.rejected.contributesToMastery)
        #expect(VerificationStatus.rejected < .unverified)
        #expect(VerificationStatus.rejected < .userConfirmed)
    }

    @Test("The verification ladder is ordered as its guarantees strengthen")
    func ladderOrder() {
        let ascending: [VerificationStatus] =
            [.rejected, .unverified, .selfConsistent, .crossModel, .executed, .userConfirmed]
        #expect(ascending == ascending.sorted())
        // Execution is the only tier that isn't another opinion (docs/17 § W7).
        #expect(VerificationStatus.executed > .crossModel)
    }

    @Test("Unchecked items say so; checked ones stay quiet")
    func badges() {
        #expect(VerificationStatus.unverified.badge != nil)
        #expect(VerificationStatus.selfConsistent.badge != nil)
        #expect(VerificationStatus.crossModel.badge == nil)
        #expect(VerificationStatus.executed.badge == nil)
        #expect(item().verification.badge?.contains("won't affect your mastery") == true)
    }

    // MARK: - Kinds

    @Test("Each item kind knows how it is graded")
    func gradingMethods() {
        #expect(ItemKind.mcq.gradingMethod == .exact)
        #expect(ItemKind.multiSelect.gradingMethod == .exact)
        #expect(ItemKind.coding.gradingMethod == .testRun)
        #expect(ItemKind.longAnswer.gradingMethod == .rubricAI)
        #expect(ItemKind.practicalTask.gradingMethod == .selfReported)

        // Only free text costs a model call; everything else is instant and local.
        #expect(!item(kind: .mcq).needsAIGrading)
        #expect(item(kind: .shortAnswer).needsAIGrading)
    }

    @Test("Coding kinds require executable tests")
    func codingRequiresTests() {
        // FR-ITM-06 — the reference solution must pass its own tests before the item ships.
        #expect(ItemKind.coding.requiresTests)
        #expect(ItemKind.debugging.requiresTests)
        #expect(!ItemKind.mcq.requiresTests)
        #expect(!ItemKind.systemDesign.requiresTests)
    }

    // MARK: - Elo seeding

    @Test("An item's rating is seeded from its band and then measured")
    func eloSeeding() {
        #expect(item(difficulty: .easy).eloRating == DifficultyBand.easy.eloSeed)
        #expect(item(difficulty: .expert).eloRating == DifficultyBand.expert.eloSeed)

        // An explicit rating wins: the band is the guess, the number is the measurement.
        let measured = Item(id: 1, uuid: UUID(), difficulty: .easy, eloRating: 1450,
                            eloN: 30, prompt: "q")
        #expect(measured.eloRating == 1450)
    }

    // MARK: - Attempts

    @Test("Hint discounting is applied exactly once, here")
    func hintDiscounting() {
        // EloRater deliberately does not do this — applying it in both places would
        // silently halve the learner's credit.
        func attempt(hints: Int, score: Double) -> Attempt {
            Attempt(uuid: UUID(), itemID: 1, startedAt: now, submittedAt: now,
                    latencyMS: 1000, score: score, hintsUsed: hints)
        }
        #expect(attempt(hints: 0, score: 1).effectiveScore == 1)
        #expect(abs((attempt(hints: 1, score: 1).effectiveScore ?? 0) - 0.6) < 1e-9)
        #expect(abs((attempt(hints: 2, score: 1).effectiveScore ?? 0) - 0.36) < 1e-9)
    }

    @Test("Ungraded and wrong stay distinguishable")
    func ungradedIsNotWrong() {
        // Free-text answers advance the UI optimistically and are scored afterwards. If
        // `nil` collapsed to "wrong", every long answer would dent mastery before a model
        // had even looked at it.
        let pending = Attempt(uuid: UUID(), itemID: 1, startedAt: now, submittedAt: now,
                              latencyMS: 900, responseText: "an answer")
        #expect(!pending.isGraded)
        #expect(pending.isCorrect == nil)
        #expect(pending.effectiveScore == nil)

        let graded = Attempt(uuid: UUID(), itemID: 1, startedAt: now, submittedAt: now,
                             latencyMS: 900, isCorrect: false, score: 0)
        #expect(graded.isGraded)
    }

    @Test("A fast wrong answer is flagged as rushed")
    func rushedDetection() {
        let rushed = Attempt(uuid: UUID(), itemID: 1, startedAt: now, submittedAt: now,
                             latencyMS: 900, isCorrect: false, score: 0)
        let considered = Attempt(uuid: UUID(), itemID: 1, startedAt: now, submittedAt: now,
                                 latencyMS: 40_000, isCorrect: false, score: 0)
        #expect(rushed.wasRushed(medianLatencyMS: 30_000))
        #expect(!considered.wasRushed(medianLatencyMS: 30_000))

        // Fast and *right* is fluency, not carelessness.
        let fast = Attempt(uuid: UUID(), itemID: 1, startedAt: now, submittedAt: now,
                           latencyMS: 900, isCorrect: true, score: 1)
        #expect(!fast.wasRushed(medianLatencyMS: 30_000))
    }
}
