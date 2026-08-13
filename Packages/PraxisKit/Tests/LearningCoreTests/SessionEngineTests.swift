import Testing
import Foundation
@testable import LearningCore

@Suite("AbilityScale")
struct AbilityScaleTests {

    @Test("400 points is one decade of odds")
    func eloSemantics() {
        #expect(abs(AbilityScale.probability(theta: 1200, difficulty: 1200) - 0.5) < 1e-9)
        // 400 above → 10:1 → 0.909…
        #expect(abs(AbilityScale.probability(theta: 1600, difficulty: 1200) - 10.0 / 11) < 1e-9)
        #expect(abs(AbilityScale.probability(theta: 800, difficulty: 1200) - 1.0 / 11) < 1e-9)
    }

    @Test("difficulty(forSuccess:) inverts probability")
    func inverseIsExact() {
        for target in [0.5, 0.7, 0.85, 0.95] {
            let difficulty = AbilityScale.difficulty(theta: 1300, forSuccess: target)
            let recovered = AbilityScale.probability(theta: 1300, difficulty: difficulty)
            #expect(abs(recovered - target) < 1e-9)
        }
    }

    @Test("An easier target means an easier item")
    func targetOrdering() {
        let easy = AbilityScale.difficulty(theta: 1200, forSuccess: 0.95)
        let hard = AbilityScale.difficulty(theta: 1200, forSuccess: 0.55)
        #expect(easy < hard)
        #expect(easy < 1200)
    }

    @Test("The diagnostic and the session share one curve")
    func oneImplementation() {
        // Two implementations of this logistic would let the placement aim at one level
        // while the session aims at another, with neither component looking wrong.
        for theta in stride(from: 800.0, through: 1800, by: 200) {
            #expect(DiagnosticEngine.probability(theta: theta, difficulty: 1200)
                    == AbilityScale.probability(theta: theta, difficulty: 1200))
            #expect(DiagnosticEngine.information(theta: theta, difficulty: 1200)
                    == AbilityScale.information(theta: theta, difficulty: 1200))
        }
    }
}

@Suite("EloRater")
struct EloRaterTests {
    private let rater = EloRater()

    @Test("Correct raises the learner and lowers the item; wrong does the reverse")
    func oppositeDirections() {
        let win = rater.update(theta: 1200, thetaSE: 150, itemRating: 1200, itemN: 5, score: 1)
        #expect(win.learnerTheta > 1200)
        #expect(win.itemRating < 1200)

        let loss = rater.update(theta: 1200, thetaSE: 150, itemRating: 1200, itemN: 5, score: 0)
        #expect(loss.learnerTheta < 1200)
        #expect(loss.itemRating > 1200)
    }

    @Test("An upset moves both ratings more than an expected result")
    func upsetsMoveMore() {
        // Beating a much harder item is informative; beating a much easier one is not.
        let upset = rater.update(theta: 1200, thetaSE: 150, itemRating: 1700, itemN: 5, score: 1)
        let expected = rater.update(theta: 1200, thetaSE: 150, itemRating: 700, itemN: 5, score: 1)

        #expect(upset.learnerTheta - 1200 > expected.learnerTheta - 1200)
        #expect(abs(upset.itemRating - 1700) > abs(expected.itemRating - 700))
    }

    @Test("Item K decays, so a settled rating stops being knocked around")
    func itemKDecays() {
        let fresh = rater.update(theta: 1200, thetaSE: 150, itemRating: 1200, itemN: 0, score: 1)
        let settled = rater.update(theta: 1200, thetaSE: 150, itemRating: 1200, itemN: 200, score: 1)

        #expect(abs(fresh.itemRating - 1200) > abs(settled.itemRating - 1200))
        // But never to zero — an item that stopped moving could never be re-calibrated.
        #expect(abs(settled.itemRating - 1200) > 0)
    }

    @Test("Learner SE only ever shrinks")
    func standardErrorShrinks() {
        var theta = 1200.0, se = 400.0
        for index in 0..<30 {
            let outcome = rater.update(theta: theta, thetaSE: se, itemRating: 1200,
                                       itemN: index, score: index.isMultiple(of: 2) ? 1 : 0)
            #expect(outcome.learnerSE <= se)
            theta = outcome.learnerTheta
            se = outcome.learnerSE
        }
        #expect(se < 400)
    }

    @Test("The θ step shrinks as the estimate tightens")
    func stepDampens() {
        let wide = rater.update(theta: 1200, thetaSE: 400, itemRating: 1200, itemN: 5, score: 1)
        let tight = rater.update(theta: 1200, thetaSE: 60, itemRating: 1200, itemN: 5, score: 1)
        #expect(wide.learnerTheta - 1200 > tight.learnerTheta - 1200)
    }

    @Test("No single attempt can throw the estimate")
    func stepIsBounded() {
        let rater = EloRater(maxThetaStep: 120)
        let outcome = rater.update(theta: 1200, thetaSE: 400, itemRating: 2000, itemN: 0, score: 1)
        #expect(outcome.learnerTheta - 1200 <= 120.000_001)
    }

    @Test("A long correct run converges instead of running away")
    func converges() {
        var theta = 1200.0, se = 300.0
        for index in 0..<200 {
            let outcome = rater.update(theta: theta, thetaSE: se, itemRating: 1900,
                                       itemN: index, score: 1)
            theta = outcome.learnerTheta
            se = outcome.learnerSE
        }
        #expect(theta <= 2000)
        #expect(theta.isFinite)
    }

    @Test("Partial credit lands between right and wrong")
    func partialCredit() {
        let full = rater.update(theta: 1200, thetaSE: 150, itemRating: 1200, itemN: 5, score: 1)
        let half = rater.update(theta: 1200, thetaSE: 150, itemRating: 1200, itemN: 5, score: 0.5)
        let none = rater.update(theta: 1200, thetaSE: 150, itemRating: 1200, itemN: 5, score: 0)

        #expect(none.learnerTheta < half.learnerTheta)
        #expect(half.learnerTheta < full.learnerTheta)
        // Exactly even odds against an equal item means a half score moves nothing.
        #expect(abs(half.learnerTheta - 1200) < 1e-9)
    }

    @Test("Out-of-range scores are clamped rather than trusted")
    func clampsScore() {
        let over = rater.update(theta: 1200, thetaSE: 150, itemRating: 1200, itemN: 5, score: 3)
        let full = rater.update(theta: 1200, thetaSE: 150, itemRating: 1200, itemN: 5, score: 1)
        #expect(over == full)
    }

    @Test("targetRating aims below the learner, and lower for a higher success target")
    func targeting() {
        let rater = EloRater()
        let comfortable = rater.targetRating(theta: 1400, targetSuccess: 0.85)
        let stretching = rater.targetRating(theta: 1400, targetSuccess: 0.60)

        #expect(comfortable < 1400)
        #expect(comfortable < stretching)
        #expect(abs(rater.expectedScore(theta: 1400, itemRating: comfortable) - 0.85) < 1e-9)
    }

    @Test("A surprising result is flagged as one")
    func surprise() {
        // 1200 against a 1900 item: winning is a genuine upset.
        #expect(rater.update(theta: 1200, thetaSE: 150, itemRating: 1900, itemN: 5,
                             score: 1).wasSurprising)
        #expect(!rater.update(theta: 1200, thetaSE: 150, itemRating: 1200, itemN: 5,
                              score: 1).wasSurprising)
    }
}

@Suite("SessionPolicy")
struct SessionPolicyTests {
    private let policy = SessionPolicy()
    private let now = Date(timeIntervalSince1970: 1_767_225_600)

    // MARK: - FR-SES-06

    @Test("Three correct raises, two wrong lowers")
    func bandThresholds() {
        var streak = SessionPolicy.Streak()
        streak.record(correct: true)
        streak.record(correct: true)
        #expect(policy.bandChange(for: streak) == .hold)
        streak.record(correct: true)
        #expect(policy.bandChange(for: streak) == .raise)

        var falling = SessionPolicy.Streak()
        falling.record(correct: false)
        #expect(policy.bandChange(for: falling) == .hold)
        falling.record(correct: false)
        #expect(policy.bandChange(for: falling) == .lower)
    }

    @Test("A streak is consecutive, not cumulative")
    func streaksAreConsecutive() {
        var streak = SessionPolicy.Streak()
        streak.record(correct: true)
        streak.record(correct: true)
        streak.record(correct: false)      // breaks it
        streak.record(correct: true)
        streak.record(correct: true)

        // Five answers, four correct — but never three in a row, so no raise. A pair of
        // += 1 counters would have raised here.
        #expect(streak.correct == 2)
        #expect(policy.bandChange(for: streak) == .hold)
    }

    @Test("Bands move one step and clamp at both ends")
    func bandMovement() {
        #expect(policy.adjusted(.easy, .raise) == .medium)
        #expect(policy.adjusted(.medium, .lower) == .easy)
        #expect(policy.adjusted(.expert, .raise) == .expert)
        #expect(policy.adjusted(.easy, .lower) == .easy)
        #expect(policy.adjusted(.hard, .hold) == .hard)
    }

    // MARK: - Attention

    @Test("Idle escalates from prompt to auto-pause")
    func idleEscalation() {
        #expect(policy.attention(idleFor: 60) == .active)
        #expect(policy.attention(idleFor: 10 * 60) == .promptStillThere)
        #expect(policy.attention(idleFor: 19 * 60) == .promptStillThere)
        #expect(policy.attention(idleFor: 20 * 60) == .autoPause)
    }

    @Test("A brief switch away still counts as focused")
    func focusGrace() {
        // Looking something up for ten seconds is part of studying. A focus timer that
        // punishes it produces numbers nobody believes.
        #expect(policy.countsAsFocused(unfocusedFor: 10))
        #expect(policy.countsAsFocused(unfocusedFor: 29))
        #expect(!policy.countsAsFocused(unfocusedFor: 30))
    }

    // MARK: - FR-SES-09 and FR-ITM-09

    @Test("A paused session expires at 24 hours, not before")
    func expiry() {
        #expect(!policy.hasExpired(pausedAt: now, now: now.addingTimeInterval(23 * 3600)))
        #expect(policy.hasExpired(pausedAt: now, now: now.addingTimeInterval(24 * 3600)))
    }

    @Test("An item is not repeated within 14 days")
    func noRepeatWindow() {
        #expect(policy.mayShow(lastShownAt: nil, now: now))
        #expect(!policy.mayShow(lastShownAt: now.addingTimeInterval(-13 * 86_400), now: now))
        #expect(policy.mayShow(lastShownAt: now.addingTimeInterval(-14 * 86_400), now: now))
    }

    @Test("A scheduled review is allowed to repeat — that is what review is")
    func reviewBypassesWindow() {
        #expect(policy.mayShow(lastShownAt: now.addingTimeInterval(-3600), now: now,
                               isScheduledReview: true))
    }
}
