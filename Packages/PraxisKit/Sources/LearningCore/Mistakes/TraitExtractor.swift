import Foundation

/// Derives learner traits from behaviour (`FR-LMD-01`, `FR-LMD-03`).
///
/// **Every trait it proposes arrives with the evidence for it**, because `FR-LMD-02` means a
/// belief without a source should not exist and `upsertTrait` will not store one. The
/// evidence here is not a rationalisation written after the fact — it is the arithmetic the
/// conclusion was drawn from, in the numbers the learner can check against their own
/// experience.
///
/// **It refuses far more often than it concludes.** Each trait carries a minimum sample and
/// a minimum effect, and below either it produces nothing. With one user, small samples are
/// the normal case for months, and a learner model that fills up fast is a learner model
/// that is mostly wrong — S11 shows every belief the app holds, so a confident-looking row
/// built on four sessions damages the thing that screen exists to establish.
///
/// Pure: it takes counts and returns candidates. Bucketing attempts by hour needs a calendar
/// and a time zone, which is environment, so that happens in `Persistence` and arrives here
/// already counted.
public struct TraitExtractor: Sendable {

    /// What was observed, already aggregated.
    public struct Observations: Sendable, Equatable {
        /// Focus minutes of sessions that ran to completion.
        public var completedMinutes: [Int]
        /// Focus minutes of sessions that were abandoned or expired.
        public var abandonedMinutes: [Int]
        /// Correct and total attempts per hour of the local day.
        public var accuracyByHour: [Int: Tally]
        /// Attempts in the first and last third of their sessions.
        public var early: Tally
        public var late: Tally

        public init(completedMinutes: [Int] = [], abandonedMinutes: [Int] = [],
                    accuracyByHour: [Int: Tally] = [:],
                    early: Tally = Tally(), late: Tally = Tally()) {
            self.completedMinutes = completedMinutes
            self.abandonedMinutes = abandonedMinutes
            self.accuracyByHour = accuracyByHour
            self.early = early; self.late = late
        }
    }

    public struct Tally: Sendable, Equatable {
        public var correct: Int
        public var total: Int
        public init(correct: Int = 0, total: Int = 0) {
            self.correct = correct; self.total = total
        }
        public var accuracy: Double? { total == 0 ? nil : Double(correct) / Double(total) }
    }

    /// A belief the extractor is prepared to defend, with the arithmetic behind it.
    public struct Candidate: Sendable, Equatable {
        public let key: String
        public let value: JSONValue
        public let evidence: String
        /// How many observations it rests on. Becomes the row's `n=` on S11.
        public let sampleSize: Int

        public init(key: String, value: JSONValue, evidence: String, sampleSize: Int) {
            self.key = key; self.value = value
            self.evidence = evidence; self.sampleSize = sampleSize
        }
    }

    /// Sessions before session-length behaviour is worth a claim.
    public var minimumSessions: Int
    /// Attempts in each side of a comparison before the comparison means anything.
    public var minimumAttempts: Int
    /// Accuracy gap below which a difference is noise, not a trait.
    ///
    /// Ten points on a few dozen attempts is around the edge of what is distinguishable from
    /// chance without a test this module has no business running. Below it, nothing is said.
    public var minimumAccuracyGap: Double

    public init(minimumSessions: Int = 8, minimumAttempts: Int = 20,
                minimumAccuracyGap: Double = 0.10) {
        self.minimumSessions = minimumSessions
        self.minimumAttempts = minimumAttempts
        self.minimumAccuracyGap = minimumAccuracyGap
    }

    public func candidates(from observations: Observations) -> [Candidate] {
        [sessionLength(observations), peakHours(observations), fatigue(observations)]
            .compactMap { $0 }
    }

    // MARK: -

    /// How long a session can run before it stops being finished.
    ///
    /// Compares the length of sessions that completed against those that were abandoned.
    /// Only claimed when abandoned sessions ran *longer* — someone who abandons short
    /// sessions is telling you about their week, not their attention span.
    private func sessionLength(_ o: Observations) -> Candidate? {
        let total = o.completedMinutes.count + o.abandonedMinutes.count
        guard total >= minimumSessions,
              o.completedMinutes.count >= 3, o.abandonedMinutes.count >= 3 else { return nil }

        let completedMedian = Self.median(o.completedMinutes)
        let abandonedMedian = Self.median(o.abandonedMinutes)
        guard abandonedMedian > completedMedian else { return nil }
        // A few minutes either way is scheduling noise.
        guard abandonedMedian - completedMedian >= 5 else { return nil }

        return Candidate(
            key: "comfortable_session_length",
            value: .int(Int64(completedMedian)),
            evidence: "Sessions you finished ran about \(completedMedian) minutes; the "
                    + "\(o.abandonedMinutes.count) you abandoned had reached about "
                    + "\(abandonedMedian).",
            sampleSize: total)
    }

    /// The hours of the day where accuracy is materially better.
    ///
    /// Contiguity is not required and not assumed: the hours are reported as the set that
    /// measured better, because a learner with two good windows has two good windows.
    private func peakHours(_ o: Observations) -> Candidate? {
        let overall = o.accuracyByHour.values.reduce(into: Tally()) {
            $0.correct += $1.correct; $0.total += $1.total
        }
        guard overall.total >= minimumAttempts, let baseline = overall.accuracy else { return nil }

        // Only hours with enough of their own attempts to be worth comparing.
        let strong = o.accuracyByHour
            .filter { $0.value.total >= 8 }
            .filter { ($0.value.accuracy ?? 0) - baseline >= minimumAccuracyGap }
            .keys.sorted()
        guard !strong.isEmpty, strong.count < o.accuracyByHour.count else { return nil }

        let inBand = strong.reduce(into: Tally()) {
            $0.correct += o.accuracyByHour[$1]?.correct ?? 0
            $0.total += o.accuracyByHour[$1]?.total ?? 0
        }
        guard let banded = inBand.accuracy else { return nil }
        let outside = Tally(correct: overall.correct - inBand.correct,
                            total: overall.total - inBand.total)
        guard let outsideAccuracy = outside.accuracy else { return nil }

        return Candidate(
            key: "peak_hours",
            value: .string(strong.map { String(format: "%02d:00", $0) }.joined(separator: ", ")),
            evidence: "Accuracy \(Self.percent(banded)) in those hours against "
                    + "\(Self.percent(outsideAccuracy)) outside them, over \(overall.total) "
                    + "answers.",
            sampleSize: overall.total)
    }

    /// Whether accuracy falls off late in a session.
    private func fatigue(_ o: Observations) -> Candidate? {
        guard o.early.total >= minimumAttempts, o.late.total >= minimumAttempts,
              let earlyAccuracy = o.early.accuracy, let lateAccuracy = o.late.accuracy,
              earlyAccuracy - lateAccuracy >= minimumAccuracyGap else { return nil }

        return Candidate(
            key: "accuracy_falls_late_in_a_session",
            value: .bool(true),
            evidence: "\(Self.percent(lateAccuracy)) correct in the last third of your "
                    + "sessions against \(Self.percent(earlyAccuracy)) in the first, over "
                    + "\(o.early.total + o.late.total) answers.",
            sampleSize: o.early.total + o.late.total)
    }

    static func median(_ values: [Int]) -> Int {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }

    static func percent(_ value: Double) -> String { "\(Int((value * 100).rounded()))%" }
}
