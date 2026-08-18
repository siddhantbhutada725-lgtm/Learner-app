import Testing
import Foundation
import LearningCore
@testable import FeatureMistakes

/// S09's model. Its job is to turn a policy decision into words a learner can act on
/// without re-deriving the policy — so the tests mostly check that the mapping is faithful
/// and that nothing is claimed on too little evidence.
@Suite("Pattern detail model")
struct PatternDetailTests {

    private func model(occurrences: Int, trend: MistakePattern.Trend = .unknown,
                       sample: Int = 0, category: MistakeCategory = .procedural,
                       remedy: RemediationPolicy.Action = .drill(conceptID: 1, items: 5),
                       instances: Int = 0) -> PatternDetailModel {
        PatternDetailModel(
            label: "Off-by-one", category: category, skillName: "DSA",
            occurrences: occurrences, firstSeenLabel: "3 Jun", lastSeenLabel: "yesterday",
            trend: trend, trendSampleSize: sample,
            remedy: .init(remedy, category: category),
            instances: (0..<instances).map {
                .init(id: Int64($0), summary: "s", category: category,
                      conceptName: nil, whenLabel: "today", isApproximate: false)
            })
    }

    // MARK: - The remedy

    @Test("A drillable pattern offers practice, with the item count in the button")
    func drillRemedy() {
        let remedy = model(occurrences: 9,
                           remedy: .drill(conceptID: 1, items: 5)).remedy
        #expect(remedy.kind == .drill)
        #expect(remedy.actionLabel == "Drill 5 questions")
    }

    /// The distinction the policy exists for, and the reason has to be on screen: without
    /// it, "re-teach" looks like a slower drill and the learner picks the drill.
    @Test("A conceptual pattern offers re-teaching and says why drilling won't work")
    func reteachRemedy() {
        let remedy = model(occurrences: 6, category: .conceptual,
                           remedy: .reteach(conceptID: 2)).remedy
        #expect(remedy.kind == .reteach)
        #expect(remedy.actionLabel == "Re-teach this")
        #expect(remedy.detail.contains("More questions won't fix this one"))
        #expect(remedy.detail.contains(MistakeCategory.conceptual.label))
    }

    /// Doing nothing is a real answer, and it must not render as a button.
    @Test("A pattern that needs nothing offers no action at all")
    func leaveAloneRemedy() {
        let remedy = model(occurrences: 2,
                           remedy: .leaveAlone(why: "improving on its own")).remedy
        #expect(remedy.kind == .leaveAlone)
        #expect(remedy.actionLabel == nil)
        #expect(remedy.detail == "Improving on its own.")
    }

    // MARK: - FR-MIS-05 and FR-MIS-06

    @Test("A claimed direction always carries the sample behind it")
    func directionCarriesSample() {
        let m = model(occurrences: 9, trend: .worsening, sample: 9)
        #expect(m.hasDirection)
        #expect(m.trendLabel == "worsening, over 9 occurrences")
    }

    /// Saying how much more is needed turns a dead end into something reachable.
    @Test("Below the threshold it says how many more occurrences a trend needs")
    func belowThresholdSaysHowFar() {
        #expect(model(occurrences: 2).trendLabel
                == "not enough for a trend — 3 more occurrences needed")
        #expect(model(occurrences: 4).trendLabel
                == "not enough for a trend — 1 more occurrence needed")
        #expect(!model(occurrences: 2).hasDirection)
    }

    /// `FR-MIS-06` sets five, and the model must read it from the detector rather than
    /// carrying a second copy that can drift.
    @Test("The threshold is the one FR-MIS-06 sets, not a local constant")
    func thresholdComesFromTheDetector() {
        #expect(TrendDetector.minimumOccurrences == 5)
        #expect(model(occurrences: 2).trendMinimum == 5)
    }

    /// At or above the threshold with no direction computed yet, it must not promise a
    /// number of occurrences that have already happened.
    @Test("At the threshold with no direction it does not ask for zero more")
    func atThresholdWithoutDirection() {
        #expect(model(occurrences: 5).trendLabel == "not enough data for a trend yet")
        #expect(model(occurrences: 12).trendLabel == "not enough data for a trend yet")
    }

    // MARK: -

    @Test("The count and the list below it never silently disagree")
    func hiddenInstancesAreCounted() {
        #expect(model(occurrences: 9, instances: 4).hiddenInstanceCount == 5)
        #expect(model(occurrences: 4, instances: 4).hiddenInstanceCount == 0)
        // Never negative, however the two numbers were produced.
        #expect(model(occurrences: 2, instances: 4).hiddenInstanceCount == 0)
    }
}
