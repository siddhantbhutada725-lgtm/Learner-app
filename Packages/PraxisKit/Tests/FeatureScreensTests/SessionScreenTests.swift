import Testing
import Foundation
import LearningCore
@testable import FeatureSession
@testable import FeatureToday

@Suite("S02 Session screen")
struct SessionScreenModelTests {

    private func progress(done: Int = 3, total: Int = 12, elapsed: TimeInterval = 300,
                          planned: Int = 25) -> SessionScreenModel.Progress {
        .init(itemsDone: done, itemsTotal: total, elapsed: elapsed, plannedMinutes: planned)
    }

    private func model(_ stage: SessionScreenModel.Stage) -> SessionScreenModel {
        SessionScreenModel(skillName: "DSA", progress: progress(), stage: stage)
    }

    // MARK: - The rail

    @Test("Progress is by item count, not by clock")
    func progressByItems() {
        // A rail driven by time stalls at 80% while the clock runs on, which is a rail
        // that lies about how much is left.
        #expect(abs(progress(done: 3, total: 12).fraction - 0.25) < 1e-9)
        #expect(progress(done: 12, total: 12).fraction == 1)
        #expect(progress(done: 14, total: 12).fraction == 1)   // never past full
        #expect(progress(done: 0, total: 0).fraction == 0)     // no divide by zero
    }

    @Test("Elapsed reads as mm:ss and overrun is flagged without stopping anything")
    func elapsedLabel() {
        #expect(progress(elapsed: 65).elapsedLabel == "01:05")
        #expect(progress(elapsed: 3_600).elapsedLabel == "60:00")
        #expect(!progress(elapsed: 300, planned: 25).isOverrunning)
        // The session doesn't end itself — it says so and lets the user decide.
        #expect(progress(elapsed: 1_600, planned: 25).isOverrunning)
    }

    // MARK: - Learn

    @Test("Adaptation controls are always offered")
    func adaptationsAlwaysPresent() {
        let learn = SessionScreenModel.Learn(conceptName: "BFS", body: "…")
        // Detecting confusion is unreliable; making the fix one keystroke away is not.
        #expect(learn.adaptations.count == 4)
        #expect(learn.adaptations.contains(.explainDifferently))
        #expect(learn.adaptations.contains(.analogy))
    }

    // MARK: - Question

    @Test("Free text and multiple choice are distinguished by kind")
    func questionKind() {
        func question(_ kind: ItemKind) -> SessionScreenModel.Question {
            .init(itemID: 1, conceptName: "BFS", prompt: "q", kind: kind, options: [])
        }
        #expect(!question(.mcq).isFreeText)
        #expect(!question(.multiSelect).isFreeText)
        #expect(question(.shortAnswer).isFreeText)
        #expect(question(.coding).isFreeText)
    }

    @Test("A hint's cost is stated before it is taken")
    func hintCostIsVisible() {
        let fresh = SessionScreenModel.Question(itemID: 1, conceptName: "BFS", prompt: "q",
                                                kind: .mcq, options: [], hintsUsed: 0)
        // A hint with a hidden price is a trap.
        #expect(fresh.canTakeHint)
        #expect(fresh.nextHintCost.contains("60%"))

        let used = SessionScreenModel.Question(itemID: 1, conceptName: "BFS", prompt: "q",
                                               kind: .mcq, options: [], hintsUsed: 2,
                                               hintsAvailable: 2)
        #expect(!used.canTakeHint)
    }

    @Test("An unverified item says so on the question")
    func verificationBadgeSurfaces() {
        let badge = VerificationStatus.unverified.badge
        let question = SessionScreenModel.Question(itemID: 1, conceptName: "BFS", prompt: "q",
                                                   kind: .mcq, options: [],
                                                   verificationBadge: badge)
        #expect(question.verificationBadge?.contains("won't affect your mastery") == true)
    }

    // MARK: - Feedback

    @Test("Awaiting a grade is not the same as being wrong")
    func awaitingGrade() {
        let pending = SessionScreenModel.Feedback(isCorrect: false, score: nil)
        #expect(pending.isAwaitingGrade)
        // And it cannot be disputed before it exists.
        #expect(!pending.canDispute)

        let graded = SessionScreenModel.Feedback(isCorrect: false, score: 0.2,
                                                 modelID: "qwen3:8b")
        #expect(!graded.isAwaitingGrade)
        #expect(graded.canDispute)
    }

    @Test("A locally graded answer offers no dispute, because no model judged it")
    func exactGradeIsNotDisputable() {
        let exact = SessionScreenModel.Feedback(isCorrect: true, score: 1, modelID: nil)
        #expect(!exact.canDispute)
    }

    // MARK: - Recap

    private func recap(attempted: Int, correct: Int,
                       moved: [SessionScreenModel.Recap.ConceptDelta] = [])
        -> SessionScreenModel.Recap {
        .init(focusedMinutes: 24, itemsAttempted: attempted, itemsCorrect: correct,
              thetaBefore: 1198, thetaAfter: 1247, moved: moved,
              mistakeWorthRemembering: nil, nextAction: "…")
    }

    @Test("Accuracy is reported against the target band, not as a bare percentage")
    func bandReporting() {
        #expect(recap(attempted: 14, correct: 11).wasInTargetBand)
        #expect(recap(attempted: 14, correct: 11).bandLabel == "in the target band")

        // Too easy and too hard get different, actionable sentences.
        #expect(recap(attempted: 10, correct: 10).bandLabel.contains("push harder"))
        #expect(recap(attempted: 10, correct: 3).bandLabel.contains("ease off"))
        #expect(recap(attempted: 0, correct: 0).bandLabel == "no items answered")
    }

    @Test("θ change is reported as a delta")
    func thetaDelta() {
        #expect(abs(recap(attempted: 5, correct: 4).thetaDelta - 49) < 1e-9)
    }

    @Test("A concept that barely moved is flagged as still weak")
    func stillWeakIsFlagged() {
        let delta = SessionScreenModel.Recap.ConceptDelta(
            conceptID: 1, name: "Shortest paths", before: 15, after: 19)
        // Otherwise it reads as finished business.
        #expect(delta.isStillWeak)
        #expect(abs(delta.delta - 4) < 1e-9)

        let done = SessionScreenModel.Recap.ConceptDelta(
            conceptID: 2, name: "BFS", before: 71, after: 78)
        #expect(!done.isStillWeak)
    }

    @Test("Exactly one mistake is carried, never a list")
    func oneMistake() {
        // A recap listing eight failures is a recap nobody reads.
        let recap = SessionScreenModel.Recap(
            focusedMinutes: 20, itemsAttempted: 10, itemsCorrect: 6,
            thetaBefore: 1200, thetaAfter: 1210, moved: [],
            mistakeWorthRemembering: "You over-generalised a local change to a global one.",
            nextAction: "…")
        #expect(recap.mistakeWorthRemembering != nil)
    }

    // MARK: - Whole-model behaviour

    @Test("Only the recap counts as finished")
    func finishedState() {
        #expect(!model(.preparing(note: "")).isFinished)
        #expect(!model(.question(.init(itemID: 1, conceptName: "c", prompt: "q",
                                       kind: .mcq, options: []))).isFinished)
        #expect(model(.recap(recap(attempted: 1, correct: 1))).isFinished)
    }

    @Test("Leaving mid-session pauses; leaving a finished one is done")
    func exitLabel() {
        // The work is durable and resumable for 24 hours either way.
        #expect(model(.preparing(note: "")).exitLabel == "Pause and leave")
        #expect(model(.recap(recap(attempted: 1, correct: 1))).exitLabel == "Done")
    }
}

@Suite("S01 Today screen")
struct TodayScreenModelTests {
    private let week = TodayScreenModel.Week(sessionsDone: 4, sessionsTarget: 5,
                                             focusedMinutes: 160, targetMinutes: 300,
                                             dailyMinutes: [20, 40, 0, 60, 40, 0, 0])

    private func plan(items: Int, concepts: [Int64] = [1, 2]) -> SessionPlan {
        SessionPlan(
            kind: .study, skillID: 1, plannedMinutes: 25,
            segments: items == 0 ? [] : [
                PlannedSegment(kind: .practice, sortOrder: 0, estimatedMinutes: 20,
                               items: (0..<items).map {
                                   PlannedItem(conceptID: 1, band: .medium,
                                               targetRating: 1100, purpose: .practice,
                                               position: $0)
                               }),
            ],
            concepts: concepts, rationale: "BFS is blocking 4 downstream concepts.")
    }

    @Test("A plan with items becomes the one primary action")
    func readyState() {
        let model = TodayScreenModel.ready(plan: plan(items: 12), skillName: "DSA",
                                           dateLabel: "Tuesday", week: week)
        let primary = try? #require(model.primary)

        #expect(primary?.minutes == 25)
        #expect(primary?.itemCount == 12)
        #expect(primary?.headline.contains("DSA") == true)
        // The reason is part of the recommendation, not a footnote.
        #expect(primary?.why.contains("blocking 4 downstream") == true)
    }

    @Test("An empty plan is never offered as a session")
    func emptyPlanIsNotOffered() {
        // A Start button that opens an empty session is worse than saying there's nothing
        // to do.
        let model = TodayScreenModel.ready(plan: plan(items: 0), skillName: "DSA",
                                           dateLabel: "Tuesday", week: week)
        #expect(model.primary == nil)
        if case .allDone = model.state {} else { Issue.record("expected allDone") }
    }

    @Test("A single-concept session doesn't claim a count")
    func headlineWording() {
        let one = TodayScreenModel.ready(plan: plan(items: 5, concepts: [1]),
                                         skillName: "DSA", dateLabel: "Tue", week: week)
        #expect(one.primary?.headline == "DSA")

        let many = TodayScreenModel.ready(plan: plan(items: 5, concepts: [1, 2, 3]),
                                          skillName: "DSA", dateLabel: "Tue", week: week)
        #expect(many.primary?.headline.contains("3 concepts") == true)
    }

    @Test("A resumable session takes precedence over starting a new one")
    func resumeState() {
        let model = TodayScreenModel(
            dateLabel: "Tuesday",
            state: .resumable(.init(sessionID: 7, skillName: "DSA", itemsDone: 5,
                                    itemsTotal: 12, startedAgo: "2 hours ago",
                                    expiresIn: "in 22 hours")),
            week: week)
        #expect(model.resume?.sessionID == 7)
        #expect(model.primary == nil)
    }

    @Test("Numbers always carry context")
    func weekLabels() {
        // "4 / 5 sessions", never "80% complete".
        #expect(week.sessionsLabel == "4 / 5 sessions")
        #expect(week.focusLabel == "2h 40m / 5h focus")
    }

    @Test("First run offers exactly one action")
    func firstRun() {
        let model = TodayScreenModel(dateLabel: "Tuesday", state: .firstRun, week: week)
        #expect(model.primary == nil)
        #expect(model.resume == nil)
        #expect(model.suggestions.isEmpty)
    }
}
