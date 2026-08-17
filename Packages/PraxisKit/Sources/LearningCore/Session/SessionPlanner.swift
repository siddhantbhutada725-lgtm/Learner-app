import Foundation

/// Decides what a session contains before it starts (`UF-04`).
///
/// Pure, and fast enough to run on the main thread when the user presses Start — the budget
/// is under 5 ms, which is achievable because every input is already in memory and nothing
/// here talks to a model. What concepts to study is a graph computation the app can do
/// better than a model can (ADR-015); what to *say* about them is the model's job.
public struct SessionPlanner: Sendable {

    public struct Input: Sendable {
        public var skillID: Int64
        public var availableMinutes: Int
        public var graph: ConceptGraph
        public var masteries: [Int64: Mastery]
        /// Concepts with review due. Empty until FSRS lands in M5, which is why the mix
        /// re-normalises rather than leaving a hole where review should be.
        public var dueConcepts: [Int64]
        /// Recently studied, so a session doesn't re-open on what just closed.
        public var recentConcepts: [Int64]
        /// The learner's overall ability, for difficulty targeting.
        public var theta: Double
        public var now: Date

        public init(skillID: Int64, availableMinutes: Int, graph: ConceptGraph,
                    masteries: [Int64: Mastery], dueConcepts: [Int64] = [],
                    recentConcepts: [Int64] = [], theta: Double = 1200, now: Date) {
            self.skillID = skillID; self.availableMinutes = availableMinutes
            self.graph = graph; self.masteries = masteries
            self.dueConcepts = dueConcepts; self.recentConcepts = recentConcepts
            self.theta = theta; self.now = now
        }
    }

    public struct Mix: Sendable, Equatable {
        public var review: Double
        public var practice: Double
        public var fresh: Double

        public init(review: Double = 0.4, practice: Double = 0.4, fresh: Double = 0.2) {
            self.review = review; self.practice = practice; self.fresh = fresh
        }

        /// Re-normalised over the buckets that actually have something in them.
        ///
        /// Without this, a skill with nothing due yet — every skill, before M5 — spends 40%
        /// of every session on an empty review bucket and the user gets a session under half
        /// the length they asked for.
        func normalised(hasReview: Bool, hasPractice: Bool, hasFresh: Bool) -> Mix {
            let total = (hasReview ? review : 0) + (hasPractice ? practice : 0)
                      + (hasFresh ? fresh : 0)
            guard total > 0 else { return Mix(review: 0, practice: 0, fresh: 0) }
            return Mix(review: hasReview ? review / total : 0,
                       practice: hasPractice ? practice / total : 0,
                       fresh: hasFresh ? fresh / total : 0)
        }
    }

    public var mix: Mix
    /// Success rate the difficulty targeting aims at (`docs/17 § W5`).
    public var targetSuccess: Double
    /// Minutes budgeted per item.
    ///
    /// **Calibrated against real sessions, not guessed.** This was 1.5, which is 2.3× what
    /// was actually measured: two real sessions ran 38.5 s and 34.0 s of *focused* time per
    /// item, feedback-reading included, and individual answer latencies were 16–26 s. The
    /// consequence was a 25-minute session planning 14 items and finishing in twelve — and
    /// 14 is below the ≥ 15 that `docs/01 § 5.3` makes an acceptance criterion.
    ///
    /// One minute is still generous against 0.64 measured, and deliberately so: the measured
    /// sessions were all multiple choice, and the mix this has to cover includes free text —
    /// where local grading alone is a minute or two — and coding items. **Raise this when
    /// the generator starts producing those**, or a session full of them will overrun.
    public var minutesPerItem: Double
    /// Below this many concepts, interleaving is pointless (`FR-SES-07`).
    public var interleaveThreshold: Int
    /// Minutes a `learn` plus `example` pair is expected to take.
    ///
    /// **Tracks what the app can currently render, not what it will one day render.** Six
    /// minutes is right for the taught prose the tutor capability will produce; until it
    /// exists both segments show `concept.summary` — one line, read in about ten seconds —
    /// and budgeting six minutes for that made a 25-minute session plan 11 items and finish
    /// in twelve.
    ///
    /// The default is the app's real value rather than the aspirational one, so that
    /// `harness plan` and the session agree without either being told. Two call sites each
    /// naming their own number is how a diagnostic tool starts describing a session nobody
    /// runs. **Raise it to 6 when the tutor capability lands.**
    public var teachingMinutes: Int
    private let analyzer = BottleneckAnalyzer()
    private let rater = EloRater()

    public init(mix: Mix = Mix(), targetSuccess: Double = 0.85,
                minutesPerItem: Double = 1.0, interleaveThreshold: Int = 3,
                teachingMinutes: Int = 2) {
        self.mix = mix
        self.targetSuccess = targetSuccess
        self.minutesPerItem = minutesPerItem
        self.interleaveThreshold = interleaveThreshold
        self.teachingMinutes = teachingMinutes
    }

    public func plan(_ input: Input) -> SessionPlan {
        let selection = selectConcepts(input)

        guard !selection.isEmpty else {
            return SessionPlan(
                kind: .study, skillID: input.skillID,
                plannedMinutes: input.availableMinutes, segments: [], concepts: [],
                rationale: "Nothing to study in this skill right now — every concept is "
                         + "either mastered, marked known, or waiting on a prerequisite "
                         + "you haven't met yet.")
        }

        // Item budget: the clock, minus the fixed cost of a learn segment and the recap.
        let overhead = (selection.contains { $0.purpose == .fresh } ? teachingMinutes : 0) + 2
        let itemMinutes = max(Double(input.availableMinutes - overhead), 0)
        let itemBudget = max(Int(itemMinutes / minutesPerItem), 1)

        let items = buildItems(selection: selection, budget: itemBudget, input: input)
        let segments = buildSegments(items: items, selection: selection, input: input)

        return SessionPlan(
            kind: .study, skillID: input.skillID,
            plannedMinutes: input.availableMinutes,
            segments: segments,
            concepts: selection.map(\.conceptID),
            rationale: rationale(selection: selection, items: items, input: input))
    }

    // MARK: - Concept selection

    struct Choice: Sendable, Equatable {
        var conceptID: Int64
        var purpose: PlannedItem.Purpose
        var name: String
        var mastery: Double
    }

    /// What to study, in priority order.
    ///
    /// Review first because it is time-sensitive and everything else is not; then
    /// bottlenecks, because unblocking downstream work is worth more than any single
    /// concept; then something new, but only if the frontier has room for it.
    func selectConcepts(_ input: Input) -> [Choice] {
        var ordered: [Int64] = []
        var seen: Set<Int64> = []

        func consider(_ id: Int64) {
            guard seen.insert(id).inserted, let concept = input.graph.concepts[id],
                  concept.isSchedulable else { return }
            ordered.append(id)
        }

        for id in input.dueConcepts { consider(id) }

        // Bottlenecks: weak, reachable, and blocking the most downstream work.
        for score in analyzer.rank(graph: input.graph, masteries: input.masteries) {
            consider(score.id)
        }

        // Then the rest of the frontier, shallowest first so a session doesn't open on a
        // leaf concept.
        let depths = input.graph.depths()
        for id in input.graph.frontier(masteries: input.masteries)
            .sorted(by: { (depths[$0] ?? 0, $0) < (depths[$1] ?? 0, $1) }) {
            consider(id)
        }

        // Push what was just studied to the back rather than dropping it — with a
        // three-concept skill, excluding recent work would leave nothing at all.
        let recent = Set(input.recentConcepts)
        let prioritised = ordered.filter { !recent.contains($0) }
                        + ordered.filter { recent.contains($0) }

        // More than six concepts in one sitting is a tour, not a study session.
        let due = Set(input.dueConcepts)
        return prioritised.prefix(6).compactMap { id in
            guard let concept = input.graph.concepts[id] else { return nil }
            return Choice(conceptID: id, purpose: purpose(of: id, due: due, input: input),
                          name: concept.name, mastery: input.masteries[id]?.score ?? 0)
        }
    }

    /// What a concept is *for* in this session.
    ///
    /// Decided from the concept's own evidence, never from which selection pass happened to
    /// reach it first. Deriving it from loop order meant the bottleneck ranking — which
    /// legitimately includes never-touched concepts — claimed everything as practice, so a
    /// brand-new skill produced no `fresh` items and therefore no `learn` segment. The first
    /// session on a new skill is precisely when teaching matters most.
    ///
    /// "Fresh" is *no measured evidence*, not *a low score*. A concept measured as weak has
    /// been met and needs practice; one whose estimate was only inferred through the
    /// prerequisite DAG has never been seen, and still needs teaching.
    private func purpose(of id: Int64, due: Set<Int64>,
                         input: Input) -> PlannedItem.Purpose {
        if due.contains(id) { return .review }
        return (input.masteries[id]?.evidenceCount ?? 0) > 0 ? .practice : .fresh
    }

    // MARK: - Items

    private func buildItems(selection: [Choice], budget: Int, input: Input) -> [PlannedItem] {
        let hasReview = selection.contains { $0.purpose == .review }
        let hasPractice = selection.contains { $0.purpose == .practice }
        let hasFresh = selection.contains { $0.purpose == .fresh }
        let mix = mix.normalised(hasReview: hasReview, hasPractice: hasPractice,
                                 hasFresh: hasFresh)

        var counts: [PlannedItem.Purpose: Int] = [
            .review: Int((Double(budget) * mix.review).rounded()),
            .practice: Int((Double(budget) * mix.practice).rounded()),
            .fresh: Int((Double(budget) * mix.fresh).rounded()),
        ]
        // Rounding can lose or gain an item; give the difference to practice, which is the
        // bucket that degrades most gracefully.
        let assigned = counts.values.reduce(0, +)
        if assigned != budget, hasPractice {
            counts[.practice, default: 0] += budget - assigned
        }

        var items: [PlannedItem] = []
        for purpose in [PlannedItem.Purpose.review, .practice, .fresh] {
            let concepts = selection.filter { $0.purpose == purpose }
            guard !concepts.isEmpty, let count = counts[purpose], count > 0 else { continue }

            for index in 0..<count {
                let choice = concepts[index % concepts.count]
                // A fresh concept starts below the learner's overall level: the θ estimate
                // is about the skill, and someone strong overall is still a beginner at a
                // concept they have never seen.
                let anchor = purpose == .fresh ? min(input.theta, 1200) : input.theta
                let target = rater.targetRating(theta: anchor, targetSuccess: targetSuccess)
                items.append(PlannedItem(
                    conceptID: choice.conceptID,
                    band: band(forRating: target),
                    targetRating: target,
                    purpose: purpose))
            }
        }

        let arranged = Interleaver().arrange(items,
            minGapSameConcept: selection.count >= interleaveThreshold ? 2 : 0)
        return arranged.enumerated().map { index, item in
            var item = item
            item.position = index
            return item
        }
    }

    private func band(forRating rating: Double) -> DifficultyBand {
        // Nearest seed, so the band and the numeric target never disagree about the item.
        DifficultyBand.allCases.min {
            abs($0.eloSeed - rating) < abs($1.eloSeed - rating)
        } ?? .medium
    }

    // MARK: - Segments

    private func buildSegments(items: [PlannedItem], selection: [Choice],
                               input: Input) -> [PlannedSegment] {
        var segments: [PlannedSegment] = []

        func append(_ kind: SegmentKind, conceptID: Int64? = nil, minutes: Int,
                    items: [PlannedItem] = []) {
            segments.append(PlannedSegment(kind: kind, sortOrder: segments.count,
                                           conceptID: conceptID, estimatedMinutes: minutes,
                                           items: items))
        }

        // A fresh concept gets taught before it is tested. Only the first — a session that
        // introduces three new things teaches none of them properly.
        if let fresh = selection.first(where: { $0.purpose == .fresh }) {
            // Two thirds to the explanation, a third to the worked example — and the
            // estimates match the budget `overhead` reserved, so the segment minutes and the
            // item count cannot describe two different sessions.
            let learnMinutes = max(teachingMinutes * 2 / 3, 1)
            append(.learn, conceptID: fresh.conceptID, minutes: learnMinutes)
            append(.example, conceptID: fresh.conceptID,
                   minutes: max(teachingMinutes - learnMinutes, 1))
        }

        // Practice carries the interleaved body; quiz closes with the last few, ungraded
        // by hints, so the session ends on retrieval rather than on instruction.
        let quizCount = min(max(items.count / 4, 1), 5)
        let practiceItems = Array(items.dropLast(items.count > quizCount ? quizCount : 0))
        let quizItems = Array(items.suffix(items.count > quizCount ? quizCount : 0))

        if !practiceItems.isEmpty {
            append(.practice, minutes: Int(Double(practiceItems.count) * minutesPerItem),
                   items: practiceItems)
        }
        if !quizItems.isEmpty {
            append(.quiz, minutes: Int(Double(quizItems.count) * minutesPerItem),
                   items: quizItems)
        }
        // `FR-SES-08`: every session ends with a recap. Not optional, and not conditional
        // on the session having gone well.
        append(.recap, minutes: 2)
        return segments
    }

    // MARK: - Rationale

    private func rationale(selection: [Choice], items: [PlannedItem], input: Input) -> String {
        var parts: [String] = []

        let reviewing = selection.filter { $0.purpose == .review }
        let practising = selection.filter { $0.purpose == .practice }
        let fresh = selection.filter { $0.purpose == .fresh }

        if !reviewing.isEmpty {
            parts.append("\(reviewing.count) concept\(reviewing.count == 1 ? "" : "s") due for review")
        }
        if let first = practising.first {
            let downstream = input.graph.downstream(of: first.conceptID).count
            parts.append(downstream > 0
                ? "“\(first.name)”, which \(downstream) later concept\(downstream == 1 ? "" : "s") depend\(downstream == 1 ? "s" : "") on"
                : "“\(first.name)”, your weakest available concept")
        }
        if let first = fresh.first {
            parts.append("and “\(first.name)” as something new")
        }

        let head = parts.isEmpty ? "Practice across what's available" : parts.joined(separator: ", ")
        return "\(head). \(items.count) item\(items.count == 1 ? "" : "s"), "
             + "aimed at about \(Int(targetSuccess * 100))% success — "
             + "hard enough to be worth doing, easy enough to keep going."
    }
}

/// Spreads same-concept items apart within a segment (`FR-SES-07`).
///
/// Blocked practice — all the arrays questions, then all the sorting questions — feels
/// easier and produces measurably worse retention. Interleaving is one of the few
/// interventions in this whole app with a large, replicated effect, which is why it is a
/// scheduling rule rather than a preference.
public struct Interleaver: Sendable {

    public init() {}

    /// Greedy round-robin: at each step take the eligible item whose concept was seen
    /// longest ago, preferring whichever concept has the most left to place.
    ///
    /// Deterministic — no shuffling — so the same plan always produces the same order and a
    /// crash mid-session resumes into the sequence it left.
    public func arrange(_ items: [PlannedItem], minGapSameConcept: Int = 2) -> [PlannedItem] {
        guard minGapSameConcept > 0, items.count > 1 else { return items }

        var remaining: [Int64: [PlannedItem]] = Dictionary(grouping: items, by: \.conceptID)
        var lastPlacedAt: [Int64: Int] = [:]
        var result: [PlannedItem] = []
        result.reserveCapacity(items.count)

        while !remaining.isEmpty {
            let position = result.count
            let candidates = remaining.keys.sorted()

            // Prefer a concept that satisfies the gap; among those, the one with the most
            // items left, so no concept is stranded at the end where it cannot be spaced.
            let eligible = candidates.filter { conceptID in
                guard let last = lastPlacedAt[conceptID] else { return true }
                return position - last > minGapSameConcept
            }
            let pool = eligible.isEmpty ? candidates : eligible

            guard let pick = pool.max(by: {
                (remaining[$0]?.count ?? 0, lastPlacedAt[$1] ?? .min)
                    < (remaining[$1]?.count ?? 0, lastPlacedAt[$0] ?? .min)
            }) else { break }

            result.append(remaining[pick]!.removeFirst())
            lastPlacedAt[pick] = position
            if remaining[pick]?.isEmpty == true { remaining.removeValue(forKey: pick) }
        }
        return result
    }
}
