import Foundation

/// One calibration question in a diagnostic.
///
/// Probes are deliberately *not* `item` rows. A diagnostic probe is a measuring instrument,
/// not study material: it is asked once, never reviewed, never turned into a card, and its
/// value is entirely in the number it produces. Keeping it a separate, simpler type is what
/// lets the diagnostic ship before the session engine and its item pipeline (`M4`).
public struct DiagnosticProbe: Identifiable, Hashable, Sendable, Codable {
    public let id: Int64
    public let conceptID: Int64
    /// Difficulty on the Elo scale — the same metric as `Mastery.theta`, so a probe at 1200
    /// is one a median learner has even odds on.
    public var difficulty: Double
    /// Probability a learner who knows nothing still answers correctly.
    ///
    /// **Normally zero, and that is the point of the "I don't know" option.** A four-option
    /// question nominally has a 0.25 floor, but only for a learner forced to guess. Offering
    /// an unpenalised "I don't know" removes the incentive to guess, which removes the floor
    /// — and removing it from the *response* is far better than modelling it in the
    /// estimator, because a guessed correct answer is noise no model can subtract back out.
    public var guessing: Double

    public var prompt: String
    public var options: [String]
    /// Index into `options`. The "I don't know" choice is not an option — it is a separate
    /// response outcome, so it can never be scored as a wrong answer by accident.
    public var correctOption: Int

    public init(id: Int64, conceptID: Int64, difficulty: Double, guessing: Double = 0,
                prompt: String, options: [String], correctOption: Int) {
        self.id = id
        self.conceptID = conceptID
        self.difficulty = difficulty
        self.guessing = min(max(guessing, 0), 0.5)
        self.prompt = prompt
        self.options = options
        self.correctOption = correctOption
    }

    public var isWellFormed: Bool {
        options.count >= 2 && correctOption >= 0 && correctOption < options.count
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// What the learner did with a probe.
///
/// The three-way split is the whole reason a diagnostic beats a self-assessment, so it is
/// modelled as three cases rather than a `Bool` plus a flag — a `Bool` invites a call site
/// to forget the third state, and the one place that matters is mistake logging.
public enum ProbeOutcome: String, CaseIterable, Sendable, Codable {
    case correct
    case incorrect
    /// Answered "I don't know". Scores as 0 for ability (`UF-03`) but is **not** a mistake:
    /// absent knowledge and mistaken knowledge need opposite remedies, and collapsing them
    /// here would lose the distinction permanently.
    case dontKnow = "dont_know"

    /// The score fed to the ability update.
    public var score: Double { self == .correct ? 1 : 0 }

    /// Only a wrong answer earns a `mistake` row (`UF-03`).
    public var isMistake: Bool { self == .incorrect }
}

/// One answered probe. Captures everything `FR-DIA-04` requires.
public struct DiagnosticResponse: Hashable, Sendable {
    public let probeID: Int64
    public let conceptID: Int64
    public let difficulty: Double
    public let guessing: Double
    public let outcome: ProbeOutcome
    public let latencySeconds: Double
    /// Self-reported, 1–5, *before* seeing the answer. `nil` when skipped — which is
    /// explicitly allowed, so it must not be stored as a zero.
    public let confidence: Int?
    public let at: Date

    public init(probeID: Int64, conceptID: Int64, difficulty: Double, guessing: Double = 0,
                outcome: ProbeOutcome, latencySeconds: Double, confidence: Int? = nil,
                at: Date) {
        self.probeID = probeID
        self.conceptID = conceptID
        self.difficulty = difficulty
        self.guessing = guessing
        self.outcome = outcome
        self.latencySeconds = latencySeconds
        self.confidence = confidence.map { min(max($0, 1), 5) }
        self.at = at
    }
}
