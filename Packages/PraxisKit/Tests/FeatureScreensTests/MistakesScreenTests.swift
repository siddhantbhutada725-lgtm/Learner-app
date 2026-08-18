import Testing
import Foundation
import LearningCore
@testable import FeatureMistakes

/// S08's model. Almost everything here is about **not overstating what is known** — which is
/// the screen's whole problem, since on this machine most categories come from timing rather
/// than from a model reading the answer.
@Suite("Mistakes screen model")
struct MistakesScreenTests {

    private func pattern(occurrences: Int, trend: MistakePattern.Trend,
                         sample: Int) -> MistakesScreenModel.Pattern {
        .init(id: 1, label: "Off-by-one in loop bounds", category: .procedural,
              occurrences: occurrences, trend: trend, trendSampleSize: sample,
              skillName: "DSA", firstSeenLabel: "3 Jun", lastSeenLabel: "yesterday")
    }

    private func recent(_ id: Int64, approximate: Bool,
                        userSet: Bool = false) -> MistakesScreenModel.Recent {
        .init(id: id, summary: "something", category: .careless, conceptName: "Arrays",
              whenLabel: "today", isApproximate: approximate, isUserSet: userSet)
    }

    /// `FR-MIS-06`. With one user most patterns sit below the threshold for a long time, and
    /// a confident direction on n=3 is how an app teaches you to distrust it.
    @Test("An unknown trend says so instead of drawing an arrow")
    func unknownTrendHasNoDirection() {
        let unknown = pattern(occurrences: 3, trend: .unknown, sample: 3)
        #expect(unknown.trendLabel == "not enough data for a trend")
        #expect(unknown.hasDirection == false)
    }

    @Test("A claimed direction always carries the sample it was computed over")
    func directionCarriesItsSample() {
        let worsening = pattern(occurrences: 9, trend: .worsening, sample: 9)
        #expect(worsening.hasDirection)
        // A direction with no sample size is a claim you have no way to check.
        #expect(worsening.trendLabel.contains("9"))
        #expect(worsening.trendLabel.contains("worsening"))
    }

    // MARK: - The two honest counts

    @Test("When every row came from timing, it says so in those words")
    func allApproximate() {
        let model = MistakesScreenModel(windowLabel: "w",
                                        recent: [recent(1, approximate: true),
                                                 recent(2, approximate: true)])
        #expect(model.approximateCount == 2)
        #expect(model.approximateNotice?.contains("None of these were read by a model") == true)
    }

    @Test("When only some came from timing, it counts them rather than generalising")
    func someApproximate() {
        let model = MistakesScreenModel(windowLabel: "w",
                                        recent: [recent(1, approximate: true),
                                                 recent(2, approximate: false),
                                                 recent(3, approximate: false)])
        #expect(model.approximateNotice?.contains("1 of 3") == true)
    }

    @Test("With nothing approximate there is no caveat at all")
    func noneApproximate() {
        let model = MistakesScreenModel(windowLabel: "w",
                                        recent: [recent(1, approximate: false)])
        #expect(model.approximateNotice == nil)
    }

    /// The sentence that stops the screen reading as a complete record of your errors. The
    /// classifier declines rather than guessing, so the list is systematically short.
    @Test("Wrong answers that could not be categorised are counted, not hidden")
    func unclassifiedIsSurfaced() {
        let model = MistakesScreenModel(windowLabel: "w",
                                        recent: [recent(1, approximate: false)],
                                        unclassifiedCount: 7)
        #expect(model.unclassifiedNotice?.contains("7 other wrong answers") == true)
        #expect(model.unclassifiedNotice?.contains("aren't listed") == true)
    }

    @Test("One uncategorised answer reads as one, not as a plural")
    func unclassifiedSingular() {
        let model = MistakesScreenModel(windowLabel: "w", unclassifiedCount: 1)
        #expect(model.unclassifiedNotice?.contains("1 other wrong answer ") == true)
        #expect(model.unclassifiedNotice?.contains("it isn't listed") == true)
    }

    @Test("With nothing uncategorised there is no caveat")
    func nothingUnclassified() {
        #expect(MistakesScreenModel(windowLabel: "w").unclassifiedNotice == nil)
    }

    // MARK: -

    /// An empty screen and an empty screen with hidden work behind it are different states.
    @Test("A screen with only uncategorised answers is not empty")
    func notEmptyWhenSomethingWasHidden() {
        #expect(MistakesScreenModel(windowLabel: "w").isEmpty)
        #expect(!MistakesScreenModel(windowLabel: "w", unclassifiedCount: 3).isEmpty)
    }

    @Test("The category bars never divide by zero")
    func peakIsNeverZero() {
        #expect(MistakesScreenModel(windowLabel: "w").categoryPeak == 1)
        #expect(MistakesScreenModel(windowLabel: "w",
                                    categoryCounts: [.init(category: .careless, count: 0)])
                    .categoryPeak == 1)
    }

    @Test("The category name shown is never the database's spelling")
    func categoryNamesAreForPeople() {
        // `time_management` is a column value, not something to put in front of anyone.
        #expect(MistakeCategory.timeManagement.rawValue == "time_management")
        #expect(MistakeCategory.timeManagement.displayName == "time management")
        for category in MistakeCategory.allCases {
            #expect(!category.displayName.contains("_"))
        }
    }
}
