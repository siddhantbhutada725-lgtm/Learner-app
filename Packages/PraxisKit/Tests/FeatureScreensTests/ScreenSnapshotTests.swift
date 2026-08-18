import Testing
import SwiftUI
import Foundation
import LearningCore
@testable import FeatureToday
@testable import FeatureSession
@testable import FeatureReview
@testable import FeatureMistakes
@testable import FeatureLearnerModel

/// Renders screens to PNG so they can be **looked at**.
///
/// Every screen model in this app is tested and no screen had ever been seen — through M3,
/// M4 and M5. That is not laziness: `screencapture` is denied to the agent session, and a
/// screenshot of a running app needs a human at the keyboard. The consequence is that
/// layout, truncation, contrast and dark-mode legibility were never checked once, while the
/// two blockers on M5's acceptance were both "nobody has looked at it".
///
/// This renders the real views through the real AppKit draw path — `NSHostingView` in an
/// offscreen window, `cacheDisplay(in:to:)` — with no window server visible to the user, no
/// running app, and no screen-recording permission.
///
/// **`ImageRenderer` was tried first and is the wrong tool here.** Measured, not assumed: it
/// rasterises shapes and text correctly but renders `ScrollView` content as *nothing*, and
/// every screen in this app wraps its body in one. The first version of this file used it
/// and produced six plausible 47 KB PNGs that were blank white. The `isUniform` guard below
/// is what caught that, and it stays for exactly that reason — a renderer that silently
/// produces an empty bitmap is worse than one that fails.
///
/// **Opt-in, and deliberately outside preflight**, for the same reason as `M3FlowLiveTests`:
/// rasterisation depends on the host's fonts and appearance, and a milestone gate that can
/// fail because a system font was retuned is a gate that gets switched off.
///
/// ## One thing these images cannot show
///
/// **`.borderedProminent` renders as a grey pill here, not an accent-filled one.** AppKit
/// draws controls in their inactive state unless the *application* is active, and a test
/// runner never is — overriding `NSWindow.isKeyWindow` was tried and does not change it, and
/// activating the app would steal the user's focus to take a screenshot.
///
/// So **do not read emphasis off these images.** The first review of S01 recorded "the
/// primary action is visually weaker than the secondary ones" as a design defect; `Start` is
/// `.borderedProminent` with `.controlSize(.large)` and the finding was an artifact of this
/// harness. Layout, wording, truncation, contrast and dark-mode legibility are faithful.
/// Accent tint is not.
///
/// ```bash
/// PRAXIS_SNAPSHOT=1 swift test --package-path Packages/PraxisKit --filter ScreenSnapshot
/// ```
///
/// Files land in `.snapshots/` at the repository root, or `$PRAXIS_SNAPSHOT_DIR`.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PRAXIS_SNAPSHOT"] == "1"),
       .serialized)
struct ScreenSnapshotTests {

    // MARK: - S01 Today

    private var week: TodayScreenModel.Week {
        .init(sessionsDone: 4, sessionsTarget: 5, focusedMinutes: 160,
              targetMinutes: 300, dailyMinutes: [45, 0, 30, 25, 60, 0, 0])
    }

    @Test("S01 Today — the ready state, everything on screen at once")
    func todayReady() throws {
        // The densest state, which is where layout breaks if it is going to: a long skill
        // name, a two-line rationale, and the full secondary row.
        let model = TodayScreenModel(
            dateLabel: "Tuesday 18 August",
            state: .ready(.init(
                skillID: 1, skillName: "Data Structures & Algorithms", minutes: 25,
                headline: "Hash Tables, Binary Search and 1 more",
                why: "Hash Tables is the weakest prerequisite under everything you have "
                   + "left this week, and 6 cards on it come due tomorrow.",
                itemCount: 21)),
            suggestions: [
                .init(title: "12 reviews due", detail: "About 8 minutes",
                      actionLabel: "Review", kind: .review),
                .init(title: "Recursion is shaky", detail: "3 mistakes in 2 sessions",
                      actionLabel: "Drill", kind: .drill),
            ],
            week: week)
        try snapshot(TodayView(model: model), name: "S01-today-ready")
    }

    @Test("S01 Today — first run offers exactly one action")
    func todayFirstRun() throws {
        try snapshot(TodayView(model: TodayScreenModel(dateLabel: "Tuesday 18 August",
                                                       state: .firstRun, week: week)),
                     name: "S01-today-first-run")
    }

    @Test("S01 Today — a resumable session under a degradation banner")
    func todayResumable() throws {
        let model = TodayScreenModel(
            dateLabel: "Tuesday 18 August",
            state: .resumable(.init(sessionID: 7, skillName: "Data Structures & Algorithms",
                                    itemsDone: 5, itemsTotal: 12, startedAgo: "2 hours ago",
                                    expiresIn: "in 22 hours")),
            week: week,
            banner: "No model is configured, so new questions can't be written. "
                  + "Sessions still run from what's already here.")
        try snapshot(TodayView(model: model), name: "S01-today-resumable")
    }

    // MARK: - S02 Session

    private var sessionProgress: SessionScreenModel.Progress {
        .init(itemsDone: 7, itemsTotal: 21, elapsed: 9 * 60, plannedMinutes: 25)
    }

    private func session(_ stage: SessionScreenModel.Stage) -> SessionScreenModel {
        SessionScreenModel(skillName: "Data Structures & Algorithms",
                           progress: sessionProgress, stage: stage)
    }

    @Test("S02 Session — an MCQ with four options")
    func sessionQuestion() throws {
        let question = SessionScreenModel.Question(
            itemID: 42, conceptName: "Hash Tables",
            prompt: "You need to store 10 million key-value pairs and look them up by key. "
                  + "Lookups vastly outnumber insertions. Which approach and why?",
            kind: .mcq,
            options: [
                .init(id: 0, body: "A hash table with open addressing and a load factor "
                                 + "kept below 0.7"),
                .init(id: 1, body: "A balanced binary search tree, for guaranteed O(log n)"),
                .init(id: 2, body: "A sorted array with binary search"),
                .init(id: 3, body: "A linked list, since insertion is O(1)"),
            ],
            verificationBadge: "unverified")
        try snapshot(SessionView(model: session(.question(question)),
                                 onAnswer: { _, _ in }, onAdvance: {}, onHint: {},
                                 onAdapt: { _ in }, onDispute: {}, onExit: {}),
                     name: "S02-session-question")
    }

    @Test("S02 Session — feedback on a wrong answer, with the fairness prompt")
    func sessionFeedback() throws {
        let feedback = SessionScreenModel.Feedback(
            isCorrect: false,
            // MCQs grade locally and instantly, so `score` is always present by the time
            // feedback is on screen. Leaving it nil renders "Grading…" forever, which is
            // only ever a free-text state.
            score: 0,
            correctAnswer: "A hash table with open addressing and a load factor kept below 0.7",
            explanation: "Hash tables give average O(1) lookup, which is what dominates here "
                       + "— you are reading far more than you are writing. The load factor "
                       + "is the lever: above about 0.7 probe sequences lengthen sharply and "
                       + "the average case starts drifting toward the linear worst case.",
            chosenRationale: "A balanced tree guarantees O(log n), which feels safer than an "
                           + "average — but a guarantee on the wrong quantity is not worth "
                           + "paying for on every one of 10 million lookups.",
            thetaDelta: -18,
            verification: .init())
        try snapshot(SessionView(model: session(.feedback(feedback)),
                                 onAnswer: { _, _ in }, onAdvance: {}, onHint: {},
                                 onAdapt: { _ in }, onDispute: {}, onExit: {}),
                     name: "S02-session-feedback")
    }

    @Test("S02 Session — the recap, with cards still being written")
    func sessionRecap() throws {
        let recap = SessionScreenModel.Recap(
            focusedMinutes: 24, itemsAttempted: 14, itemsCorrect: 11,
            thetaBefore: 1180, thetaAfter: 1214,
            moved: [
                .init(conceptID: 1, name: "Hash Tables", before: 31, after: 48),
                .init(conceptID: 2, name: "Binary Search", before: 52, after: 57),
                .init(conceptID: 3, name: "Dynamic Programming", before: 18, after: 22),
            ],
            mistakeWorthRemembering: "Twice you picked the option with the better worst case "
                                   + "when the question asked about the average.",
            nextAction: "12 reviews come due tomorrow",
            cards: [
                .init(id: 1, front: "What load factor should an open-addressed hash table "
                                  + "stay below?", back: "About 0.7"),
                .init(id: 2, front: "Average lookup cost of a hash table?", back: "O(1)"),
            ],
            isGeneratingCards: true)
        try snapshot(SessionView(model: session(.recap(recap)),
                                 onAnswer: { _, _ in }, onAdvance: {}, onHint: {},
                                 onAdapt: { _ in }, onDispute: {}, onExit: {}),
                     name: "S02-session-recap")
    }

    // MARK: - S07 Review

    @Test("S07 Review — a card with the answer hidden")
    func reviewAsking() throws {
        let card = ReviewScreenModel.Card(
            id: 3, front: "What load factor should an open-addressed hash table stay below?",
            back: "About 0.7 — beyond it, probe sequences lengthen sharply.",
            breadcrumb: "Data Structures & Algorithms › Hash Tables",
            seenLabel: "seen 4×", lastSeenLabel: "last 12d ago",
            ratings: [
                .init(rating: .again, label: "Again", interval: "<1m", shortcut: 1),
                .init(rating: .hard,  label: "Hard",  interval: "2d",  shortcut: 2),
                .init(rating: .good,  label: "Good",  interval: "6d",  shortcut: 3),
                .init(rating: .easy,  label: "Easy",  interval: "14d", shortcut: 4),
            ])
        let model = ReviewScreenModel(stage: .asking(card),
                                      progress: .init(done: 5, total: 12, elapsed: 4 * 60),
                                      backlog: .init(due: 40, showing: 12, spreadOverDays: 4),
                                      leechCount: 1)
        try snapshot(ReviewView(model: model, onReveal: {}, onRate: { _ in }, onExit: {}),
                     name: "S07-review-asking")
    }

    // MARK: - S08 Mistakes

    @Test("S08 Mistakes — patterns, categories and recent, with the honest caveats")
    func mistakes() throws {
        let model = MistakesScreenModel(
            windowLabel: "All skills · last 90 days",
            patterns: [
                .init(id: 1, label: "Off-by-one in loop bounds", category: .procedural,
                      occurrences: 9, trend: .worsening, trendSampleSize: 9,
                      skillName: "DSA", firstSeenLabel: "3 Jun", lastSeenLabel: "2 days ago",
                      weekly: [1, 1, 2, 3, 5, 7]),
                .init(id: 2, label: "Treats the average case as a guarantee",
                      category: .conceptual, occurrences: 6, trend: .flat,
                      trendSampleSize: 6, skillName: "DSA",
                      firstSeenLabel: "21 Jun", lastSeenLabel: "4 hours ago",
                      weekly: [2, 1, 1, 2, 1, 1]),
                // The one that must not show an arrow (`FR-MIS-06`).
                .init(id: 3, label: "Misreading constraint bounds", category: .misread,
                      occurrences: 3, trend: .unknown, trendSampleSize: 3,
                      skillName: "DSA", firstSeenLabel: "2 Aug", lastSeenLabel: "yesterday"),
            ],
            categoryCounts: [
                .init(category: .conceptual, count: 34),
                .init(category: .procedural, count: 22),
                .init(category: .careless, count: 17),
                .init(category: .recall, count: 11),
                .init(category: .misread, count: 8),
                .init(category: .timeManagement, count: 5),
            ],
            recent: [
                .init(id: 10, summary: "Answered O(n log n) for the worst case of quicksort",
                      category: .misread, conceptName: "Quicksort",
                      whenLabel: "2 hours ago", isApproximate: false),
                .init(id: 11, summary: "Answered in 6s, faster than your 45s median, "
                                     + "marked 5/5 confident.",
                      category: .careless, conceptName: "Hash Tables",
                      whenLabel: "yesterday", isApproximate: true),
                .init(id: 12, summary: "Confused stability with in-place sorting",
                      category: .conceptual, conceptName: "Sorting",
                      whenLabel: "2 days ago", isApproximate: false, isUserSet: true),
            ],
            unclassifiedCount: 7)
        try snapshot(MistakesView(model: model), name: "S08-mistakes")
    }

    /// What the screen actually looks like on this machine today: no vectoriser, so no
    /// patterns, and every category from timing rather than from reading the answer.
    @Test("S08 Mistakes — no clustering yet, everything approximate")
    func mistakesDegraded() throws {
        let model = MistakesScreenModel(
            windowLabel: "DSA · last 30 days",
            recent: [
                .init(id: 20, summary: "Answered in 6s, faster than your 45s median, "
                                     + "marked 5/5 confident.",
                      category: .careless, conceptName: "Binary Search",
                      whenLabel: "10 minutes ago", isApproximate: true),
                .init(id: 21, summary: "Answered in 14s, faster than your 60s median, "
                                     + "marked 5/5 confident, on material you have not "
                                     + "practised.",
                      category: .overconfidence, conceptName: "Dynamic Programming",
                      whenLabel: "an hour ago", isApproximate: true),
            ],
            unclassifiedCount: 4,
            clusteringUnavailable: "Grouping mistakes into patterns isn't running yet, so "
                                 + "repeats aren't collected here.")
        try snapshot(MistakesView(model: model), name: "S08-mistakes-degraded")
    }

    @Test("S08 Mistakes — the empty state")
    func mistakesEmpty() throws {
        try snapshot(MistakesView(model: MistakesScreenModel(windowLabel: "All skills")),
                     name: "S08-mistakes-empty")
    }

    // MARK: - S09 Pattern Detail

    private func instances(_ count: Int, category: MistakeCategory = .procedural,
                           approximate: Bool = false) -> [PatternDetailModel.Instance] {
        let summaries = [
            "Used <= where the loop should stop one before the end",
            "Answered in 6s, faster than your 45s median, marked 5/5 confident.",
            "Set hi = mid instead of mid - 1 and the range never shrank",
            "Counted the pivot twice when partitioning",
            "Took the inclusive end of a slice as exclusive",
        ]
        return (0..<count).map { index in
            // Clustering groups by category, so an instance never disagrees with its
            // pattern — a fixture where they differ tests a state that cannot occur.
            .init(id: Int64(100 + index), summary: summaries[index % summaries.count],
                  category: category, conceptName: "Binary Search",
                  whenLabel: index == 0 ? "yesterday" : "\(index + 1) days ago",
                  isApproximate: approximate && index % 2 == 1,
                  isUserSet: index == 2)
        }
    }

    /// A procedural pattern over the threshold: the remedy is practice.
    @Test("S09 Pattern Detail — a drillable pattern with a trend")
    func patternDrill() throws {
        let model = PatternDetailModel(
            label: "Off-by-one in loop bounds", category: .procedural, skillName: "DSA",
            occurrences: 9, firstSeenLabel: "3 Jun", lastSeenLabel: "yesterday",
            trend: .worsening, trendSampleSize: 9,
            remedy: .init(.drill(conceptID: 1, items: 5), category: .procedural),
            instances: instances(5, approximate: true),
            weekly: [1, 1, 2, 3, 5, 7])
        try snapshot(PatternDetailView(model: model), name: "S09-pattern-drill")
    }

    /// The case the policy exists for: drilling this would make it worse, so the remedy is
    /// to teach it again instead.
    @Test("S09 Pattern Detail — a conceptual pattern gets re-taught, not drilled")
    func patternReteach() throws {
        let model = PatternDetailModel(
            label: "Treats the average case as a guarantee", category: .conceptual,
            skillName: "DSA", occurrences: 6, firstSeenLabel: "21 Jun",
            lastSeenLabel: "4 hours ago", trend: .flat, trendSampleSize: 6,
            remedy: .init(.reteach(conceptID: 2), category: .conceptual),
            instances: instances(3, category: .conceptual),
            weekly: [0, 2, 1, 1, 1, 1])
        try snapshot(PatternDetailView(model: model), name: "S09-pattern-reteach")
    }

    /// Below the trend threshold and below the drill threshold — the screen has to say how
    /// much more is needed rather than only refusing (`FR-MIS-06`).
    @Test("S09 Pattern Detail — too few occurrences to claim anything")
    func patternTooEarly() throws {
        let model = PatternDetailModel(
            label: "Misreading constraint bounds", category: .misread, skillName: "DSA",
            occurrences: 2, firstSeenLabel: "2 Aug", lastSeenLabel: "yesterday",
            trend: .unknown, trendSampleSize: 2,
            remedy: .init(.leaveAlone(why: "only 2 so far — too early to re-teach"),
                          category: .misread),
            instances: instances(2, category: .misread),
            weekly: [0, 0, 0, 0, 1, 1])
        try snapshot(PatternDetailView(model: model), name: "S09-pattern-too-early")
    }

    @Test("S09 Pattern Detail — a pattern that is no longer there")
    func patternMissing() throws {
        try snapshot(PatternDetailView(model: nil), name: "S09-pattern-missing")
    }

    // MARK: - S11 Learner Model

    private func trait(_ id: Int64, _ name: String, _ value: String, _ confidence: Double,
                       n: Int, source: LearnerTrait.Source = .observed,
                       pinned: Bool = false, was: Double? = nil,
                       use: LearnerTrait.Use = .none,
                       evidence: String?) -> LearnerModelScreenModel.Trait {
        .init(id: id, name: name, value: value, confidence: confidence,
              confidenceBeforeDecay: was, evidenceCount: n, source: source,
              isPinned: pinned, latestEvidence: evidence, updatedLabel: "3 Jun", use: use)
    }

    @Test("S11 Learner Model — beliefs grouped by what they are doing")
    func learnerModel() throws {
        let model = LearnerModelScreenModel(
            // The wording is what `TraitExtractor` actually writes, so this render says what
            // the screen will really show rather than an idealised version of it.
            inUse: [
                trait(1, "Comfortable session length", "25", 0.72, n: 41,
                      source: .userEdited, pinned: true, use: .schedule,
                      evidence: "Sessions you finished ran about 25 minutes; the 9 you "
                              + "abandoned had reached about 48."),
                trait(2, "Prefers analogies", "yes", 0.64, n: 22, use: .prompt,
                      evidence: "You asked for a different explanation 9 times; 6 of them "
                              + "were answered with an analogy."),
                trait(3, "Peak hours", "09:00, 10:00", 0.61, n: 88,
                      evidence: "Accuracy 82% in those hours against 68% outside them, over "
                              + "88 answers."),
            ],
            belowThreshold: [
                // A brand-new belief starts at the policy's default and has to earn its way
                // up, so this is where most beliefs sit for a long time.
                trait(4, "Accuracy falls late in a session", "yes", 0.30, n: 4,
                      evidence: "62% correct in the last third of your sessions against 84% "
                              + "in the first, over 200 answers."),
            ],
            fading: [
                trait(6, "Rushes the last items of a session", "yes", 0.31, n: 27,
                      was: 0.58,
                      evidence: "Last-three-item accuracy was 12 points below the session mean."),
            ],
            )
        try snapshot(LearnerModelView(model: model), name: "S11-learner-model")
    }

    /// The state on a machine that has just started: nothing concluded, which is a good
    /// state rather than a broken one.
    @Test("S11 Learner Model — nothing concluded yet")
    func learnerModelEmpty() throws {
        try snapshot(LearnerModelView(model: LearnerModelScreenModel()),
                     name: "S11-learner-model-empty")
    }

    // MARK: - Rendering

    /// The app's content area beside the sidebar.
    private static let size = CGSize(width: 900, height: 700)

    /// Renders `view` in both appearances and writes two PNGs.
    ///
    /// Asserts only what cannot vary with the host: that a bitmap of the requested size was
    /// produced, and that it is not a single flat colour. A uniform image is the signature
    /// of a view that failed to lay out — the one failure that would otherwise write a
    /// plausible-looking file and be believed. It has already caught one.
    private func snapshot(_ view: some View, name: String) throws {
        for scheme in [ColorScheme.light, .dark] {
            let suffix = scheme == .light ? "light" : "dark"
            let appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)

            let host = NSHostingView(rootView: AnyView(
                view.environment(\.colorScheme, scheme)))
            host.frame = CGRect(origin: .zero, size: Self.size)
            host.appearance = appearance

            // Offscreen, and never ordered front: nothing appears on the user's display.
            let window = NSWindow(
                contentRect: CGRect(origin: CGPoint(x: -30_000, y: -30_000), size: Self.size),
                styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = appearance
            window.contentView = host
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()

            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                Issue.record("no bitmap representation for \(name)-\(suffix)")
                return
            }
            host.cacheDisplay(in: host.bounds, to: rep)

            // The backing store is the window's scale, so 2× on a Retina host. Assert the
            // aspect the view was asked for rather than a pixel count that depends on the
            // display the tests happen to run on.
            #expect(rep.pixelsWide > 0 && rep.pixelsHigh > 0)
            #expect(rep.pixelsWide * Int(Self.size.height)
                    == rep.pixelsHigh * Int(Self.size.width))
            #expect(!Self.isUniform(rep),
                    "\(name)-\(suffix) rendered a flat image — the view did not lay out")

            guard let data = rep.representation(using: .png, properties: [:]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try data.write(to: Self.directory.appending(path: "\(name)-\(suffix).png"))
        }
    }

    /// True when every pixel is identical — a view that rendered nothing.
    ///
    /// Compares **every channel including alpha**. Comparing only RGB is not a shortcut, it
    /// is wrong: black text on a transparent ground premultiplies to (0,0,0), exactly the
    /// value of the transparent background it sits on, so an RGB-only check reports rendered
    /// text as blank. That bug is why the first version of this suite reported every screen
    /// as flat, including the ones that had rendered correctly.
    private static func isUniform(_ rep: NSBitmapImageRep) -> Bool {
        guard let bytes = rep.bitmapData else { return true }
        let spp = rep.samplesPerPixel
        let count = rep.bytesPerRow * rep.pixelsHigh
        guard count > spp else { return true }

        let first = (0..<spp).map { bytes[$0] }
        for offset in stride(from: 0, to: count - spp, by: spp) {
            if (0..<spp).map({ bytes[offset + $0] }) != first { return false }
        }
        return true
    }

    private static var directory: URL {
        let path = ProcessInfo.processInfo.environment["PRAXIS_SNAPSHOT_DIR"]
        let url = path.map { URL(filePath: $0) } ?? repositoryRoot.appending(path: ".snapshots")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Walks up from this file to the repository root, identified by `CLAUDE.md` — not by
    /// `Package.swift`, which would stop at `Packages/PraxisKit`. `Bundle.main` under a test
    /// runner is the runner, not the app; the same trap `VerificationJobTests` documents.
    private static var repositoryRoot: URL {
        var url = URL(filePath: #filePath)
        while url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
            if FileManager.default.fileExists(
                atPath: url.appending(path: "CLAUDE.md").path()) { return url }
        }
        return URL(filePath: FileManager.default.currentDirectoryPath)
    }
}
