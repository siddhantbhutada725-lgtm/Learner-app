import Foundation
import LearningCore

/// Everything S02 renders, derived once (`docs/05 § S02`).
///
/// The session is a full-window takeover, and it is the screen the user spends nearly all
/// their time in — so nothing here is computed in a `body`, and the whole loop (which stage,
/// what the progress rail says, whether the answer can be submitted, what the recap claims)
/// is testable without rendering anything.
public struct SessionScreenModel: Sendable, Equatable {

    public enum Stage: Sendable, Equatable {
        /// Resolving the first item, or writing the questions the pool doesn't have yet.
        ///
        /// The one place a spinner is honest — and it carries a note, because generating a
        /// batch on a local 8B model takes minutes, and a bare spinner for that long is
        /// indistinguishable from a hang.
        case preparing(note: String)
        case learn(Learn)
        case question(Question)
        /// S02c. A coding item, with its editor and test results.
        case code(CodeSegmentModel)
        /// After answering, before advancing. A separate stage rather than a flag on
        /// `Question`, because what is on screen genuinely differs — the answer is revealed,
        /// the distractor rationale appears, and the controls change.
        case feedback(Feedback)
        case recap(Recap)
        /// The pool ran dry or nothing could be generated. Stated plainly.
        case unavailable(reason: String)
    }

    public struct Progress: Sendable, Equatable {
        public let itemsDone: Int
        public let itemsTotal: Int
        public let elapsed: TimeInterval
        public let plannedMinutes: Int

        public init(itemsDone: Int, itemsTotal: Int, elapsed: TimeInterval,
                    plannedMinutes: Int) {
            self.itemsDone = itemsDone; self.itemsTotal = itemsTotal
            self.elapsed = elapsed; self.plannedMinutes = plannedMinutes
        }

        /// 0–1 by item count. Not by time: a session that finishes its items early is done,
        /// and a rail that stalls at 80% while the clock runs is a rail that lies.
        public var fraction: Double {
            itemsTotal == 0 ? 0 : min(Double(itemsDone) / Double(itemsTotal), 1)
        }
        public var label: String { "\(itemsDone)/\(itemsTotal)" }
        public var elapsedLabel: String {
            let total = Int(elapsed)
            return String(format: "%02d:%02d", total / 60, total % 60)
        }
        /// True once the clock has passed what was planned. The session does not stop — it
        /// says so and lets the user decide.
        public var isOverrunning: Bool { elapsed > Double(plannedMinutes) * 60 }
    }

    public struct Learn: Sendable, Equatable {
        public let conceptName: String
        public let body: String
        /// Always visible, never AI-initiated (`docs/05 § S02a`). Detecting confusion is
        /// unreliable; making the fix one keystroke away is not.
        public let adaptations: [Adaptation]

        public enum Adaptation: String, CaseIterable, Sendable {
            case explainDifferently = "Explain differently"
            case analogy = "Analogy"
            case showCode = "Show code"
            case slower = "Slower"
        }

        public init(conceptName: String, body: String,
                    adaptations: [Adaptation] = Adaptation.allCases) {
            self.conceptName = conceptName; self.body = body
            self.adaptations = adaptations
        }
    }

    public struct Question: Sendable, Equatable {
        public let itemID: Int64
        public let conceptName: String
        public let prompt: String
        public let kind: ItemKind
        public let options: [Option]
        public let hintsUsed: Int
        public let hintsAvailable: Int
        /// Shown when the item has never been checked (`FR-ITM-05`) — practise freely, but
        /// it will not move your mastery.
        public let verificationBadge: String?

        public struct Option: Sendable, Equatable, Identifiable {
            public let id: Int
            public let body: String

            public init(id: Int, body: String) { self.id = id; self.body = body }
        }

        public init(itemID: Int64, conceptName: String, prompt: String, kind: ItemKind,
                    options: [Option], hintsUsed: Int = 0, hintsAvailable: Int = 2,
                    verificationBadge: String? = nil) {
            self.itemID = itemID; self.conceptName = conceptName; self.prompt = prompt
            self.kind = kind; self.options = options; self.hintsUsed = hintsUsed
            self.hintsAvailable = hintsAvailable; self.verificationBadge = verificationBadge
        }

        public var isFreeText: Bool { !kind.isMultipleChoice }
        public var canTakeHint: Bool { hintsUsed < hintsAvailable }
        /// Hints cost credit, and the cost is shown *before* the hint is taken. A hint with
        /// a hidden price is a trap.
        public var nextHintCost: String {
            "worth \(Int(pow(0.6, Double(hintsUsed + 1)) * 100))% if you get it after this"
        }
    }

    public struct Feedback: Sendable, Equatable {
        public let isCorrect: Bool
        /// `nil` while a free-text answer is still being graded — distinct from "wrong",
        /// which is the whole reason grading is separable from answering.
        public let score: Double?
        public let correctAnswer: String?
        public let explanation: String?
        /// Why the option they picked was tempting. Where most of the teaching in an MCQ
        /// actually happens.
        public let chosenRationale: String?
        public let rubric: [RubricLine]
        public let thetaDelta: Double?
        public let modelID: String?
        /// Set when the item is still `unverified` and the learner's judgement is the only
        /// thing that can promote it (`docs/08 § 7`).
        ///
        /// Shown because it is the *only* route to a mastery-eligible item on a local-only
        /// setup: `verify_item` floors at the free-cloud tier and defers rather than letting
        /// the generator's own family check its own work. Without this affordance every item
        /// stays unverified, so θ never moves however much the learner studies — which is
        /// exactly what the first real session recorded.
        public let verification: VerificationPrompt?

        /// `docs/08 § 7`: the user marking an item good or bad is the highest authority in
        /// the ladder, and permanent.
        public struct VerificationPrompt: Sendable, Equatable {
            public let question: String
            public let confirmLabel: String
            public let rejectLabel: String

            public init(question: String = "Was this question fair and correctly marked?",
                        confirmLabel: String = "Yes",
                        rejectLabel: String = "No — something's wrong with it") {
                self.question = question
                self.confirmLabel = confirmLabel
                self.rejectLabel = rejectLabel
            }
        }

        public struct RubricLine: Sendable, Equatable, Identifiable {
            public var id: String { name }
            public let name: String
            public let met: Bool
            public let note: String?

            public init(name: String, met: Bool, note: String? = nil) {
                self.name = name; self.met = met; self.note = note
            }
        }

        public init(isCorrect: Bool, score: Double? = nil, correctAnswer: String? = nil,
                    explanation: String? = nil, chosenRationale: String? = nil,
                    rubric: [RubricLine] = [], thetaDelta: Double? = nil,
                    modelID: String? = nil,
                    verification: VerificationPrompt? = nil) {
            self.isCorrect = isCorrect; self.score = score
            self.verification = verification
            self.correctAnswer = correctAnswer; self.explanation = explanation
            self.chosenRationale = chosenRationale; self.rubric = rubric
            self.thetaDelta = thetaDelta; self.modelID = modelID
        }

        public var isAwaitingGrade: Bool { score == nil }
        /// A grade may always be disputed in one action (`FR-ITM-08`) — but only once it
        /// exists, and only when a model produced it.
        public var canDispute: Bool { !isAwaitingGrade && modelID != nil }
    }

    public struct Recap: Sendable, Equatable {
        public let focusedMinutes: Int
        public let itemsAttempted: Int
        public let itemsCorrect: Int
        public let thetaBefore: Double
        public let thetaAfter: Double
        public let moved: [ConceptDelta]
        /// **Exactly one** (`docs/05 § S02d`). A recap listing eight failures is a recap
        /// nobody reads; the rest are in Mistakes when they are wanted.
        public let mistakeWorthRemembering: String?
        public let nextAction: String
        /// Cards written from what was just studied, awaiting approval (`FR-SES-08`,
        /// `FR-SRS-06`, `UF-04`).
        ///
        /// The approval queue lives in the recap rather than on a screen of its own because
        /// this is the one moment the material is fresh enough to judge a card in a second.
        /// A separate inbox is a separate thing to remember to visit, and cards that are
        /// never approved never enter the schedule — the generator might as well not run.
        public let cards: [PendingCard]
        /// True while the model is still writing them. Distinct from "none were written",
        /// which is what an empty list means once this is false.
        public let isGeneratingCards: Bool

        public struct PendingCard: Sendable, Equatable, Identifiable {
            public let id: Int64
            public let front: String
            public let back: String

            public init(id: Int64, front: String, back: String) {
                self.id = id; self.front = front; self.back = back
            }
        }

        public init(focusedMinutes: Int, itemsAttempted: Int, itemsCorrect: Int,
                    thetaBefore: Double, thetaAfter: Double, moved: [ConceptDelta],
                    mistakeWorthRemembering: String?, nextAction: String,
                    cards: [PendingCard] = [], isGeneratingCards: Bool = false) {
            self.cards = cards; self.isGeneratingCards = isGeneratingCards
            self.focusedMinutes = focusedMinutes; self.itemsAttempted = itemsAttempted
            self.itemsCorrect = itemsCorrect; self.thetaBefore = thetaBefore
            self.thetaAfter = thetaAfter; self.moved = moved
            self.mistakeWorthRemembering = mistakeWorthRemembering
            self.nextAction = nextAction
        }

        public struct ConceptDelta: Sendable, Equatable, Identifiable {
            public var id: Int64 { conceptID }
            public let conceptID: Int64
            public let name: String
            public let before: Double
            public let after: Double

            public init(conceptID: Int64, name: String, before: Double, after: Double) {
                self.conceptID = conceptID; self.name = name
                self.before = before; self.after = after
            }
            public var delta: Double { after - before }
            /// Flagged in the recap so a concept that barely moved isn't mistaken for one
            /// that is finished.
            public var isStillWeak: Bool { after < 40 }
        }

        public var accuracy: Double {
            itemsAttempted == 0 ? 0 : Double(itemsCorrect) / Double(itemsAttempted)
        }
        /// The desirable-difficulty band the planner aims at. Being inside it is the thing
        /// worth reporting — not the raw percentage, which means nothing on its own.
        public var wasInTargetBand: Bool { accuracy >= 0.70 && accuracy <= 0.92 }
        public var bandLabel: String {
            if itemsAttempted == 0 { return "no items answered" }
            if wasInTargetBand { return "in the target band" }
            return accuracy > 0.92
                ? "easier than it needed to be — the next session will push harder"
                : "harder than intended — the next session will ease off"
        }
        public var thetaDelta: Double { thetaAfter - thetaBefore }
    }

    public let skillName: String
    public let progress: Progress
    public let stage: Stage
    /// True when this session was restored rather than started. The UI says so once, then
    /// gets out of the way.
    public let wasResumed: Bool

    public init(skillName: String, progress: Progress, stage: Stage,
                wasResumed: Bool = false) {
        self.skillName = skillName
        self.progress = progress
        self.stage = stage
        self.wasResumed = wasResumed
    }

    public var isFinished: Bool {
        if case .recap = stage { return true }
        return false
    }

    /// What the exit affordance means right now. Leaving mid-session pauses rather than
    /// discards — the work is durable and resumable for 24 hours (`FR-SES-09`).
    public var exitLabel: String {
        isFinished ? "Done" : "Pause and leave"
    }
}
