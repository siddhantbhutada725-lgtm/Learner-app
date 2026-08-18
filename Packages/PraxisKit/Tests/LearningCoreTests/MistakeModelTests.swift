import Testing
import Foundation
@testable import LearningCore

/// M6's domain layer: trends, clustering, remediation, and the learner model.
///
/// The assertions concentrate on the places where being wrong costs the learner something
/// real — a trend narrated from three data points, two unrelated errors merged into one
/// "pattern", a conceptual gap drilled instead of re-taught, or a belief about the learner
/// that no evidence can dislodge.
@Suite("Mistakes and the learner model")
struct MistakeModelTests {

    private let now = Date(timeIntervalSince1970: 1_767_225_600)

    private func at(_ daysAgo: Double) -> Date {
        now.addingTimeInterval(-daysAgo * 86_400)
    }

    // MARK: - Trend (FR-MIS-05, FR-MIS-06)

    /// The guard is the feature: three occurrences can be arranged into any story.
    @Test("No trend is reported below five occurrences")
    func sampleGuard() {
        let detector = TrendDetector()
        for count in 0..<5 {
            let dates = (0..<count).map { at(Double($0) * 2) }
            let result = detector.detect(occurrences: dates, now: now)
            #expect(result.trend == .unknown, "\(count) occurrences produced a trend")
            #expect(result.sampleSize == count)
        }
    }

    @Test("The sample size is reported alongside the verdict, always")
    func sampleSizeIsAlwaysReported() {
        let dates = (0..<9).map { at(Double($0) * 3) }
        let result = TrendDetector().detect(occurrences: dates, now: now)
        #expect(result.sampleSize == 9)
        #expect(result.trend != .unknown)
    }

    @Test("A pattern that has slowed down reads as improving")
    func improving() {
        // Six in the older half, one in the recent half.
        let dates = [at(28), at(26), at(24), at(22), at(20), at(18), at(5)]
        let result = TrendDetector().detect(occurrences: dates, now: now)
        #expect(result.trend == .improving, "rates \(result.earlierRate) → \(result.recentRate)")
    }

    @Test("A pattern that has sped up reads as worsening")
    func worsening() {
        let dates = [at(28), at(26), at(12), at(9), at(6), at(4), at(2)]
        let result = TrendDetector().detect(occurrences: dates, now: now)
        #expect(result.trend == .worsening, "rates \(result.earlierRate) → \(result.recentRate)")
    }

    /// Without a dead band a pattern flips verdict on every new mistake, which reads as
    /// instability in the learner rather than in the measure.
    @Test("A steady rate reads as flat, not as movement")
    func flat() {
        let dates = [at(27), at(23), at(19), at(11), at(7), at(3)]
        let result = TrendDetector().detect(occurrences: dates, now: now)
        #expect(result.trend == .flat, "rates \(result.earlierRate) → \(result.recentRate)")
    }

    /// A pattern that has only just appeared is not "worsening" — there is nothing to
    /// compare it against, and saying otherwise turns a new problem into a deteriorating one.
    @Test("A pattern with no earlier half is unknown, not worsening")
    func brandNewPatternIsNotWorsening() {
        let dates = (0..<6).map { at(Double($0) * 0.5) }   // all in the last few days
        let result = TrendDetector().detect(occurrences: dates, now: now)
        #expect(result.trend == .unknown)
    }

    @Test("Occurrences outside the window are not counted")
    func windowIsRespected() {
        let dates = (0..<10).map { at(60 + Double($0)) }
        let result = TrendDetector().detect(occurrences: dates, now: now, window: 30 * 86_400)
        #expect(result.sampleSize == 0)
        #expect(result.trend == .unknown)
    }

    // MARK: - Clustering (FR-MIS-04)

    private func point(_ id: Int64, _ category: MistakeCategory, _ vector: [Double],
                       _ summary: String = "m") -> PatternClusterer.Point {
        .init(id: id, category: category, embedding: vector, summary: summary)
    }

    @Test("Similar mistakes in the same category become one pattern")
    func clustersLikeWithLike() {
        let clusters = PatternClusterer().cluster([
            point(1, .procedural, [1, 0, 0], "off by one in the loop bound"),
            point(2, .procedural, [0.98, 0.1, 0], "off by one again"),
            point(3, .procedural, [0.97, 0.05, 0.1], "loop ran one too many"),
        ])
        #expect(clusters.count == 1)
        #expect(clusters[0].occurrences == 3)
        // The earliest member names it: the first statement of a mistake is the clearest.
        #expect(clusters[0].label == "off by one in the loop bound")
    }

    /// The conjunction that makes patterns actionable. "Misread the binary search question"
    /// and "misunderstood binary search" share nearly every word and have opposite fixes.
    @Test("Identical text in different categories never merges")
    func taxonomyAgreementIsRequired() {
        let clusters = PatternClusterer().cluster([
            point(1, .misread, [1, 0, 0], "binary search question"),
            point(2, .conceptual, [1, 0, 0], "binary search question"),
            point(3, .misread, [0.99, 0, 0], "binary search question again"),
        ])
        #expect(clusters.count == 1, "a conceptual gap was merged with a misreading")
        #expect(clusters[0].category == .misread)
        #expect(clusters[0].occurrences == 2)
    }

    @Test("A one-off is not a pattern")
    func singletonsAreNotPatterns() {
        let clusters = PatternClusterer().cluster([
            point(1, .careless, [1, 0, 0]),
            point(2, .careless, [0, 1, 0]),
            point(3, .recall, [0, 0, 1]),
        ])
        #expect(clusters.isEmpty)
    }

    @Test("Patterns come back most frequent first")
    func orderedByFrequency() {
        let clusters = PatternClusterer().cluster([
            point(1, .careless, [1, 0, 0], "a"), point(2, .careless, [0.99, 0, 0], "a2"),
            point(3, .recall, [0, 1, 0], "b"), point(4, .recall, [0, 0.99, 0], "b2"),
            point(5, .recall, [0, 0.98, 0.01], "b3"),
        ])
        #expect(clusters.count == 2)
        #expect(clusters[0].occurrences == 3)
    }

    @Test("A new mistake joins the closest matching pattern, or none")
    func assignment() {
        let clusterer = PatternClusterer()
        let clusters = clusterer.cluster([
            point(1, .procedural, [1, 0, 0], "a"), point(2, .procedural, [0.99, 0, 0], "b"),
        ])
        #expect(clusterer.assign(point(9, .procedural, [0.98, 0.02, 0]), to: clusters) == 0)
        // Same vector, wrong category.
        #expect(clusterer.assign(point(10, .conceptual, [1, 0, 0]), to: clusters) == nil)
        // Right category, unrelated.
        #expect(clusterer.assign(point(11, .procedural, [0, 0, 1]), to: clusters) == nil)
    }

    // MARK: - Remediation

    private func pattern(_ category: MistakeCategory, occurrences: Int,
                         trend: MistakePattern.Trend = .flat) -> MistakePattern {
        .init(id: 1, uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
              label: "p", category: category, occurrences: occurrences,
              firstSeenAt: Timestamp(at(20)), lastSeenAt: Timestamp(now), trend: trend)
    }

    /// The escalation that justifies the whole type: more questions do not close a
    /// conceptual gap.
    @Test("A conceptual pattern is re-taught, a procedural one is drilled")
    func escalation() {
        let policy = RemediationPolicy()
        guard case .reteach = policy.action(for: pattern(.conceptual, occurrences: 5)) else {
            Issue.record("a conceptual gap was not re-taught"); return
        }
        guard case .drill = policy.action(for: pattern(.procedural, occurrences: 5)) else {
            Issue.record("a procedural slip was not drilled"); return
        }
    }

    @Test("Re-teaching needs more evidence than drilling, because it costs more")
    func reteachThresholdIsHigher() {
        let policy = RemediationPolicy()
        guard case .leaveAlone = policy.action(for: pattern(.conceptual, occurrences: 3))
        else { Issue.record("re-taught on three occurrences"); return }
        guard case .drill = policy.action(for: pattern(.procedural, occurrences: 3)) else {
            Issue.record("did not drill on three occurrences"); return
        }
    }

    /// Interrupting a session to fix something the learner is visibly fixing is how an app
    /// teaches you to ignore it.
    @Test("An improving pattern is left alone however frequent")
    func improvingIsLeftAlone() {
        let policy = RemediationPolicy()
        guard case .leaveAlone(let why) =
            policy.action(for: pattern(.conceptual, occurrences: 40, trend: .improving))
        else { Issue.record("acted on an improving pattern"); return }
        #expect(why.contains("improving"))
    }

    @Test("Exactly one pattern is raised, and it is urgency before frequency")
    func onePatternWorthRaising() {
        let policy = RemediationPolicy()
        let chosen = policy.mostWorthAddressing([
            pattern(.procedural, occurrences: 20, trend: .flat),
            pattern(.conceptual, occurrences: 5, trend: .worsening),
            pattern(.careless, occurrences: 30, trend: .improving),
        ])
        #expect(chosen?.trend == .worsening,
                "frequency beat urgency: a flat pattern outranked a worsening one")
    }

    @Test("Nothing worth raising returns nothing rather than the least bad option")
    func nothingToRaise() {
        let policy = RemediationPolicy()
        #expect(policy.mostWorthAddressing([
            pattern(.careless, occurrences: 30, trend: .improving),
            pattern(.procedural, occurrences: 1),
        ]) == nil)
    }

    // MARK: - Learner traits (FR-LMD)

    private func trait(_ key: String, confidence: Double, updatedDaysAgo: Double,
                       source: LearnerTrait.Source = .inferred,
                       pinned: Bool = false, evidence: Int = 3) -> LearnerTrait {
        .init(key: key, value: .string("yes"), confidence: confidence,
              evidenceCount: evidence, source: source, isPinned: pinned,
              firstSeenAt: Timestamp(at(200)), updatedAt: Timestamp(at(updatedDaysAgo)))
    }

    @Test("Confidence halves over the configured half-life")
    func decay() {
        let policy = LearnerModelPolicy(halfLifeDays: 120)
        let decayed = policy.decayed(trait("t", confidence: 0.8, updatedDaysAgo: 120),
                                     now: now)
        #expect(abs(decayed - 0.4) < 1e-9, "got \(decayed)")
    }

    /// Forgetting what someone told you because they did not repeat it is not decay, it is
    /// rudeness.
    @Test("Pinned and user-stated traits never decay")
    func pinnedAndStatedSurvive() {
        let policy = LearnerModelPolicy()
        #expect(policy.decayed(trait("a", confidence: 0.9, updatedDaysAgo: 3_650,
                                     pinned: true), now: now) == 0.9)
        #expect(policy.decayed(trait("b", confidence: 0.9, updatedDaysAgo: 3_650,
                                     source: .userStated), now: now) == 0.9)
    }

    @Test("Agreement raises confidence with diminishing returns, and never reaches certainty")
    func reinforcement() {
        let policy = LearnerModelPolicy()
        var current = trait("t", confidence: 0.3, updatedDaysAgo: 0)
        var last = current.confidence
        for _ in 0..<50 {
            let next = policy.reinforced(current, agrees: true, now: now)
            #expect(next >= last)
            last = next
            current.confidence = next
        }
        #expect(last < 1.0, "a trait reached certainty and stopped being checkable")
        #expect(last > 0.8)
    }

    /// A belief that survives contradicting evidence is a fixture, not a belief.
    @Test("Disagreement costs more than agreement gains")
    func disagreementBitesHarder() {
        let policy = LearnerModelPolicy()
        let start = trait("t", confidence: 0.6, updatedDaysAgo: 0)
        let up = policy.reinforced(start, agrees: true, now: now) - 0.6
        let down = 0.6 - policy.reinforced(start, agrees: false, now: now)
        #expect(down > up, "agreement moved \(up), disagreement moved \(down)")
    }

    @Test("Only confident traits are injected, and only within budget")
    func injection() {
        let policy = LearnerModelPolicy(injectionThreshold: 0.5, injectionBudget: 40)
        let chosen = policy.forInjection([
            trait("prefers_analogies", confidence: 0.9, updatedDaysAgo: 0),
            trait("prefers_worked_examples", confidence: 0.8, updatedDaysAgo: 0),
            trait("concrete_before_abstract", confidence: 0.2, updatedDaysAgo: 0),
        ], now: now)

        #expect(!chosen.contains { $0.key == "concrete_before_abstract" })
        #expect(chosen.first?.key == "prefers_analogies")
        let spent = chosen.reduce(0) { $0 + $1.key.count + $1.value.compactDescription.count + 4 }
        #expect(spent <= 40, "the injection budget was exceeded: \(spent)")
    }

    @Test("A trait that has decayed below the threshold stops being injected")
    func decayRemovesFromInjection() {
        let policy = LearnerModelPolicy(halfLifeDays: 30, injectionThreshold: 0.5)
        let stale = trait("prefers_analogies", confidence: 0.9, updatedDaysAgo: 120)
        #expect(policy.forInjection([stale], now: now).isEmpty)
    }

    /// A belief about *when* to study is not a teaching instruction, however well evidenced.
    /// Putting it in front of a question generator spends context it cannot use and invites
    /// the model to mention someone's schedule in a question about hash tables.
    @Test("A scheduling belief is never injected, however confident")
    func schedulingTraitsAreNotInjected() {
        let policy = LearnerModelPolicy()
        let confident = trait("comfortable_session_length", confidence: 0.95,
                              updatedDaysAgo: 0)
        #expect(confident.use == .schedule)
        #expect(policy.forInjection([confident], now: now).isEmpty)
    }

    /// The label `use` drives is shown to the learner, so a belief may only claim to change
    /// something once something reads it. These two are measured and shown and consumed by
    /// nothing — when that changes, this test is the reminder to move them.
    @Test("A belief with no consumer claims no use")
    func unconsumedTraitsClaimNothing() {
        #expect(trait("peak_hours", confidence: 0.9, updatedDaysAgo: 0).use
                == LearnerTrait.Use.none)
        #expect(trait("accuracy_falls_late_in_a_session", confidence: 0.9, updatedDaysAgo: 0)
            .use == LearnerTrait.Use.none)
        // The one that does have a consumer.
        #expect(trait("comfortable_session_length", confidence: 0.9, updatedDaysAgo: 0).use
                == .schedule)
    }

    /// An unrecognised key reaching every prompt by default is the drift `FR-LMD-05` bounds.
    @Test("A trait nobody has decided a use for does not reach a prompt")
    func unknownTraitsDefaultToNoUse() {
        let policy = LearnerModelPolicy()
        let unknown = trait("something_new", confidence: 0.95, updatedDaysAgo: 0)
        #expect(unknown.use == LearnerTrait.Use.none)
        #expect(policy.forInjection([unknown], now: now).isEmpty)
    }

    /// Without exploration the model cannot be wrong: stop offering analogies because you
    /// decided they are disliked, and no contrary evidence can ever arrive.
    @Test("Exploration happens about a tenth of the time")
    func exploration() {
        let policy = LearnerModelPolicy(explorationRate: 0.1)
        var state: UInt64 = 99
        func roll() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(UInt64(1) << 53)
        }
        let explored = (0..<10_000).filter { _ in policy.shouldExplore(roll: roll()) }.count
        #expect(abs(Double(explored) / 10_000 - 0.1) < 0.02,
                "explored \(explored) times in 10,000")
    }

    /// `FR-LMD-02`. A trait with no evidence should not exist.
    @Test("A trait with no evidence is unsupported unless the learner said it")
    func evidenceRequired() {
        let policy = LearnerModelPolicy()
        #expect(!policy.isSupported(trait("t", confidence: 0.9, updatedDaysAgo: 0,
                                          evidence: 0)))
        #expect(policy.isSupported(trait("t", confidence: 0.9, updatedDaysAgo: 0,
                                         source: .userStated, evidence: 0)))
    }

    // MARK: - Taxonomy

    /// `FR-LMD-06`: never a statement about the person. These describe the answer.
    @Test("Category labels describe the answer, not the answerer")
    func labelsAreAboutTheAnswer() {
        for category in MistakeCategory.allCases {
            let label = category.label.lowercased()
            #expect(!label.hasPrefix("you "), "“\(label)” is about the learner")
            #expect(!label.contains("you are"), "“\(label)” diagnoses the learner")
            #expect(!label.isEmpty)
        }
    }

    @Test("Only conceptual and misread need re-teaching")
    func reteachingCategories() {
        #expect(MistakeCategory.conceptual.needsReteaching)
        #expect(MistakeCategory.misread.needsReteaching)
        for category in [MistakeCategory.procedural, .careless, .recall,
                         .timeManagement, .overconfidence] {
            #expect(!category.needsReteaching, "\(category) wanted re-teaching")
        }
    }
}
