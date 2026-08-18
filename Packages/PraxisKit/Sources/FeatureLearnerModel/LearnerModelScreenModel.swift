import Foundation
import LearningCore

/// Everything S11 renders (`docs/05 § S11`).
///
/// The spec calls this screen **the trust contract of the entire app** — "every belief the
/// AI holds is listed, scored, evidenced, and revocable. Nothing about you exists in a
/// prompt that isn't visible here." Two consequences follow, and both change the design away
/// from the wireframe.
///
/// **The grouping is by what a belief is doing, not by what it is about.** The wireframe
/// sorts traits into HOW YOU LEARN / WHEN YOU'RE SHARP / PATTERNS, which needs a semantic
/// taxonomy the domain does not have — `LearnerTrait` is a key, a value and a confidence,
/// with nothing to say which bucket it belongs in. Grouping by whether a trait is strong
/// enough to be used, merely believed, or fading is derived from `LearnerModelPolicy`
/// rather than guessed, and it answers the question the contract actually raises: *which of
/// these is acting on me?*
///
/// **Confidence is shown decayed, not as stored.** `FR-LMD-04` halves confidence over a
/// half-life without reinforcement, so the number in the row is what the app believes *now*.
/// Showing the stored value would mean the screen and the behaviour disagree, which is the
/// one thing a trust contract cannot do.
public struct LearnerModelScreenModel: Sendable, Equatable {

    public struct Trait: Sendable, Equatable, Identifiable {
        public let id: Int64
        public let name: String
        public let value: String
        /// Confidence after decay — what is believed today (`FR-LMD-04`).
        public let confidence: Double
        /// What was stored at the last reinforcement, when decay has moved it materially.
        /// `nil` when nothing has faded, so the row stays quiet in the common case.
        public let confidenceBeforeDecay: Double?
        public let evidenceCount: Int
        public let source: LearnerTrait.Source
        public let isPinned: Bool
        public let scopeLabel: String?
        /// The most recent piece of evidence, shown inline. `FR-LMD-02` means there is
        /// always at least one.
        public let latestEvidence: String?
        public let updatedLabel: String
        /// What this belief is allowed to act on. Shown per row, because the answer differs
        /// per belief and a single banner claiming "this shapes how I teach" would be true
        /// of some rows and false of others.
        public let use: LearnerTrait.Use

        public init(id: Int64, name: String, value: String, confidence: Double,
                    confidenceBeforeDecay: Double? = nil, evidenceCount: Int,
                    source: LearnerTrait.Source, isPinned: Bool = false,
                    scopeLabel: String? = nil, latestEvidence: String? = nil,
                    updatedLabel: String, use: LearnerTrait.Use = .none) {
            self.id = id; self.name = name; self.value = value
            self.confidence = confidence
            self.confidenceBeforeDecay = confidenceBeforeDecay
            self.evidenceCount = evidenceCount; self.source = source
            self.isPinned = isPinned; self.scopeLabel = scopeLabel
            self.latestEvidence = latestEvidence; self.updatedLabel = updatedLabel
            self.use = use
        }

        /// Where this belief acts, in the learner's terms. `nil` when it acts nowhere, which
        /// the row says plainly rather than implying it is doing something.
        public var useLabel: String? {
            switch use {
            case .prompt:   "shapes how questions are written"
            case .schedule: "shapes what Today offers you"
            case .none:     nil
            }
        }

        /// Shown next to anything the learner did not author, at low evidence. A belief held
        /// on three observations should not look like one held on ninety.
        public var isThinlyEvidenced: Bool { !source.isFromUser && evidenceCount < 5 }

        public var hasFaded: Bool { confidenceBeforeDecay != nil }
    }

    /// Strong enough that `LearnerModelPolicy` would put them in a prompt.
    public let inUse: [Trait]
    /// Believed, but under the threshold — held, and not acted on.
    public let belowThreshold: [Trait]
    /// Faded materially since they were last reinforced.
    public let fading: [Trait]
    public let injectionThreshold: Double
    /// True while nothing actually injects traits into prompts. The contract says nothing
    /// about you exists in a prompt that isn't visible here; it must not be read backwards
    /// as a promise that everything here is in one.
    public let injectionUnavailable: String?

    public init(inUse: [Trait] = [], belowThreshold: [Trait] = [], fading: [Trait] = [],
                injectionThreshold: Double = LearnerModelPolicy().injectionThreshold,
                injectionUnavailable: String? = nil) {
        self.inUse = inUse
        self.belowThreshold = belowThreshold
        self.fading = fading
        self.injectionThreshold = injectionThreshold
        self.injectionUnavailable = injectionUnavailable
    }

    public var all: [Trait] { inUse + belowThreshold + fading }
    public var isEmpty: Bool { all.isEmpty }
    public var pinnedCount: Int { all.filter(\.isPinned).count }

    /// "12 beliefs · 3 pinned". Never a bare number: the header of a trust contract has to
    /// say what it is counting.
    public var summaryLabel: String {
        let beliefs = "\(all.count) \(all.count == 1 ? "belief" : "beliefs")"
        return pinnedCount > 0 ? "\(beliefs) · \(pinnedCount) pinned" : beliefs
    }

    /// The promise at the top of the screen.
    ///
    /// **The second clause is conditional, because otherwise the screen contradicts itself.**
    /// The wireframe's banner reads "Everything here is editable and deletable. It shapes how
    /// I teach." — and while nothing injects traits into prompts, that sits directly above a
    /// caveat saying none of it reaches the model. Editable and deletable is true in both
    /// states; shaping how I teach is not, and a trust contract that overclaims by one
    /// sentence is not a trust contract.
    public var promiseLabel: String {
        all.contains { $0.use != .none }
            ? "Everything here is editable and deletable, and what it changes is written "
            + "beside it."
            : "Everything here is editable and deletable."
    }

    /// Says what the threshold means in words, so the section header is not a bare number.
    public var thresholdLabel: String {
        "confidence \(String(format: "%.2f", injectionThreshold)) or higher"
    }
}
