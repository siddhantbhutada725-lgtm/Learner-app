import Foundation

/// What to do about a pattern: drill it, re-teach it, or leave it alone.
///
/// **The escalation exists because drilling a conceptual gap does not close it.** More
/// questions on a thing you have misunderstood produce more wrong answers and more evidence
/// of the same misunderstanding — the learner works harder, the graph does not move, and the
/// app looks like it is punishing them. The categories that need teaching are named on
/// `MistakeCategory.needsReteaching`, and this is where that becomes an action.
///
/// Equally: **leaving it alone is a real answer.** A pattern that is already improving needs
/// nothing, and interrupting a session to drill something the learner is visibly fixing is
/// how an app teaches you to ignore it.
public struct RemediationPolicy: Sendable {

    public enum Action: Sendable, Equatable {
        /// Practise it. The understanding is there and the execution is not.
        case drill(conceptID: Int64?, items: Int)
        /// Teach it again, differently. More questions will not help.
        case reteach(conceptID: Int64?)
        /// Nothing. Either it is improving on its own, or there is not enough evidence to act.
        case leaveAlone(why: String)
    }

    /// Occurrences before a *procedural* pattern is worth drilling.
    ///
    /// Lower than the trend threshold on purpose: acting needs less evidence than
    /// *narrating*. Telling someone their pattern is worsening is a claim about them; giving
    /// them three extra questions is not.
    public var drillThreshold: Int
    /// Occurrences of a conceptual pattern before re-teaching.
    ///
    /// Higher than the drill threshold, because re-teaching costs a whole segment of a
    /// session and being wrong about it wastes the most valuable minutes the app has.
    public var reteachThreshold: Int
    /// Items in a targeted drill (`FR-MIS-07`).
    public var drillSize: Int

    public init(drillThreshold: Int = 3, reteachThreshold: Int = 4, drillSize: Int = 5) {
        self.drillThreshold = drillThreshold
        self.reteachThreshold = reteachThreshold
        self.drillSize = drillSize
    }

    public func action(for pattern: MistakePattern, conceptID: Int64? = nil) -> Action {
        guard !pattern.isResolved else {
            return .leaveAlone(why: "already resolved")
        }
        // Improving needs nothing. This is checked before the thresholds so that a pattern
        // which is both frequent *and* getting better is left to finish getting better.
        if pattern.trend == .improving {
            return .leaveAlone(why: "improving on its own")
        }

        if pattern.category.needsReteaching {
            guard pattern.occurrences >= reteachThreshold else {
                return .leaveAlone(
                    why: "only \(pattern.occurrences) so far — too early to re-teach")
            }
            return .reteach(conceptID: conceptID)
        }

        guard pattern.occurrences >= drillThreshold else {
            return .leaveAlone(why: "only \(pattern.occurrences) so far")
        }
        return .drill(conceptID: conceptID, items: drillSize)
    }

    /// The one pattern worth raising in a recap, or none.
    ///
    /// **At most one** (`docs/05 § S02d`). A recap listing eight patterns is a recap nobody
    /// reads, and the one that matters is not the most recent — it is the one that is both
    /// frequent and not improving.
    public func mostWorthAddressing(_ patterns: [MistakePattern]) -> MistakePattern? {
        patterns
            .filter { !$0.isResolved && $0.trend != .improving }
            .filter { !isLeaveAlone(action(for: $0)) }
            // Worsening beats flat; then frequency; then recency. A worsening pattern seen
            // three times deserves attention over a flat one seen ten.
            .max {
                (Self.urgency($0.trend), $0.occurrences, $0.lastSeenAt.millis)
                    < (Self.urgency($1.trend), $1.occurrences, $1.lastSeenAt.millis)
            }
    }

    private func isLeaveAlone(_ action: Action) -> Bool {
        if case .leaveAlone = action { return true }
        return false
    }

    private static func urgency(_ trend: MistakePattern.Trend) -> Int {
        switch trend {
        case .worsening: 3
        case .flat: 2
        case .unknown: 1
        case .improving: 0
        }
    }
}
