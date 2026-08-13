import Foundation

/// The rules a session obeys while it is running: when to change difficulty, when to worry
/// that nobody is there, and when a paused session stops being resumable.
///
/// All of it pure and time-injected, so "what happens to a session left paused for 25 hours"
/// is a test rather than a wait.
public struct SessionPolicy: Sendable {

    // MARK: - Difficulty adaptation (FR-SES-06)

    /// Consecutive correct answers before raising the band.
    public var raiseAfterCorrect: Int
    /// Consecutive incorrect answers before lowering it.
    ///
    /// Deliberately smaller than `raiseAfterCorrect`: being stuck is more urgent than being
    /// bored, and two wrong in a row already means the last estimate was off.
    public var lowerAfterIncorrect: Int

    // MARK: - Attention (FR-SES-05, UF-04)

    /// Focus accounting stops after the window has been inactive this long.
    public var focusGraceSeconds: TimeInterval
    /// Idle this long inside a session and the user is asked whether they are still there.
    public var idlePromptSeconds: TimeInterval
    /// Idle this long and the session pauses itself.
    public var idleAutoPauseSeconds: TimeInterval
    /// A paused session stays resumable this long (`FR-SES-09`).
    public var resumeWindowSeconds: TimeInterval
    /// An item may not be shown again within this window unless it is a scheduled review
    /// (`FR-ITM-09`).
    public var noRepeatSeconds: TimeInterval

    public init(raiseAfterCorrect: Int = 3, lowerAfterIncorrect: Int = 2,
                focusGraceSeconds: TimeInterval = 30,
                idlePromptSeconds: TimeInterval = 10 * 60,
                idleAutoPauseSeconds: TimeInterval = 20 * 60,
                resumeWindowSeconds: TimeInterval = 24 * 3600,
                noRepeatSeconds: TimeInterval = 14 * 86_400) {
        self.raiseAfterCorrect = raiseAfterCorrect
        self.lowerAfterIncorrect = lowerAfterIncorrect
        self.focusGraceSeconds = focusGraceSeconds
        self.idlePromptSeconds = idlePromptSeconds
        self.idleAutoPauseSeconds = idleAutoPauseSeconds
        self.resumeWindowSeconds = resumeWindowSeconds
        self.noRepeatSeconds = noRepeatSeconds
    }

    /// The running streak that difficulty adaptation reads.
    ///
    /// A value type rather than two counters on the session, because "3 correct then 1 wrong
    /// then 2 correct" must not read as 5 correct, and that is exactly the bug a pair of
    /// `+= 1` counters invites.
    public struct Streak: Sendable, Equatable {
        public private(set) var correct = 0
        public private(set) var incorrect = 0

        public init() {}

        public mutating func record(correct isCorrect: Bool) {
            if isCorrect {
                correct += 1
                incorrect = 0
            } else {
                incorrect += 1
                correct = 0
            }
        }

        /// Cleared whenever the band moves, so a raise is not immediately followed by
        /// another on the same evidence.
        public mutating func reset() {
            correct = 0
            incorrect = 0
        }
    }

    public enum BandChange: Sendable, Equatable {
        case raise, lower, hold
    }

    public func bandChange(for streak: Streak) -> BandChange {
        if streak.correct >= raiseAfterCorrect { return .raise }
        if streak.incorrect >= lowerAfterIncorrect { return .lower }
        return .hold
    }

    /// Applies a band change, clamped at both ends.
    ///
    /// Returning the same band when it cannot move is deliberate — the caller resets the
    /// streak either way, so someone acing every `expert` item is not re-evaluated on every
    /// single answer forever.
    public func adjusted(_ band: DifficultyBand, _ change: BandChange) -> DifficultyBand {
        let ordered = DifficultyBand.allCases
        guard let index = ordered.firstIndex(of: band) else { return band }
        switch change {
        case .raise: return ordered[min(index + 1, ordered.count - 1)]
        case .lower: return ordered[max(index - 1, 0)]
        case .hold:  return band
        }
    }

    // MARK: - Attention and lifecycle

    public enum Attention: Sendable, Equatable {
        case active
        /// Long enough to ask, not long enough to act.
        case promptStillThere
        case autoPause
    }

    public func attention(idleFor interval: TimeInterval) -> Attention {
        if interval >= idleAutoPauseSeconds { return .autoPause }
        if interval >= idlePromptSeconds { return .promptStillThere }
        return .active
    }

    /// Whether focused time should accrue, given how long the window has been unfocused.
    ///
    /// The grace period matters: switching to a browser to look something up for ten seconds
    /// is part of studying, and a focus timer that punishes it produces numbers nobody
    /// believes.
    public func countsAsFocused(unfocusedFor interval: TimeInterval) -> Bool {
        interval < focusGraceSeconds
    }

    /// A paused session past its window is closed with whatever credit it earned
    /// (`FR-SES-09`). Never discarded: the work happened.
    public func hasExpired(pausedAt: Date, now: Date) -> Bool {
        now.timeIntervalSince(pausedAt) >= resumeWindowSeconds
    }

    /// `FR-ITM-09`. A scheduled review is the one legitimate repeat — that is what review
    /// *is* — so it bypasses the window rather than being blocked by it.
    public func mayShow(lastShownAt: Date?, now: Date, isScheduledReview: Bool = false) -> Bool {
        guard !isScheduledReview else { return true }
        guard let lastShownAt else { return true }
        return now.timeIntervalSince(lastShownAt) >= noRepeatSeconds
    }
}
