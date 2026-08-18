import Testing
import Foundation
@testable import LearningCore

/// The trait producer. Most of these tests are about **what it refuses to conclude** —
/// S11 shows every belief the app holds, so a confident row built on four sessions damages
/// the exact thing that screen exists to establish.
@Suite("Trait extractor")
struct TraitExtractorTests {

    private let extractor = TraitExtractor()

    private func tally(_ correct: Int, _ total: Int) -> TraitExtractor.Tally {
        .init(correct: correct, total: total)
    }

    // MARK: - What it refuses

    @Test("No observations produce no beliefs")
    func emptyProducesNothing() {
        #expect(extractor.candidates(from: .init()).isEmpty)
    }

    @Test("Too few sessions produce no session-length belief")
    func sessionLengthNeedsSessions() {
        let thin = TraitExtractor.Observations(completedMinutes: [20, 22, 21],
                                               abandonedMinutes: [40, 45])
        #expect(!extractor.candidates(from: thin).contains { $0.key == "comfortable_session_length" })
    }

    /// Someone who abandons *short* sessions is telling you about their week, not their
    /// attention span.
    @Test("Abandoning short sessions is not read as a length preference")
    func abandoningShortSessionsSaysNothing() {
        let inverted = TraitExtractor.Observations(
            completedMinutes: [40, 42, 38, 41, 39],
            abandonedMinutes: [8, 10, 6, 9])
        #expect(!extractor.candidates(from: inverted).contains { $0.key == "comfortable_session_length" })
    }

    @Test("A small accuracy difference is noise, not a trait")
    func smallGapsAreNotClaimed() {
        // Five points apart, over plenty of attempts. Still nothing.
        let noise = TraitExtractor.Observations(early: tally(80, 100), late: tally(75, 100))
        #expect(!extractor.candidates(from: noise)
            .contains { $0.key == "accuracy_falls_late_in_a_session" })
    }

    @Test("A large accuracy difference on too few attempts is still not claimed")
    func bigGapsOnThinDataAreNotClaimed() {
        let thin = TraitExtractor.Observations(early: tally(9, 10), late: tally(3, 10))
        #expect(!extractor.candidates(from: thin)
            .contains { $0.key == "accuracy_falls_late_in_a_session" })
    }

    /// If every hour is a peak hour, there is no peak hour.
    @Test("An hour band covering the whole day is not a finding")
    func peakHoursNeedsContrast() {
        var byHour: [Int: TraitExtractor.Tally] = [:]
        for hour in 9...12 { byHour[hour] = tally(9, 10) }
        let uniform = TraitExtractor.Observations(accuracyByHour: byHour)
        #expect(!extractor.candidates(from: uniform).contains { $0.key == "peak_hours" })
    }

    @Test("An hour with barely any attempts cannot become a peak hour")
    func thinHoursAreIgnored() {
        var byHour: [Int: TraitExtractor.Tally] = [:]
        byHour[9] = tally(3, 3)          // perfect, and meaningless
        for hour in 14...18 { byHour[hour] = tally(6, 10) }
        let candidates = extractor.candidates(from: .init(accuracyByHour: byHour))
        #expect(!candidates.contains { $0.key == "peak_hours" })
    }

    // MARK: - What it will say, and with what behind it

    @Test("A clear session-length preference is claimed, with both medians in the evidence")
    func sessionLengthIsClaimed() {
        let observations = TraitExtractor.Observations(
            completedMinutes: [25, 24, 26, 25, 23],
            abandonedMinutes: [45, 50, 42, 48])
        guard let trait = extractor.candidates(from: observations)
            .first(where: { $0.key == "comfortable_session_length" }) else {
            Issue.record("expected a session-length trait"); return
        }
        #expect(trait.value == .int(25))
        #expect(trait.sampleSize == 9)
        // `FR-LMD-02`: the evidence is the arithmetic, in numbers the learner can check.
        #expect(trait.evidence.contains("25 minutes"))
        // Upper-middle on an even count, so [42, 45, 48, 50] reads 48 rather than 46.5.
        // Deliberate: these are whole minutes shown to a person, not a statistic.
        #expect(trait.evidence.contains("48"))
    }

    @Test("A real peak band is claimed, against the accuracy outside it")
    func peakHoursIsClaimed() {
        var byHour: [Int: TraitExtractor.Tally] = [:]
        byHour[9] = tally(17, 20)
        byHour[10] = tally(16, 20)
        byHour[21] = tally(10, 20)
        byHour[22] = tally(9, 20)
        guard let trait = extractor.candidates(from: .init(accuracyByHour: byHour))
            .first(where: { $0.key == "peak_hours" }) else {
            Issue.record("expected a peak-hours trait"); return
        }
        #expect(trait.value == .string("09:00, 10:00"))
        #expect(trait.sampleSize == 80)
        #expect(trait.evidence.contains("against"))
    }

    @Test("A real late-session drop is claimed, with both halves in the evidence")
    func fatigueIsClaimed() {
        let observations = TraitExtractor.Observations(early: tally(84, 100),
                                                       late: tally(62, 100))
        guard let trait = extractor.candidates(from: observations)
            .first(where: { $0.key == "accuracy_falls_late_in_a_session" }) else {
            Issue.record("expected a fatigue trait"); return
        }
        #expect(trait.value == .bool(true))
        #expect(trait.evidence.contains("84%"))
        #expect(trait.evidence.contains("62%"))
        #expect(trait.sampleSize == 200)
    }

    @Test("Every candidate carries evidence and a sample size, always")
    func everyCandidateIsEvidenced() {
        var byHour: [Int: TraitExtractor.Tally] = [:]
        byHour[9] = tally(17, 20); byHour[21] = tally(10, 20)
        let candidates = extractor.candidates(from: .init(
            completedMinutes: [25, 24, 26, 25, 23], abandonedMinutes: [45, 50, 42, 48],
            accuracyByHour: byHour, early: tally(84, 100), late: tally(62, 100)))

        #expect(candidates.count == 3)
        for candidate in candidates {
            #expect(!candidate.evidence.isEmpty)
            #expect(candidate.sampleSize > 0)
            // A belief whose evidence quotes no number is a rationalisation.
            #expect(candidate.evidence.rangeOfCharacter(from: .decimalDigits) != nil)
        }
    }
}
