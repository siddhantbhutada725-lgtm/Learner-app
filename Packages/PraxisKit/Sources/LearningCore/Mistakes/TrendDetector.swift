import Foundation

/// Whether a pattern is getting better, worse, or neither (`FR-MIS-05`, `FR-MIS-06`).
///
/// **The guard is the feature.** Three occurrences of anything can be arranged into a
/// convincing trend, and a learning app that tells you your "off-by-one problem is
/// worsening" on the strength of three data points is inventing a narrative and charging
/// you attention for it. Below the threshold this reports `unknown` and the UI says *"not
/// enough data yet"* — which is both true and, unlike a wrong trend, harmless.
///
/// Pure and time-injected: the comparison is between two halves of a window, and the window
/// is measured from an instant the caller supplies.
public struct TrendDetector: Sendable {

    /// `FR-MIS-06`. Below this, no trend is reported at all.
    ///
    /// Five is the number the requirement names. It is low for statistics and right for
    /// this: the alternative to a weak signal here is no signal, and a learner who has made
    /// the same mistake five times has genuinely made it five times.
    public static let minimumOccurrences = 5

    public var minimumOccurrences: Int
    /// How much the rate must change before it counts as movement rather than noise.
    ///
    /// Without a dead band, a pattern alternates between "improving" and "worsening" on
    /// every new mistake, which reads as instability in the learner rather than in the
    /// measure.
    public var deadBand: Double

    public init(minimumOccurrences: Int = TrendDetector.minimumOccurrences,
                deadBand: Double = 0.2) {
        self.minimumOccurrences = minimumOccurrences
        self.deadBand = deadBand
    }

    public struct Result: Sendable, Equatable {
        public let trend: MistakePattern.Trend
        /// Occurrences the verdict was computed from. Shown beside it, always.
        public let sampleSize: Int
        /// Occurrences per day in each half of the window, for the detail screen.
        public let earlierRate: Double
        public let recentRate: Double

        public init(trend: MistakePattern.Trend, sampleSize: Int,
                    earlierRate: Double = 0, recentRate: Double = 0) {
            self.trend = trend; self.sampleSize = sampleSize
            self.earlierRate = earlierRate; self.recentRate = recentRate
        }
    }

    /// Compares the rate of occurrence in the recent half of the window against the earlier
    /// half.
    ///
    /// Rate rather than count, because the halves are equal in *time* and not in
    /// opportunity — someone who studied twice as much in the second half will make more
    /// mistakes in it without having got worse. This is the honest version available without
    /// attempt counts; `RemediationPolicy` is where opportunity is actually accounted for.
    public func detect(occurrences: [Date], now: Date,
                       window: TimeInterval = 30 * 86_400) -> Result {
        let inWindow = occurrences.filter { now.timeIntervalSince($0) <= window && $0 <= now }
            .sorted()

        guard inWindow.count >= minimumOccurrences else {
            return Result(trend: .unknown, sampleSize: inWindow.count)
        }

        let midpoint = now.addingTimeInterval(-window / 2)
        let earlier = inWindow.filter { $0 < midpoint }.count
        let recent = inWindow.filter { $0 >= midpoint }.count
        let halfDays = (window / 2) / 86_400

        let earlierRate = Double(earlier) / halfDays
        let recentRate = Double(recent) / halfDays

        // Compared proportionally: going from 4 a week to 2 is the same improvement as 2 to
        // 1, and an absolute threshold would call only the first one real.
        guard earlierRate > 0 else {
            // Nothing earlier to compare against — everything is recent, which is not
            // evidence of worsening, only of a pattern that has just appeared.
            return Result(trend: .unknown, sampleSize: inWindow.count,
                          earlierRate: earlierRate, recentRate: recentRate)
        }

        let change = (recentRate - earlierRate) / earlierRate
        let trend: MistakePattern.Trend =
            change < -deadBand ? .improving
            : change > deadBand ? .worsening
            : .flat

        return Result(trend: trend, sampleSize: inWindow.count,
                      earlierRate: earlierRate, recentRate: recentRate)
    }
}
