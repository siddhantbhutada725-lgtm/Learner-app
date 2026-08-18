import Foundation

/// What the app believes about the learner, and how sure it is (`FR-LMD-01`).
///
/// **Every trait carries its evidence and its confidence, and both are shown.** The failure
/// this design is built against is an app that quietly decides you "prefer analogies" on the
/// strength of one session and then explains everything in analogies for a year. Confidence
/// decays without reinforcement (`FR-LMD-04`), only confident traits reach a prompt
/// (`FR-LMD-05`), and the learner can see, edit, pin, or delete any of them (`FR-LMD-03`).
public struct LearnerTrait: Sendable, Equatable, Identifiable {
    public var id: Int64
    public var key: String
    /// `global`, or `skill:<uuid>`.
    public var scope: String
    public var value: JSONValue
    /// 0–1. Decays with time, rises with evidence.
    public var confidence: Double
    public var evidenceCount: Int
    public var source: Source
    /// Pinned traits never decay (`FR-LMD-04`) — the learner has said this is true and it
    /// stays true until they say otherwise.
    public var isPinned: Bool
    public var firstSeenAt: Timestamp
    public var updatedAt: Timestamp

    public init(id: Int64 = 0, key: String, scope: String = "global", value: JSONValue,
                confidence: Double = 0.3, evidenceCount: Int = 0,
                source: Source = .inferred, isPinned: Bool = false,
                firstSeenAt: Timestamp, updatedAt: Timestamp) {
        self.id = id; self.key = key; self.scope = scope; self.value = value
        self.confidence = min(max(confidence, 0), 1)
        self.evidenceCount = evidenceCount; self.source = source
        self.isPinned = isPinned
        self.firstSeenAt = firstSeenAt; self.updatedAt = updatedAt
    }

    /// The key as a person reads it: `prefers_analogies` → "Prefers analogies".
    ///
    /// S11 is the screen where the app shows every belief it holds about someone, so the
    /// belief has to be legible. A snake_case key on that screen reads as a leaked internal
    /// and undermines the one thing the screen is for.
    public var displayName: String {
        let words = key.replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    /// Where a belief is allowed to act.
    ///
    /// **Not every trait belongs in a prompt, and the ones produced today mostly do not.**
    /// `comfortable_session_length` and `peak_hours` are facts about *when and how long* to
    /// study; putting them in front of a question generator spends context on something it
    /// cannot use and invites it to mention the learner's schedule in a question about hash
    /// tables. They act on the app instead.
    ///
    /// So injection is filtered by what a belief is *for*, not only by how confident it is.
    /// An unrecognised key defaults to `.none`: a trait that nothing has decided how to use
    /// should not reach a model by default, because the failure mode of guessing is a prompt
    /// quietly full of irrelevant facts about someone.
    public enum Use: String, Sendable, Equatable {
        /// Shapes what a model is told about the learner (`FR-LMD-05`).
        case prompt
        /// Shapes what the app does — session length, what Today offers.
        case schedule
        /// Recorded and shown, and nothing else. The honest default.
        case none
    }

    /// What this belief is allowed to act on.
    ///
    /// Deliberately a closed mapping rather than a heuristic over the key. Adding a trait
    /// should require deciding what it may do, and a new key silently acquiring the right to
    /// enter every prompt is exactly the drift `FR-LMD-05` exists to bound.
    /// **A key belongs here only once something consumes it.** The label this drives is
    /// shown to the learner — "shapes what Today offers you" — and a belief that claims to
    /// change something while nothing reads it is a worse lie than one that claims nothing.
    /// `peak_hours` and `accuracy_falls_late_in_a_session` are measured and shown and have
    /// no consumer yet, so they say so.
    public var use: Use {
        switch key {
        // Read by `SessionStore.offeredMinutes` — the length Today offers.
        case "comfortable_session_length":
            .schedule
        // Rendered into `generate_session_items` by `LearnerModelPolicy.forInjection`.
        case "prefers_analogies", "concrete_before_abstract", "prefers_worked_examples",
             "wants_the_general_rule_first":
            .prompt
        default:
            .none
        }
    }

    public enum Source: String, Sendable, Equatable, CaseIterable, Codable {
        /// Measured from behaviour.
        case observed
        /// Guessed from other traits or from a model's reading.
        case inferred
        /// The learner said so.
        case userStated = "user_stated"
        /// The learner corrected what the app believed.
        case userEdited = "user_edited"

        /// Whether the learner authored it. Their word outranks any inference, permanently.
        public var isFromUser: Bool { self == .userStated || self == .userEdited }
    }
}

/// How traits gain confidence, lose it, and reach a prompt.
///
/// Pure and time-injected — "what does the learner model look like in six months of not
/// studying" is a test.
public struct LearnerModelPolicy: Sendable {

    /// `FR-LMD-04`. Confidence halves this often without reinforcing evidence.
    public var halfLifeDays: Double
    /// `FR-LMD-05`. Below this, a trait is not put in front of a model.
    public var injectionThreshold: Double
    /// Characters of trait text a prompt will carry.
    public var injectionBudget: Int
    /// How often to act against a confident trait anyway.
    ///
    /// **Without this the model cannot be wrong.** Decide someone dislikes analogies, stop
    /// offering analogies, and no evidence to the contrary can ever arrive — the belief
    /// becomes unfalsifiable and the learner is quietly boxed in by a guess. One turn in ten
    /// is the cost of keeping the belief testable.
    public var explorationRate: Double

    public init(halfLifeDays: Double = 120, injectionThreshold: Double = 0.5,
                injectionBudget: Int = 600, explorationRate: Double = 0.1) {
        self.halfLifeDays = halfLifeDays
        self.injectionThreshold = injectionThreshold
        self.injectionBudget = injectionBudget
        self.explorationRate = explorationRate
    }

    /// Confidence after time passes with no reinforcement (`FR-LMD-04`).
    ///
    /// Pinned traits are exempt: the learner asserted them, and decaying a stated fact would
    /// mean forgetting what someone told you because they did not repeat it.
    public func decayed(_ trait: LearnerTrait, now: Date) -> Double {
        guard !trait.isPinned else { return trait.confidence }
        // A trait the learner stated outranks the clock too. They can still edit or delete
        // it; the app just does not get to quietly stop believing them.
        guard !trait.source.isFromUser else { return trait.confidence }

        let days = now.timeIntervalSince(trait.updatedAt.date) / 86_400
        guard days > 0 else { return trait.confidence }
        return trait.confidence * pow(0.5, days / halfLifeDays)
    }

    /// Confidence after one more piece of evidence.
    ///
    /// Diminishing returns on purpose: the tenth confirmation of something is worth much
    /// less than the second, and a trait that reaches certainty stops being checkable.
    /// Capped below 1 for the same reason.
    public func reinforced(_ trait: LearnerTrait, agrees: Bool, now: Date) -> Double {
        let current = decayed(trait, now: now)
        guard agrees else {
            // Disagreement bites harder than agreement builds. A belief that survives
            // contradicting evidence is not a belief, it is a fixture.
            return max(current - 0.25, 0)
        }
        let step = (0.95 - current) * 0.3
        return min(current + step, 0.95)
    }

    /// The traits worth putting in a prompt, within budget (`FR-LMD-05`).
    ///
    /// Sorted by confidence and truncated by characters rather than count: a prompt does not
    /// care how many traits there are, only how much room they take.
    public func forInjection(_ traits: [LearnerTrait], now: Date) -> [LearnerTrait] {
        var budget = injectionBudget
        var chosen: [LearnerTrait] = []

        // Filtered by what a belief is *for* before it is filtered by confidence. A
        // scheduling fact does not become a teaching instruction by being well evidenced.
        for trait in traits.filter({ $0.use == .prompt }).sorted(by: {
            decayed($0, now: now) > decayed($1, now: now)
        }) {
            guard decayed(trait, now: now) >= injectionThreshold else { break }
            let cost = trait.key.count + trait.value.compactDescription.count + 4
            guard cost <= budget else { continue }
            budget -= cost
            chosen.append(trait)
        }
        return chosen
    }

    /// Whether to deliberately act against a trait this time.
    ///
    /// Takes the roll from the caller: `LearningCore` has no randomness of its own, and a
    /// seeded RNG is what makes "does exploration actually happen at 10%" a test.
    public func shouldExplore(roll: Double) -> Bool {
        roll < explorationRate
    }

    /// `FR-LMD-02`. A trait with no evidence should not exist.
    public func isSupported(_ trait: LearnerTrait) -> Bool {
        trait.evidenceCount > 0 || trait.source.isFromUser
    }
}

extension JSONValue {
    /// A short rendering for prompt injection and the learner-model screen.
    ///
    /// Public because S11 is the second of those two callers and the first one outside this
    /// module — the comment above has claimed it since the type was written.
    public var compactDescription: String {
        switch self {
        case .string(let value): value
        case .int(let value): "\(value)"
        case .double(let value): "\(value)"
        case .bool(let value): value ? "yes" : "no"
        case .null: "unknown"
        case .array(let values): values.map(\.compactDescription).joined(separator: ", ")
        case .object(let values):
            values.sorted { $0.key < $1.key }
                .map { "\($0.key): \($0.value.compactDescription)" }
                .joined(separator: ", ")
        }
    }
}
