import Foundation
import LearningCore
import Persistence
import AIKit
import Execution
import FeatureSession
import FeatureToday
import OSLog

/// Runs the core loop (`UF-04`).
///
/// The orchestration lives here because the loop crosses persistence, the item pool, the AI
/// layer, and two feature targets that must not import each other. Each screen receives a
/// finished, pure model.
///
/// The ordering rule that matters: **the attempt is durable before the UI advances.** Elo,
/// mastery, and the checkpoint follow it. A crash between them costs a recomputable
/// projection; a crash before it would cost the user's answer.
@MainActor
@Observable
public final class SessionStore {
    private let sessions: SessionRepository
    private let items: ItemRepository
    private let knowledge: KnowledgeRepository
    private let cards: CardRepository
    private let mistakes: MistakeRepository
    private let ai: AIStore
    private let clock: any Clock
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "session")

    private let planner = SessionPlanner()
    private let rater = EloRater()
    private let policy = SessionPolicy()
    private let reviews = ReviewQueue()

    public private(set) var screen: SessionScreenModel?
    public private(set) var today: TodayScreenModel?
    public private(set) var lastError: String?

    /// The plan the store most recently built, for Today or for a running session.
    ///
    /// Exposed because the screen model deliberately does not carry it — the view renders
    /// segments and counts, not purposes — and "what did the planner actually decide" is
    /// otherwise unobservable from outside. That made the review integration tests recompute
    /// the plan themselves to check it, which meant they passed with `dueConcepts` unwired:
    /// they were testing `SessionPlanner`, not the wiring, which is precisely the failure
    /// this codebase has now shipped three times.
    public private(set) var lastPlan: SessionPlan?

    /// Live state. Deliberately not in the screen model: the view renders, it does not
    /// remember.
    private struct Live {
        var sessionID: Int64
        var skillID: Int64
        var skillName: String
        var plan: SessionPlan
        /// Cached so concept names resolve synchronously while building a screen model.
        var graph: ConceptGraph
        var segmentIndex: Int
        var itemIndex: Int
        var current: ItemRepository.Loaded?
        var currentPlanned: PlannedItem?
        var shownAt: Date
        var startedAt: Date
        /// Study time actually spent, accumulated in bounded steps (`FR-SES-05`).
        ///
        /// Not `now - startedAt`: a session left open while the user makes coffee would
        /// report the coffee as focus. Each gap is only credited if `SessionPolicy` still
        /// calls it active, so walking away costs the gap rather than banking it.
        var focusedSeconds: TimeInterval
        var lastActivityAt: Date
        var hintsUsed: Int
        var lastAttemptID: Int64?
        /// The learner's own words on the current item, kept so a dispute re-grades what
        /// they actually wrote.
        var lastAnswerText: String?
        var theta: Double
        var thetaSE: Double
        var thetaAtStart: Double
        var streak: SessionPolicy.Streak
        /// Steps up or down from what planning chose, driven by the in-session streak
        /// (`FR-SES-06`). Not a `DifficultyBand`: the adjustment is relative to a target
        /// that is itself moving as θ updates.
        var bandOffset: Int
        var seenItemIDs: Set<Int64>
        var masteryBefore: [Int64: Double]
        var itemsDone: Int
        var wasResumed: Bool
    }
    private var live: Live?

    /// Called when a session completes, with the concepts it covered and the skill's name.
    ///
    /// A callback rather than a direct dependency because card generation belongs to the
    /// review side, and `SessionStore` reaching into it would tie the two loops together for
    /// one edge. The composition root wires it — and `AppShellTests` asserts it fires, because
    /// a generator with no caller is the exact bug this milestone already shipped twice.
    public var onSessionCompleted: (@MainActor ([Int64], String) async -> Void)?

    /// Called after a batch of items is stored, with the skill they belong to. Wired by the
    /// composition root to queue background verification (`docs/08 § 7`).
    public var onItemsGenerated: (@MainActor (Int64) async -> Void)?

    /// Called after a wrong answer is durable, with everything needed to interpret it later
    /// (`FR-MIS-01`). Wired by the composition root to queue background classification.
    ///
    /// A callback rather than a direct dependency, for the same reason as the two above: the
    /// mistake ledger is not part of the session loop, and `SessionStore` reaching into it
    /// would put a six-second model call one `await` away from the answer path.
    public var onWrongAnswer: (@MainActor (_ attemptID: Int64, _ itemID: Int64,
                                           _ conceptID: Int64?, _ skillID: Int64) async -> Void)?

    /// The background pool warm-up for whatever Today is currently offering. Cancelled and
    /// replaced when Today reloads, so switching skills doesn't leave batches generating for
    /// a plan nobody is going to run.
    private var topUpTask: Task<Void, Never>?

    /// Card generation for the session that just ended. Cancelled on exit so a batch does
    /// not keep running for a recap nobody is looking at.
    private var cardTask: Task<Void, Never>?

    /// What the recap was built from, so approving a card can rebuild it without recomputing
    /// the whole session summary.
    private var recapContext: (recap: SessionScreenModel.Recap, state: Live)?

    public init(sessions: SessionRepository, items: ItemRepository,
                knowledge: KnowledgeRepository, cards: CardRepository,
                mistakes: MistakeRepository, ai: AIStore, clock: any Clock) {
        self.sessions = sessions
        self.items = items
        self.knowledge = knowledge
        self.cards = cards
        self.mistakes = mistakes
        self.ai = ai
        self.clock = clock
    }

    /// Concepts with review due, for `SessionPlanner.Input.dueConcepts`.
    ///
    /// **This is the M5 integration point, and it was always here** — `dueConcepts` has been
    /// a parameter since M4 and has been empty every single time. Filling it is what turns
    /// the app from a session runner into something that schedules retention.
    ///
    /// Deliberately routed through `ReviewQueue` rather than reading `due_at` directly: the
    /// daily cap and the leech routing are the difference between "what FSRS says is due" and
    /// "what a person should actually be asked today", and a session that ignored them would
    /// re-introduce the backlog problem one layer up.
    private func dueConcepts(skillID: Int64) async -> [Int64] {
        await reviewDay(skillID: skillID).concepts
    }

    /// How long a session Today offers.
    ///
    /// **This is where a learner trait first changes what the app does.** The default is 25
    /// minutes; if `comfortable_session_length` has been observed and is confident enough to
    /// act on, that is what gets offered instead — the length this person actually finishes,
    /// rather than the length the app assumed.
    ///
    /// Bounded to 10–60 regardless. A trait is a measurement, and a measurement with an
    /// arithmetic bug behind it should not be able to offer a four-minute or a four-hour
    /// session; the clamp is what keeps a wrong belief embarrassing rather than harmful.
    private func offeredMinutes(default fallback: Int = 25) async -> Int {
        let policy = LearnerModelPolicy()
        guard let traits = try? await mistakes.traits(),
              let trait = traits.first(where: { $0.key == "comfortable_session_length" }),
              trait.use == .schedule,
              policy.decayed(trait, now: clock.now) >= policy.injectionThreshold,
              case .int(let minutes) = trait.value else { return fallback }
        return min(max(Int(minutes), 10), 60)
    }

    /// Today's review queue, reduced to what the planner and Today each need from it.
    private func reviewDay(skillID: Int64?) async -> (concepts: [Int64], due: Int,
                                                      deferred: Int) {
        guard let entries = try? await cards.scheduleEntries(skillID: skillID) else {
            return ([], 0, 0)
        }
        let day = reviews.today(entries, now: clock.now)
        var seen: Set<Int64> = []
        return (day.cards.compactMap(\.conceptID).filter { seen.insert($0).inserted },
                day.cards.count, day.deferred.count)
    }

    // MARK: - S01

    /// Builds Today. Cheap enough to call on every appearance.
    public func loadToday(skills: [Skill]) async {
        let dateLabel = clock.now.formatted(.dateTime.weekday(.wide).day().month(.wide))
        let week = await weekSummary()

        // Anything left open past its window is closed before the UI can offer to resume it.
        _ = try? await sessions.expireStaleSessions()

        if let running = (try? await sessions.resumable()) ?? nil {
            let session = running.session
            let total = max(running.segments.count, 1)
            today = TodayScreenModel(
                dateLabel: dateLabel,
                state: .resumable(.init(
                    sessionID: session.id,
                    skillName: skills.first { $0.id == session.skillID }?.name ?? "your skill",
                    itemsDone: session.itemsAttempted,
                    itemsTotal: max(session.itemsAttempted, total),
                    startedAgo: session.startedAt.date
                        .formatted(.relative(presentation: .named)),
                    expiresIn: (session.pausedAt ?? session.startedAt).date
                        .addingTimeInterval(policy.resumeWindowSeconds)
                        .formatted(.relative(presentation: .named)))),
                week: week)
            return
        }

        guard let skill = skills.first(where: { $0.status == .active }) else {
            today = TodayScreenModel(dateLabel: dateLabel, state: .firstRun, week: week)
            return
        }

        do {
            let (graph, masteries) = try await knowledge.graph(forSkill: skill.id)
            let recent = try await sessions.recentConcepts(
                skillID: skill.id, since: clock.now.addingTimeInterval(-2 * 86_400))

            let review = await reviewDay(skillID: skill.id)
            let plan = planner.plan(.init(
                skillID: skill.id, availableMinutes: await offeredMinutes(),
                graph: graph, masteries: masteries,
                dueConcepts: review.concepts,
                recentConcepts: recent, theta: Self.overallTheta(masteries), now: clock.now))

            lastPlan = plan
            today = TodayScreenModel.ready(plan: plan, skillName: skill.name,
                                           dateLabel: dateLabel, week: week,
                                           suggestions: Self.reviewSuggestions(
                                               review,
                                               secondsPerCard: try? await cards
                                                   .medianReviewSeconds()),
                                           banner: nil)

            // Start writing the questions now, while the user is still reading Today. On a
            // local model a batch is minutes, and those are minutes they would otherwise
            // spend watching a spinner after pressing Start.
            topUpInBackground(plan: plan, graph: graph, skillID: skill.id,
                              skillName: skill.name)
        } catch {
            logger.error("today failed: \(String(describing: error))")
            today = TodayScreenModel(dateLabel: dateLabel, state: .allDone(nextDue: nil),
                                     week: week)
            lastError = String(describing: error)
        }
    }

    /// The review card on Today, or nothing at all when nothing is due.
    ///
    /// Deliberately silent on an empty queue rather than showing "0 due": a dashboard that
    /// reports zeroes trains people to stop reading it, and this row is the one place the
    /// app gets to say something true and actionable.
    static func reviewSuggestions(_ review: (concepts: [Int64], due: Int, deferred: Int),
                                  secondsPerCard: Double?) -> [TodayScreenModel.Suggestion] {
        guard review.due > 0 else { return [] }
        let detail = review.deferred > 0
            // The backlog is stated with the reassurance attached, exactly as on S07.
            ? "\(review.due + review.deferred) due — \(review.due) today, the rest spread "
              + "forward. Nothing is lost."
            : "\(review.due) card\(review.due == 1 ? "" : "s") ready."
        return [.init(title: "Review",
                      detail: detail + Self.durationSuffix(review.due, secondsPerCard),
                      actionLabel: "Start review", kind: .review)]
    }

    /// " · ~14 min", from the learner's own median review time.
    ///
    /// Omitted entirely rather than guessed when there is no history: an estimate built from
    /// a made-up constant is the sort of number that quietly trains people to ignore every
    /// other number on the screen.
    static func durationSuffix(_ count: Int, _ secondsPerCard: Double?) -> String {
        guard let secondsPerCard, count > 0 else { return "" }
        let minutes = Int((Double(count) * secondsPerCard / 60).rounded())
        return minutes < 1 ? " · under a minute" : " · ~\(minutes) min"
    }

    private func weekSummary() async -> TodayScreenModel.Week {
        // Real rollups arrive with Analytics in M8. Until then this reports the truth it
        // can cheaply compute rather than inventing a number.
        TodayScreenModel.Week(sessionsDone: 0, sessionsTarget: 5, focusedMinutes: 0,
                              targetMinutes: 300, dailyMinutes: Array(repeating: 0, count: 7))
    }

    // MARK: - Starting and resuming

    public func start(skillID: Int64, minutes: Int, skillName: String) async {
        screen = SessionScreenModel(skillName: skillName,
                                    progress: .init(itemsDone: 0, itemsTotal: 0, elapsed: 0,
                                                    plannedMinutes: minutes),
                                    stage: .preparing(note: ""))
        do {
            let (graph, masteries) = try await knowledge.graph(forSkill: skillID)
            let recent = try await sessions.recentConcepts(
                skillID: skillID, since: clock.now.addingTimeInterval(-2 * 86_400))
            let theta = Self.overallTheta(masteries)

            let plan = planner.plan(.init(
                skillID: skillID, availableMinutes: minutes, graph: graph,
                masteries: masteries, dueConcepts: await dueConcepts(skillID: skillID),
                recentConcepts: recent, theta: theta, now: clock.now))
            lastPlan = plan

            guard !plan.isEmpty else {
                screen = SessionScreenModel(
                    skillName: skillName,
                    progress: .init(itemsDone: 0, itemsTotal: 0, elapsed: 0,
                                    plannedMinutes: minutes),
                    stage: .unavailable(reason: plan.rationale))
                return
            }

            // The pool is filled before the loop starts, because an empty pool is not a state
            // the session can recover from — `select` returns nil, every slot is skipped,
            // and the user gets a recap for a session that never asked them anything. That
            // is exactly what the app did before this call existed.
            await fillPool(for: plan, graph: graph, skillID: skillID, skillName: skillName,
                           minutes: minutes)

            let running = try await sessions.begin(plan)
            live = Live(sessionID: running.session.id, skillID: skillID, skillName: skillName,
                        plan: plan, graph: graph, segmentIndex: 0, itemIndex: 0, current: nil,
                        currentPlanned: nil, shownAt: clock.now, startedAt: clock.now,
                        focusedSeconds: 0, lastActivityAt: clock.now,
                        hintsUsed: 0, lastAttemptID: nil, lastAnswerText: nil, theta: theta,
                        thetaSE: Self.overallSE(masteries), thetaAtStart: theta,
                        streak: .init(), bandOffset: 0, seenItemIDs: [],
                        masteryBefore: masteries.mapValues(\.score), itemsDone: 0,
                        wasResumed: false)

            await resolveStage()
        } catch {
            logger.error("session start failed: \(String(describing: error))")
            screen = SessionScreenModel(
                skillName: skillName,
                progress: .init(itemsDone: 0, itemsTotal: 0, elapsed: 0,
                                plannedMinutes: minutes),
                stage: .unavailable(reason: String(describing: error)))
        }
    }

    /// Picks a session back up from its checkpoint (`FR-SES-04`).
    ///
    /// The plan is rebuilt rather than stored: it is a pure function of the graph and the
    /// masteries, and rebuilding it means a resumed session reflects any progress made
    /// since — including from the very attempts this session already recorded.
    public func resume(sessionID: Int64, skillName: String) async {
        do {
            let running = try await sessions.resume(sessionID: sessionID)
            guard let skillID = running.session.skillID else { return }

            let (graph, masteries) = try await knowledge.graph(forSkill: skillID)
            let theta = Self.overallTheta(masteries)
            // Recent work is excluded on resume for the same reason it is on start: without
            // it a session picked back up can re-open on exactly the concept it just closed.
            let recent = try await sessions.recentConcepts(
                skillID: skillID, since: clock.now.addingTimeInterval(-2 * 86_400))
            let plan = planner.plan(.init(
                skillID: skillID, availableMinutes: running.session.plannedMinutes,
                graph: graph, masteries: masteries,
                dueConcepts: await dueConcepts(skillID: skillID),
                recentConcepts: recent, theta: theta, now: clock.now))
            lastPlan = plan

            let attempts = try await sessions.attempts(sessionID: sessionID)
            live = Live(sessionID: sessionID, skillID: skillID, skillName: skillName,
                        plan: plan, graph: graph, segmentIndex: running.resumeIndex, itemIndex: 0,
                        current: nil, currentPlanned: nil, shownAt: clock.now,
                        startedAt: running.session.startedAt.date,
                        // Focus carries over; the gap while the session was away does not.
                        focusedSeconds: Double(running.session.focusSeconds),
                        lastActivityAt: clock.now,
                        hintsUsed: 0, lastAttemptID: nil, lastAnswerText: nil, theta: theta,
                        thetaSE: Self.overallSE(masteries), thetaAtStart: theta,
                        streak: .init(), bandOffset: 0,
                        seenItemIDs: Set(attempts.map(\.itemID)),
                        masteryBefore: masteries.mapValues(\.score),
                        itemsDone: running.session.itemsAttempted, wasResumed: true)

            await resolveStage()
        } catch {
            logger.error("resume failed: \(String(describing: error))")
            lastError = String(describing: error)
            screen = nil
        }
    }

    // MARK: - The item pool

    /// Generates whatever the plan needs and the pool doesn't have (`UF-04`, `FR-ITM-10`).
    ///
    /// Synchronous with the session start rather than fire-and-forget, and that is a real
    /// cost: a batch takes roughly two minutes on a local 8B model, so a cold pool can keep
    /// the user waiting several of them. The alternative is worse — starting a session that
    /// silently has no questions in it. `topUpInBackground` exists so that in practice this
    /// call finds the work already done.
    ///
    /// Failures are logged and swallowed on purpose. One concept whose batch didn't parse
    /// should cost that concept's questions, not the session.
    private func fillPool(for plan: SessionPlan, graph: ConceptGraph, skillID: Int64,
                          skillName: String, minutes: Int) async {
        let needed = Dictionary(plan.segments.flatMap(\.items).map { ($0.conceptID, 1) },
                                uniquingKeysWith: +)
        guard !needed.isEmpty else { return }

        // Always a full batch, never just the shortfall. Measured: a top-up for a concept
        // that already had seven items returned six duplicates and one new question, so
        // asking for exactly what is missing reliably comes back short.
        var short: [(concept: Concept, target: Double)] = []
        for (conceptID, count) in needed.sorted(by: { $0.key < $1.key }) {
            guard let concept = graph.concepts[conceptID] else { continue }
            let available = (try? await items.availableCount(conceptID: conceptID,
                                                             skillID: skillID)) ?? 0
            guard available < count else { continue }
            let target = plan.segments.flatMap(\.items)
                .first { $0.conceptID == conceptID }?.targetRating ?? 1200
            short.append((concept, target))
        }
        guard !short.isEmpty else { return }

        let generator = SessionItemGenerator(dispatcher: ai.dispatcher, prompts: ai.prompts)
        for (index, need) in short.enumerated() {
            screen = SessionScreenModel(
                skillName: skillName,
                progress: .init(itemsDone: 0, itemsTotal: 0, elapsed: 0,
                                plannedMinutes: minutes),
                stage: .preparing(note: short.count == 1
                    ? "Writing questions on \(need.concept.name)…\nThis takes a couple of "
                      + "minutes the first time — they're saved for next time."
                    : "Writing questions on \(need.concept.name)… (\(index + 1) of "
                      + "\(short.count))\nThis takes a couple of minutes the first time — "
                      + "they're saved for next time."))

            await generate(need.concept, targetRating: need.target, skillID: skillID,
                           skillName: skillName, generator: generator)
        }
    }

    /// One batch for one concept, stored. Separated so both the blocking and the background
    /// path generate identically.
    ///
    /// The `avoid` list is passed and is **not** sufficient: measured against `qwen3:8b`, a
    /// top-up given the twelve existing stems returned six near-duplicates of them anyway.
    /// What actually protects the learner is `ItemRepository.insert`'s stem-key check, which
    /// dropped all six. Keep both — the list costs nothing and helps on a better model.
    private func generate(_ concept: Concept, targetRating: Double, skillID: Int64,
                          skillName: String, generator: SessionItemGenerator) async {
        do {
            let avoid = (try? await items.existingPrompts(conceptID: concept.id)) ?? []
            // What they have actually got wrong on this concept, for the prompt's THEY GET
            // WRONG block — which had no source and rendered "(nothing recorded yet)" on
            // every batch since M4.
            let wrong = (try? await mistakes.recentSummaries(conceptID: concept.id)) ?? []
            // `FR-LMD-05`. Chosen and budgeted by the policy, filtered to the beliefs that
            // are about *teaching* — a scheduling fact does not belong in a generator's
            // context however well evidenced it is.
            let traits = LearnerModelPolicy().forInjection(
                (try? await mistakes.traits()) ?? [], now: clock.now)

            let result = try await generator.generate(
                skillID: skillID, skillName: skillName, concept: concept,
                targetRating: targetRating,
                // The nonce is what makes a top-up produce new questions rather than being
                // deduplicated against the previous batch for the same concept and band.
                nonce: avoid.count,
                avoidPrompts: avoid,
                recentMistakes: wrong,
                learnerTraits: traits,
                context: ai.context())
            let inserted = try await items.insert(result.drafts)
            logger.info("""
                generated \(inserted.count) item(s) for “\(concept.name)” \
                via \(result.modelID), \(result.rejected.count) rejected
                """)
            if !inserted.isEmpty { await onItemsGenerated?(skillID) }
        } catch {
            logger.error("""
                item generation failed for “\(concept.name)”: \(String(describing: error))
                """)
            lastError = Self.describe(error)
        }
    }

    /// Warms the pool for the plan Today is offering, without blocking anything.
    ///
    /// This is what should normally do the work: the user reads Today, decides, and presses
    /// Start — and by then the questions exist. `fillPool` then finds nothing to do.
    private func topUpInBackground(plan: SessionPlan, graph: ConceptGraph, skillID: Int64,
                                   skillName: String) {
        guard !plan.isEmpty else { return }
        topUpTask?.cancel()
        topUpTask = Task { [weak self] in
            guard let self else { return }
            let needed = Dictionary(plan.segments.flatMap(\.items).map { ($0.conceptID, 1) },
                                    uniquingKeysWith: +)
            let generator = SessionItemGenerator(dispatcher: ai.dispatcher,
                                                 prompts: ai.prompts)
            for (conceptID, count) in needed.sorted(by: { $0.key < $1.key }) {
                if Task.isCancelled { return }
                guard let concept = graph.concepts[conceptID] else { continue }
                let available = (try? await items.availableCount(conceptID: conceptID,
                                                                 skillID: skillID)) ?? 0
                guard available < count else { continue }
                let target = plan.segments.flatMap(\.items)
                    .first { $0.conceptID == conceptID }?.targetRating ?? 1200
                await generate(concept, targetRating: target, skillID: skillID,
                               skillName: skillName, generator: generator)
            }
        }
    }

    // MARK: - The loop

    private func resolveStage() async {
        guard var state = live else { return }
        guard state.segmentIndex < state.plan.segments.count else {
            await finish(); return
        }

        let segment = state.plan.segments[state.segmentIndex]
        try? await sessions.setSegmentState(.active, sessionID: state.sessionID,
                                            sortOrder: segment.sortOrder)

        switch segment.kind {
        case .recap:
            await finish()
            return

        case .learn, .example:
            let concept = segment.conceptID.flatMap { state.graph.concepts[$0] }
            screen = SessionScreenModel(
                skillName: state.skillName, progress: progress(state),
                stage: .learn(.init(
                    conceptName: concept?.name ?? "This concept",
                    // Real teaching prose arrives with the tutor capability; the summary is
                    // what exists now, and claiming more would be a lie in the UI.
                    body: concept?.summary
                        ?? "Have a look at this concept, then carry on when you're ready.")),
                wasResumed: state.wasResumed)
            live = state
            return

        case .practice, .quiz, .code, .flashcard:
            guard state.itemIndex < segment.items.count else {
                state.segmentIndex += 1
                state.itemIndex = 0
                live = state
                try? await sessions.setSegmentState(.done, sessionID: state.sessionID,
                                                    sortOrder: segment.sortOrder)
                await resolveStage()
                return
            }

            // FR-SES-06 applied. Planning chose a target from the θ we had *before* the
            // session; by now θ has moved and the streak has said something about whether
            // the aim was right. Re-deriving the target here is what makes the adaptation
            // real — computing a band from the streak and then asking the pool for the
            // planned one would leave difficulty fixed for the whole session.
            var planned = segment.items[state.itemIndex]
            planned.targetRating = rater.targetRating(theta: state.theta)
                + Double(state.bandOffset) * Self.bandStep
            planned.band = Self.band(forRating: planned.targetRating)

            guard let loaded = try? await items.select(for: planned, skillID: state.skillID,
                                                       excluding: state.seenItemIDs) else {
                // A thin pool is a real, common state — not an error. Skip the slot and
                // carry on rather than stalling the session on it.
                state.itemIndex += 1
                live = state
                await resolveStage()
                return
            }

            state.current = loaded
            state.currentPlanned = planned
            state.shownAt = clock.now
            state.hintsUsed = 0
            state.seenItemIDs.insert(loaded.id)
            live = state

            if loaded.item.kind.requiresTests {
                screen = SessionScreenModel(
                    skillName: state.skillName, progress: progress(state),
                    stage: .code(codeSegment(for: loaded)),
                    wasResumed: state.wasResumed)
                await checkpoint()
                return
            }

            let concept = state.graph.concepts[planned.conceptID]
            screen = SessionScreenModel(
                skillName: state.skillName, progress: progress(state),
                stage: .question(.init(
                    itemID: loaded.id,
                    conceptName: concept?.name ?? "",
                    prompt: loaded.item.prompt,
                    kind: loaded.item.kind,
                    options: loaded.options.map { .init(id: $0.sortOrder, body: $0.body) },
                    hintsUsed: 0,
                    verificationBadge: loaded.item.verification.badge)),
                wasResumed: state.wasResumed)

            await checkpoint()
        }
    }

    // MARK: - S02c

    private func codeSegment(for loaded: ItemRepository.Loaded,
                             runState: CodeSegmentModel.RunState = .idle,
                             rows: [CodeSegmentModel.TestRow]? = nil,
                             stdout: String = "", stderr: String = "",
                             layers: [String] = []) -> CodeSegmentModel {
        // `isAvailable`, not merely "the name resolves". Swift resolves and cannot run
        // confined, so offering a Run button for it would hand the learner a sandbox error
        // to interpret as their own bug.
        let available = Runtime.named(loaded.item.language)?.isAvailable == true
            && CodeRunner.isSupported
        return CodeSegmentModel(
            prompt: loaded.item.prompt,
            language: loaded.item.language ?? "text",
            starterCode: loaded.item.starterCode ?? "",
            tests: rows ?? CodeSegmentModel.rows(from: loaded.tests),
            hints: CodeSegmentModel.hints(loaded.item.explanation.map { [$0] } ?? [],
                                          revealed: live?.hintsUsed ?? 0),
            runState: available ? runState : .unavailable(
                "Code can't be run here — \(loaded.item.language ?? "this language") isn't "
                + "one this app executes, or the sandbox is unavailable."),
            stdout: stdout, stderr: stderr, appliedLayers: layers,
            verificationBadge: loaded.item.verification.badge)
    }

    /// ⌘R. Runs against the visible cases only — this is the learner's own explicit action,
    /// not a graded submission.
    public func runCode(_ source: String) async {
        guard let state = live, let loaded = state.current else { return }
        screen = SessionScreenModel(
            skillName: state.skillName, progress: progress(state),
            stage: .code(codeSegment(for: loaded, runState: .running)),
            wasResumed: state.wasResumed)

        let visible = loaded.tests.filter { !$0.isHidden }
        let outcome = await ItemVerifier().grade(submission: source,
                                                 language: loaded.item.language,
                                                 tests: visible)
        screen = SessionScreenModel(
            skillName: state.skillName, progress: progress(state),
            stage: .code(codeSegment(
                for: loaded,
                runState: .finished(passed: outcome.results.filter(\.passed).count,
                                    total: visible.count),
                rows: Self.rows(loaded.tests, outcome.results))),
            wasResumed: state.wasResumed)
    }

    /// ⌘⏎. Runs every case, hidden ones included, and records the attempt.
    public func submitCode(_ source: String) async {
        guard let state = live, let loaded = state.current else { return }
        let outcome = await ItemVerifier().grade(submission: source,
                                                 language: loaded.item.language,
                                                 tests: loaded.tests)
        // Routed through the same path as any other answer, so Elo, mastery, durability,
        // and the session tally all behave identically for code.
        await recordGrade(score: outcome.score,
                          isCorrect: outcome.score >= 0.999,
                          method: .testRun, text: source, grade: nil)
    }

    /// Merges run results back onto the rows, keeping hidden cases opaque.
    private static func rows(_ tests: [ItemTest],
                             _ results: [ItemVerifier.CaseResult])
        -> [CodeSegmentModel.TestRow] {
        let byIndex = Dictionary(results.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        return CodeSegmentModel.rows(from: tests).map { row in
            guard let result = byIndex[row.id] else { return row }
            return CodeSegmentModel.TestRow(
                id: row.id, input: row.input, expected: row.expected, isHidden: row.isHidden,
                state: row.isHidden
                    ? .hiddenResult(passed: result.passed)
                    : (result.passed ? .passed
                                     : .failed(actual: result.actual,
                                               message: result.failureMessage)))
        }
    }

    /// Grades an answer, updates both ratings, and records it — durably, before the UI moves.
    public func answer(option: Int?, text: String?) async {
        guard var state = live, let loaded = state.current else { return }
        let now = clock.now
        let latency = Int(now.timeIntervalSince(state.shownAt) * 1000)

        var score: Double
        var isCorrect: Bool
        var method: GradingMethod
        var grade: FreeTextGrader.Grade?

        state.lastAnswerText = text
        live = state

        var chosenRationale: String?

        if loaded.item.kind.isMultipleChoice {
            // Objective grading is local and instant. No model, no latency, no cost.
            let chosen = loaded.options.first { $0.sortOrder == option }
            isCorrect = chosen?.isCorrect ?? false
            score = isCorrect ? 1 : 0
            method = .exact
            // Only on a wrong pick. The rationale is written as *why someone picks this*,
            // and S02 renders it as the trap they fell into — which is teaching after a
            // wrong answer and a non-sequitur after a right one.
            chosenRationale = isCorrect ? nil : chosen?.rationale
        } else {
            method = .rubricAI
            do {
                grade = try await FreeTextGrader(dispatcher: ai.dispatcher, prompts: ai.prompts)
                    .grade(question: loaded.item.prompt,
                           referenceAnswer: loaded.item.answer, rubric: [],
                           answer: text ?? "", context: RoutingContext())
                score = grade!.score
                isCorrect = grade!.isCorrect
            } catch {
                logger.error("grading failed: \(String(describing: error))")
                // Ungraded, not wrong. The attempt is still recorded — losing the answer
                // because a model was unreachable would be the worse failure.
                let attempt = Attempt(uuid: UUID(), itemID: loaded.id,
                                      startedAt: Timestamp(state.shownAt),
                                      submittedAt: Timestamp(now), latencyMS: latency,
                                      responseText: text, hintsUsed: state.hintsUsed)
                state.lastAttemptID = try? await sessions.record(attempt,
                                                                 sessionID: state.sessionID)
                live = state
                screen = SessionScreenModel(
                    skillName: state.skillName, progress: progress(state),
                    stage: .feedback(.init(isCorrect: false, score: nil,
                                           explanation: "This couldn't be graded: "
                                           + Self.describe(error))),
                    wasResumed: state.wasResumed)
                return
            }
        }

        // `now` is the moment they submitted, not the moment grading finished. Passing it
        // through matters: rubric grading takes a minute or two on a local model, and
        // recomputing the timestamp inside `recordGrade` would record that as time the
        // learner spent thinking. The same field is FSRS's `review.duration_ms` in M5.
        await recordGrade(score: score, isCorrect: isCorrect, method: method,
                          text: text, grade: grade, submittedAt: now,
                          chosenRationale: chosenRationale)
    }

    /// The one path every graded answer takes, whatever produced the score.
    ///
    /// MCQ, rubric, and test-run submissions all land here so that durability ordering, Elo,
    /// mastery gating, and the streak behave identically for all three. A second copy of
    /// this for code would be a second place for the ordering to drift.
    private func recordGrade(score: Double, isCorrect: Bool, method: GradingMethod,
                             text: String?, grade: FreeTextGrader.Grade?,
                             submittedAt: Date? = nil,
                             chosenRationale: String? = nil) async {
        guard var state = live, let loaded = state.current else { return }
        let now = submittedAt ?? clock.now
        let latency = Int(now.timeIntervalSince(state.shownAt) * 1000)
        creditFocus(&state, at: now)

        // Hint discounting is applied once, by `Attempt.effectiveScore`.
        let attempt = Attempt(
            uuid: UUID(), itemID: loaded.id, startedAt: Timestamp(state.shownAt),
            submittedAt: Timestamp(now), latencyMS: latency, responseText: text,
            isCorrect: isCorrect, score: score, gradingMethod: method,
            graderModel: grade?.modelID, feedback: grade?.feedback,
            hintsUsed: state.hintsUsed, thetaBefore: state.theta)

        let effective = attempt.effectiveScore ?? score
        let outcome = rater.update(theta: state.theta, thetaSE: state.thetaSE,
                                   itemRating: loaded.item.eloRating,
                                   itemN: loaded.item.eloN, score: effective)

        var recorded = attempt
        recorded.thetaAfter = outcome.learnerTheta

        // Durable, and first. Everything after this is a recomputable projection.
        state.lastAttemptID = try? await sessions.record(recorded, sessionID: state.sessionID)

        try? await items.updateRating(itemID: loaded.id, rating: outcome.itemRating,
                                      attempts: loaded.item.eloN + 1)
        // FR-ITM-05: an unverified item may be practised but must not move mastery.
        if loaded.item.contributesToMastery {
            let masteriesNow = (try? await knowledge.masteries(forSkill: state.skillID)) ?? [:]
            for conceptID in loaded.conceptIDs {
                let existing = masteriesNow[conceptID] ?? .unknown
                var updated = existing
                updated.theta = outcome.learnerTheta
                updated.thetaSE = outcome.learnerSE
                updated.evidenceCount = existing.evidenceCount + 1
                // A measured attempt replaces an inferred estimate. It is no longer a guess.
                updated.isPropagated = false
                try? await knowledge.setMastery(updated, conceptID: conceptID)
            }
            state.theta = outcome.learnerTheta
            state.thetaSE = outcome.learnerSE
        }

        // After the attempt is durable, never before, and never awaited on the way to the
        // screen: the classifier is a background job (`FR-MIS-01`).
        if !isCorrect, let attemptID = state.lastAttemptID {
            await onWrongAnswer?(attemptID, loaded.id, loaded.conceptIDs.first, state.skillID)
        }

        state.streak.record(correct: isCorrect)
        switch policy.bandChange(for: state.streak) {
        case .raise: state.bandOffset = min(state.bandOffset + 1, 2); state.streak.reset()
        case .lower: state.bandOffset = max(state.bandOffset - 1, -2); state.streak.reset()
        case .hold:  break
        }
        state.itemsDone += 1
        live = state

        screen = SessionScreenModel(
            skillName: state.skillName, progress: progress(state),
            stage: .feedback(.init(
                isCorrect: isCorrect, score: score,
                correctAnswer: loaded.options.first(where: \.isCorrect)?.body
                    ?? loaded.item.answer,
                explanation: loaded.item.explanation ?? grade?.feedback,
                chosenRationale: chosenRationale,
                rubric: (grade?.criteria ?? []).map {
                    .init(name: $0.name, met: $0.met, note: $0.note)
                },
                thetaDelta: outcome.learnerTheta - (attempt.thetaBefore ?? outcome.learnerTheta),
                modelID: grade?.modelID,
                // Only asked when the learner's answer is the one thing that could promote
                // this item. A verified item needs no vote, and asking on every card would
                // train people to click past it.
                verification: loaded.item.contributesToMastery ? nil : .init())),
            wasResumed: state.wasResumed)

        await checkpoint()
    }

    public func advance() async {
        guard var state = live else { return }
        // Reading an explanation or a learn segment is study; the wait before clicking is
        // only study if they were actually there for it.
        creditFocus(&state, at: clock.now)
        let segment = state.plan.segments[min(state.segmentIndex, state.plan.segments.count - 1)]

        if segment.kind.usesItems {
            state.itemIndex += 1
        } else {
            try? await sessions.setSegmentState(.done, sessionID: state.sessionID,
                                                sortOrder: segment.sortOrder)
            state.segmentIndex += 1
            state.itemIndex = 0
        }
        state.current = nil
        live = state
        await resolveStage()
    }

    public func takeHint() async {
        guard var state = live, case .question(let question)? = screen?.stage else { return }
        state.hintsUsed += 1
        live = state
        screen = SessionScreenModel(
            skillName: state.skillName, progress: progress(state),
            stage: .question(.init(
                itemID: question.itemID, conceptName: question.conceptName,
                prompt: question.prompt, kind: question.kind, options: question.options,
                hintsUsed: state.hintsUsed,
                verificationBadge: question.verificationBadge)),
            wasResumed: state.wasResumed)
    }

    /// `docs/08 § 7`. The learner's verdict on the item itself — the highest authority in
    /// the verification ladder, and permanent.
    ///
    /// Distinct from `dispute()`, which contests the *grade* of one answer. This is about
    /// whether the question is sound at all, and it is what lets an item start counting
    /// toward mastery on a setup with no cloud model, where `verify_item` defers forever.
    ///
    /// Confirming does **not** retroactively re-score the attempt that prompted it. The
    /// attempt is already durable and θ was already declined for it, and rewriting history
    /// on a later judgement would make the learner model depend on when the user happened to
    /// click. The promotion applies from the next attempt onward.
    public func confirmItem(isSound: Bool) async {
        guard let state = live, let loaded = state.current else { return }
        do {
            try await items.setVerification(
                isSound ? .userConfirmed : .rejected, itemID: loaded.id,
                notes: isSound ? "confirmed by the learner in session"
                               : "rejected by the learner in session")
            // A rejected item must not come back. `select` already excludes `rejected`, so
            // this is the whole of it.
            logger.info("item \(loaded.id) marked \(isSound ? "user_confirmed" : "rejected")")
        } catch {
            lastError = Self.describe(error)
            return
        }

        // Redraw without the prompt, so it cannot be answered twice.
        if case .feedback(let feedback)? = screen?.stage {
            screen = SessionScreenModel(
                skillName: state.skillName, progress: progress(state),
                stage: .feedback(.init(
                    isCorrect: feedback.isCorrect, score: feedback.score,
                    correctAnswer: feedback.correctAnswer, explanation: feedback.explanation,
                    chosenRationale: feedback.chosenRationale, rubric: feedback.rubric,
                    thetaDelta: feedback.thetaDelta, modelID: feedback.modelID,
                    verification: nil)),
                wasResumed: state.wasResumed)
        }
    }

    /// `FR-ITM-08`. Re-grades at a higher tier and replaces the feedback in place.
    public func dispute() async {
        guard let state = live, let loaded = state.current,
              let attemptID = state.lastAttemptID else { return }
        do {
            // The learner's actual words. Passing an empty string here — as this did — asks
            // a better model to re-grade nothing, which can only ever confirm the mark it
            // was disputed for.
            let grade = try await FreeTextGrader(dispatcher: ai.dispatcher, prompts: ai.prompts)
                .grade(question: loaded.item.prompt, referenceAnswer: loaded.item.answer,
                       rubric: [], answer: state.lastAnswerText ?? "",
                       context: ai.context(), escalate: true)

            try await sessions.grade(attemptID: attemptID, score: grade.score,
                                     isCorrect: grade.isCorrect, method: .rubricAI,
                                     model: grade.modelID, feedback: grade.feedback,
                                     wasDisputed: true, sessionID: state.sessionID)
            screen = SessionScreenModel(
                skillName: state.skillName, progress: progress(state),
                stage: .feedback(.init(isCorrect: grade.isCorrect, score: grade.score,
                                       explanation: grade.feedback,
                                       rubric: grade.criteria.map {
                                           .init(name: $0.name, met: $0.met, note: $0.note)
                                       },
                                       modelID: grade.modelID)),
                wasResumed: state.wasResumed)
        } catch {
            lastError = Self.describe(error)
        }
    }

    // MARK: - Finishing

    private func finish() async {
        guard var state = live else { return }
        // The last stretch — reading the final explanation — is only credited by a
        // checkpoint, and `close` does not write focus. Without this the session's focus
        // time is whatever it was at the second-to-last answer.
        creditFocus(&state, at: clock.now)
        live = state
        await checkpoint()

        let running = try? await sessions.running(id: state.sessionID)
        let session = running?.session

        let masteries = (try? await knowledge.masteries(forSkill: state.skillID)) ?? [:]

        // Only concepts the session actually reached. `plan.concepts` is what was
        // *intended*, and a thin pool routinely means several of those are skipped — so
        // keying off `itemsDone > 0` reported every planned concept the moment a single
        // item was answered, including ones the learner never saw. A recap that lists work
        // you did not do is worse than one that lists nothing.
        let reached = (try? await items.conceptIDs(attemptedIn: state.sessionID)) ?? []
        let moved = state.plan.concepts.compactMap { id -> SessionScreenModel.Recap.ConceptDelta? in
            guard let name = state.graph.concepts[id]?.name else { return nil }
            let before = state.masteryBefore[id] ?? 0
            let after = masteries[id]?.score ?? before
            guard reached.contains(id) || abs(after - before) > 0.01 else { return nil }
            return .init(conceptID: id, name: name, before: before, after: after)
        }

        let recap = SessionScreenModel.Recap(
            focusedMinutes: Int((session?.focusSeconds ?? 0) / 60),
            itemsAttempted: session?.itemsAttempted ?? state.itemsDone,
            itemsCorrect: session?.itemsCorrect ?? 0,
            thetaBefore: state.thetaAtStart,
            thetaAfter: state.theta,
            moved: moved,
            mistakeWorthRemembering: nil,   // the mistake ledger arrives in M6
            nextAction: moved.contains(where: \.isStillWeak)
                ? "Come back to \(moved.first { $0.isStillWeak }!.name) — it's still the weak point."
                : "Nothing scheduled yet. Today will have something for you tomorrow.")

        screen = SessionScreenModel(skillName: state.skillName, progress: progress(state),
                                    stage: .recap(recap), wasResumed: state.wasResumed)

        try? await sessions.close(sessionID: state.sessionID, state: .completed,
                                  recap: recap.bandLabel)

        // Cards are written from what was just studied, while it is freshest — and land
        // unapproved, so nothing enters the schedule without the user seeing it first.
        // Only concepts that were actually reached: a plan lists what was intended, and
        // making cards for a concept the session skipped would schedule review of material
        // the learner has never met.
        let touched = Array(reached)
        guard !touched.isEmpty, let onSessionCompleted else { return }

        // **Not awaited before showing the recap.** Generation is a couple of minutes on a
        // local model, and blocking the recap on it would leave the user staring at a
        // spinner after they had finished working. The recap renders now, says cards are
        // being written, and fills them in when they arrive.
        showRecap(recap, state: state, cards: [], isGenerating: true)
        cardTask?.cancel()
        cardTask = Task { [weak self] in
            await onSessionCompleted(touched, state.skillName)
            guard let self, !Task.isCancelled else { return }
            await self.loadPendingCards(recap: recap, state: state)
        }
    }

    /// Puts whatever is awaiting approval into the recap that is already on screen.
    private func loadPendingCards(recap: SessionScreenModel.Recap, state: Live) async {
        let pending = (try? await cards.pendingApproval(limit: 12)) ?? []
        // Only cards for concepts this session actually covered — the queue may hold older
        // ones from a previous session, and dropping those into this recap would ask the
        // user to judge material they have not just seen.
        let touched = Set(state.plan.segments.flatMap(\.items).map(\.conceptID))
        showRecap(recap, state: state,
                  cards: pending.filter { $0.conceptID.map(touched.contains) ?? false }
                      .map { .init(id: $0.id, front: $0.front, back: $0.back) },
                  isGenerating: false)
    }

    private func showRecap(_ recap: SessionScreenModel.Recap, state: Live,
                           cards list: [SessionScreenModel.Recap.PendingCard],
                           isGenerating: Bool) {
        screen = SessionScreenModel(
            skillName: state.skillName, progress: progress(state),
            stage: .recap(.init(
                focusedMinutes: recap.focusedMinutes, itemsAttempted: recap.itemsAttempted,
                itemsCorrect: recap.itemsCorrect, thetaBefore: recap.thetaBefore,
                thetaAfter: recap.thetaAfter, moved: recap.moved,
                mistakeWorthRemembering: recap.mistakeWorthRemembering,
                nextAction: recap.nextAction, cards: list,
                isGeneratingCards: isGenerating)),
            wasResumed: state.wasResumed)
        recapContext = (recap, state)
    }

    /// Awaits the background card generation kicked off by the last finished session.
    ///
    /// Internal, for tests only. The app deliberately never waits on this — a recap that
    /// blocks for two minutes of local inference after the user has finished working is the
    /// exact thing making it fire-and-forget was for.
    func awaitCardGeneration() async {
        await cardTask?.value
    }

    /// `FR-SRS-06`. Approving from the recap is what lets a card into the schedule.
    public func approveCard(_ cardID: Int64, keep: Bool) async {
        if keep {
            try? await cards.approve(cardIDs: [cardID])
        } else {
            try? await cards.delete(cardID: cardID)
        }
        guard let (recap, state) = recapContext else { return }
        await loadPendingCards(recap: recap, state: state)
    }

    /// Leaving mid-session pauses rather than discards.
    public func exit() async {
        topUpTask?.cancel()
        cardTask?.cancel()
        recapContext = nil
        guard var state = live else { screen = nil; return }
        if screen?.isFinished != true {
            creditFocus(&state, at: clock.now)
            live = state
            await checkpoint()
            try? await sessions.pause(sessionID: state.sessionID)
        }
        live = nil
        screen = nil
    }

    // MARK: - Support

    private func checkpoint() async {
        guard let state = live else { return }
        let elapsed = Int(clock.now.timeIntervalSince(state.startedAt))
        try? await sessions.checkpoint(
            .init(segmentIndex: state.segmentIndex, itemID: state.current?.id,
                  elapsedSeconds: elapsed, focusSeconds: Int(state.focusedSeconds),
                  at: Timestamp(clock.now)),
            sessionID: state.sessionID)
    }

    /// Credits the time since the last thing the user did, if it still counts as studying
    /// (`FR-SES-05`).
    ///
    /// This is the whole of focus accounting, and it is deliberately coarse: the app cannot
    /// see the window's focus state from here, so it infers presence from activity. A gap
    /// past the idle threshold is dropped rather than clamped — the user was not there, and
    /// crediting a capped version of an absence is still crediting an absence.
    private func creditFocus(_ state: inout Live, at now: Date) {
        let gap = now.timeIntervalSince(state.lastActivityAt)
        if gap > 0, policy.attention(idleFor: gap) == .active {
            state.focusedSeconds += gap
        }
        state.lastActivityAt = now
    }

    private func progress(_ state: Live) -> SessionScreenModel.Progress {
        .init(itemsDone: state.itemsDone, itemsTotal: state.plan.itemCount,
              elapsed: clock.now.timeIntervalSince(state.startedAt),
              plannedMinutes: state.plan.plannedMinutes)
    }

    /// Elo points per step of in-session adjustment. Roughly one difficulty band.
    static let bandStep = 150.0

    static func band(forRating rating: Double) -> DifficultyBand {
        DifficultyBand.allCases.min {
            abs($0.eloSeed - rating) < abs($1.eloSeed - rating)
        } ?? .medium
    }

    static func overallTheta(_ masteries: [Int64: Mastery]) -> Double {
        let measured = masteries.values.filter { $0.evidenceCount > 0 }
        guard !measured.isEmpty else { return 1200 }
        return measured.reduce(0) { $0 + $1.theta } / Double(measured.count)
    }

    static func overallSE(_ masteries: [Int64: Mastery]) -> Double {
        let measured = masteries.values.filter { $0.evidenceCount > 0 }
        guard !measured.isEmpty else { return 400 }
        return max(measured.reduce(0) { $0 + $1.thetaSE } / Double(measured.count), 60)
    }

    private static func describe(_ error: any Error) -> String {
        if let error = error as? RoutingFailure { return error.userMessage }
        return String(describing: error)
    }
}
