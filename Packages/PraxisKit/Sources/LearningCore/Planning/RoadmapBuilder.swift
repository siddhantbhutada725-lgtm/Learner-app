import Foundation

/// Builds a study order and a day-by-day plan from the graph alone.
///
/// **This is the floor, not the fallback.** `generate_roadmap` degrades to `computeLocally`
/// (`CapabilityRegistry`), which means this runs when there is no network, no local model,
/// and no quota left — and it has to produce a plan good enough to follow. Ordering concepts
/// under prerequisite constraints is a graph problem the app already solves; a model would
/// mostly paraphrase the answer, and occasionally paraphrase it wrongly (ADR-015).
///
/// Pure and synchronous. "What does my plan look like if I only have twenty minutes a day"
/// is a test.
public struct RoadmapBuilder: Sendable {

    public struct Configuration: Sendable, Equatable {
        public var horizonDays: Int
        public var weeklyMinutes: Int
        /// Weekday numbers (`Calendar`'s 1 = Sunday) that get no work at all.
        public var restWeekdays: Set<Int>
        /// Practice minutes per minute of learning. Learning without practice does not stick.
        public var practiceRatio: Double
        /// Insert an assessment milestone after this many concepts.
        public var assessmentEvery: Int
        /// Insert a review node this often, over everything scheduled since the last one.
        public var reviewEveryDays: Int
        /// Concepts already above this mastery are not scheduled — they are done.
        public var masteryCeiling: Double
        /// A concept is never budgeted below this fraction of its estimate, however strong
        /// the existing mastery. Partial knowledge still needs contact time.
        public var minimumTimeFraction: Double

        public init(horizonDays: Int = 30, weeklyMinutes: Int = 300,
                    restWeekdays: Set<Int> = [], practiceRatio: Double = 0.6,
                    assessmentEvery: Int = 5, reviewEveryDays: Int = 7,
                    masteryCeiling: Double = 85, minimumTimeFraction: Double = 0.35) {
            self.horizonDays = max(horizonDays, 1)
            self.weeklyMinutes = max(weeklyMinutes, 0)
            self.restWeekdays = restWeekdays
            self.practiceRatio = max(practiceRatio, 0)
            self.assessmentEvery = max(assessmentEvery, 1)
            self.reviewEveryDays = max(reviewEveryDays, 1)
            self.masteryCeiling = masteryCeiling
            self.minimumTimeFraction = min(max(minimumTimeFraction, 0), 1)
        }
    }

    /// A roadmap and its plan, before either has touched the database.
    public struct Blueprint: Sendable, Equatable {
        public var nodes: [RoadmapNode]
        public var days: [PlanDay]
        public var rationale: String
        /// Nodes that did not fit in the horizon, by `sortOrder`.
        ///
        /// Surfaced rather than silently dropped: a thirty-day plan that quietly omits half
        /// the skill is how someone finishes the plan and discovers they are not finished.
        public var unscheduled: [Int]

        public var scheduledMinutes: Int {
            days.flatMap(\.items).reduce(0) { $0 + $1.estimatedMinutes }
        }
        public var totalMinutes: Int { nodes.reduce(0) { $0 + $1.estimatedMinutes } }
        public var coversWholeSkill: Bool { unscheduled.isEmpty }
    }

    public var configuration: Configuration

    public init(configuration: Configuration = .init()) {
        self.configuration = configuration
    }

    // MARK: - Entry point

    public func build(graph: ConceptGraph, masteries: [Int64: Mastery],
                      startingAt start: Date, calendar: Calendar) -> Blueprint {
        let ordered = order(graph: graph, masteries: masteries)
        let nodes = nodes(for: ordered, graph: graph, masteries: masteries)
        let (days, unscheduled) = schedule(nodes: nodes, startingAt: start, calendar: calendar)

        return Blueprint(nodes: nodes, days: days,
                         rationale: rationale(ordered: ordered, graph: graph, nodes: nodes,
                                              days: days, unscheduled: unscheduled),
                         unscheduled: unscheduled)
    }

    /// Deals an already-decided list of nodes onto the calendar.
    ///
    /// The split matters: a model may propose the *order*, but the calendar arithmetic is
    /// always ours. Models are reasonable at pedagogical sequencing and unreliable at
    /// fitting minutes into days, and a plan whose days do not add up is worse than no plan.
    public func plan(nodes: [RoadmapNode], startingAt start: Date, calendar: Calendar,
                     rationale: String) -> Blueprint {
        // Renumber defensively: `PlanItem.nodeSortOrder` is the only link back to a node,
        // so a caller-supplied list with gaps or repeats would silently mis-link items.
        let renumbered = nodes.enumerated().map { index, node -> RoadmapNode in
            var node = node
            node.sortOrder = index
            return node
        }
        let (days, unscheduled) = schedule(nodes: renumbered, startingAt: start,
                                           calendar: calendar)
        var text = rationale
        if !unscheduled.isEmpty {
            let minutes = renumbered.filter { unscheduled.contains($0.sortOrder) }
                .reduce(0) { $0 + $1.estimatedMinutes }
            text += "\n\n**\(unscheduled.count) item\(unscheduled.count == 1 ? "" : "s") "
                  + "(\(minutes) min) didn't fit** in \(configuration.horizonDays) days at "
                  + "\(configuration.weeklyMinutes) min/week. They stay on the roadmap and "
                  + "roll into the next horizon."
        }
        return Blueprint(nodes: renumbered, days: days, rationale: text,
                         unscheduled: unscheduled)
    }

    // MARK: - Ordering

    /// Concepts in the order they should be studied.
    ///
    /// A greedy topological walk: at each step, take everything whose prerequisites are
    /// already handled and pick the one that opens up the most for the least difficulty.
    /// Ties break on id, so the same graph always yields the same plan — a roadmap that
    /// reshuffled between launches would be impossible to follow or to trust.
    public func order(graph: ConceptGraph, masteries: [Int64: Mastery]) -> [Int64] {
        var remaining = Set(graph.concepts.values
            .filter(\.isSchedulable)
            .filter { (masteries[$0.id]?.score ?? 0) < configuration.masteryCeiling }
            .map(\.id))

        // Everything not in scope counts as satisfied: already mastered, marked known, or
        // deliberately excluded. Otherwise a "known" prerequisite would block its dependents
        // forever.
        var satisfied = Set(graph.concepts.keys).subtracting(remaining)

        let unlockValue = unlockValues(graph: graph, inScope: remaining)
        var result: [Int64] = []
        result.reserveCapacity(remaining.count)

        while !remaining.isEmpty {
            var ready = remaining.filter { id in
                graph.prerequisites(of: id).allSatisfy { satisfied.contains($0) }
            }
            // A cycle survived repair, or a prerequisite sits outside the graph. Fall back
            // to the shallowest remaining concept so the plan still makes progress rather
            // than returning a truncated roadmap with no explanation.
            if ready.isEmpty {
                let depths = graph.depths()
                if let shallowest = remaining.min(by: {
                    (depths[$0] ?? 0, $0) < (depths[$1] ?? 0, $1)
                }) {
                    ready = [shallowest]
                } else {
                    break
                }
            }

            guard let next = ready.max(by: {
                (priority(of: $0, graph: graph, unlockValue: unlockValue), $1)
                    < (priority(of: $1, graph: graph, unlockValue: unlockValue), $0)
            }) else { break }

            result.append(next)
            remaining.remove(next)
            satisfied.insert(next)
        }
        return result
    }

    /// How much each concept opens up, counting only work still in scope and discounting by
    /// distance. Static over the walk, so it is computed once.
    private func unlockValues(graph: ConceptGraph, inScope: Set<Int64>) -> [Int64: Double] {
        var values: [Int64: Double] = [:]
        for id in graph.concepts.keys {
            values[id] = graph.downstream(of: id)
                .filter { inScope.contains($0.id) }
                .reduce(0.0) { $0 + 1 / Double($1.distance) }
        }
        return values
    }

    /// Unlock value per unit of difficulty, with a large boost for concepts the user pinned.
    ///
    /// The difficulty divisor is the ramp: a hub concept still leads, but not when something
    /// materially easier is available, so the plan does not open on its hardest day.
    private func priority(of id: Int64, graph: ConceptGraph,
                          unlockValue: [Int64: Double]) -> Double {
        guard let concept = graph.concepts[id] else { return 0 }
        let focus = concept.userState == .focus ? 3.0 : 1.0
        let difficultyFactor: Double = switch concept.difficulty {
        case .easy: 1.0
        case .medium: 1.2
        case .hard: 1.5
        case .expert: 1.8
        }
        return focus * (1 + (unlockValue[id] ?? 0)) / difficultyFactor
    }

    // MARK: - Nodes

    /// Turns the concept order into learn/practice nodes with assessment milestones.
    private func nodes(for ordered: [Int64], graph: ConceptGraph,
                       masteries: [Int64: Mastery]) -> [RoadmapNode] {
        var nodes: [RoadmapNode] = []
        var sinceAssessment = 0

        func append(_ node: RoadmapNode) {
            var node = node
            node.sortOrder = nodes.count
            nodes.append(node)
        }

        for id in ordered {
            guard let concept = graph.concepts[id] else { continue }

            // Partial knowledge earns a shorter budget, floored so it never reaches zero.
            let progress = (masteries[id]?.score ?? 0) / 100
            let fraction = max(1 - progress, configuration.minimumTimeFraction)
            let learnMinutes = max(Int((Double(concept.estimatedMinutes) * fraction).rounded()), 5)
            let practiceMinutes = max(Int((Double(learnMinutes) * configuration.practiceRatio)
                .rounded()), 5)

            append(RoadmapNode(conceptID: id, title: concept.name, kind: .learn,
                               sortOrder: 0, estimatedMinutes: learnMinutes))
            append(RoadmapNode(conceptID: id, title: "Practice: \(concept.name)",
                               kind: .practice, sortOrder: 0,
                               estimatedMinutes: practiceMinutes))
            sinceAssessment += 1

            if sinceAssessment >= configuration.assessmentEvery {
                append(RoadmapNode(conceptID: nil,
                                   title: "Checkpoint: \(concept.name) and the \(sinceAssessment) before it",
                                   kind: .assessment, sortOrder: 0, estimatedMinutes: 20,
                                   isMilestone: true))
                sinceAssessment = 0
            }
        }

        // A trailing checkpoint, so a plan never ends without measuring anything — unless
        // one just fired.
        if sinceAssessment > 0, !ordered.isEmpty {
            append(RoadmapNode(conceptID: nil, title: "Checkpoint: everything so far",
                               kind: .assessment, sortOrder: 0, estimatedMinutes: 20,
                               isMilestone: true))
        }
        return nodes
    }

    // MARK: - Scheduling

    /// Minutes available on a given weekday, spreading the weekly target over working days.
    func dailyBudget(weekday: Int) -> Int {
        guard !configuration.restWeekdays.contains(weekday) else { return 0 }
        let workingDays = 7 - configuration.restWeekdays.filter { (1...7).contains($0) }.count
        guard workingDays > 0 else { return 0 }
        return Int((Double(configuration.weeklyMinutes) / Double(workingDays)).rounded())
    }

    /// Deals nodes onto calendar days, inserting review sessions as it goes.
    private func schedule(nodes: [RoadmapNode], startingAt start: Date,
                          calendar: Calendar) -> (days: [PlanDay], unscheduled: [Int]) {
        var days: [PlanDay] = []
        var queue = nodes
        var placedConcepts: [Int64] = []
        var conceptsSinceReview: [Int64] = []

        for offset in 0..<configuration.horizonDays {
            guard let date = calendar.date(byAdding: .day, value: offset, to: start) else { break }
            let weekday = calendar.component(.weekday, from: date)
            let budget = dailyBudget(weekday: weekday)
            var day = PlanDay(dateKey: DateKey(date, calendar: calendar))

            guard budget > 0 else {
                day.status = .rest
                days.append(day)
                continue
            }

            var used = 0

            // A review comes first on the days it falls, so it survives a day that runs
            // short — reviewing is the part people skip, and the plan should not help.
            let isReviewDay = offset > 0
                && offset % configuration.reviewEveryDays == 0
                && !conceptsSinceReview.isEmpty
            if isReviewDay {
                let minutes = min(max(budget / 4, 10), budget)
                day.items.append(PlanItem(
                    conceptID: nil, kind: .review, estimatedMinutes: minutes,
                    sortOrder: 0,
                    title: "Review: \(conceptsSinceReview.count) concept\(conceptsSinceReview.count == 1 ? "" : "s") from this week"))
                used += minutes
                conceptsSinceReview.removeAll()
            }

            while let node = queue.first {
                // Place if it fits, or if the day is still empty — otherwise a node longer
                // than a single day's budget could never be scheduled at all and the plan
                // would stall silently.
                let fits = used + node.estimatedMinutes <= budget
                guard fits || day.items.isEmpty else { break }

                day.items.append(PlanItem(
                    nodeSortOrder: node.sortOrder, conceptID: node.conceptID,
                    kind: node.kind.planItemKind, estimatedMinutes: node.estimatedMinutes,
                    sortOrder: day.items.count, title: node.title))
                used += node.estimatedMinutes
                queue.removeFirst()

                if let conceptID = node.conceptID, node.kind == .learn {
                    placedConcepts.append(conceptID)
                    conceptsSinceReview.append(conceptID)
                }
            }

            day.plannedMinutes = used
            days.append(day)
        }

        return (days, queue.map(\.sortOrder))
    }

    // MARK: - Rationale

    /// The plain-English "why this order", required whether or not a model was involved.
    private func rationale(ordered: [Int64], graph: ConceptGraph, nodes: [RoadmapNode],
                           days: [PlanDay], unscheduled: [Int]) -> String {
        guard let firstID = ordered.first, let first = graph.concepts[firstID] else {
            return "Nothing left to schedule — every concept in this skill is either mastered, "
                 + "marked known, or excluded."
        }

        let workingDays = days.filter { !$0.isRest }.count
        let totalHours = Double(nodes.reduce(0) { $0 + $1.estimatedMinutes }) / 60
        let milestones = nodes.filter(\.isMilestone).count

        var lines = [
            "Ordered by prerequisites first: nothing is scheduled before the concepts it "
            + "depends on. Within what's available at each step, the concept that unlocks "
            + "the most comes first, tilted toward easier material so the plan doesn't open "
            + "on its hardest day.",
            "",
            "Starting with **\(first.name)** — \(startReason(firstID, graph: graph)).",
            "",
            "\(ordered.count) concept\(ordered.count == 1 ? "" : "s") · "
            + String(format: "%.1f", totalHours) + "h estimated · "
            + "\(milestones) checkpoint\(milestones == 1 ? "" : "s") · "
            + "\(workingDays) working day\(workingDays == 1 ? "" : "s") in the horizon.",
        ]

        if !unscheduled.isEmpty {
            let minutes = nodes.filter { unscheduled.contains($0.sortOrder) }
                .reduce(0) { $0 + $1.estimatedMinutes }
            lines += [
                "",
                "**\(unscheduled.count) item\(unscheduled.count == 1 ? "" : "s") "
                + "(\(minutes) min) didn't fit** in \(configuration.horizonDays) days at "
                + "\(configuration.weeklyMinutes) min/week. They stay on the roadmap and roll "
                + "into the next horizon — raise the weekly target to pull them in.",
            ]
        }
        return lines.joined(separator: "\n")
    }

    private func startReason(_ id: Int64, graph: ConceptGraph) -> String {
        let downstream = graph.downstream(of: id).count
        if downstream > 0 {
            return "it has no unmet prerequisites and \(downstream) "
                 + "concept\(downstream == 1 ? "" : "s") depend\(downstream == 1 ? "s" : "") on it"
        }
        return "it has no unmet prerequisites"
    }
}
