import Foundation

/// The one place the ability metric is defined.
///
/// Everything that reasons about "how likely is this person to get this right" — the
/// diagnostic, the Elo rater, the session's difficulty targeting — uses this curve. It lives
/// alone because two implementations of the same logistic *will* drift, and the failure is
/// invisible: the diagnostic would place you at one level and the session would then aim at
/// a different one, with nothing in either component looking wrong.
///
/// The scale is Elo's: **400 points is one decade of odds.** A learner 400 above an item
/// wins 10:1. This is the metric `Mastery.theta`, `item.elo_rating`, and
/// `DifficultyBand.eloSeed` are all already expressed in.
public enum AbilityScale {

    /// d/dθ of the log-odds — the conversion between Elo points and logits.
    public static let scale = log(10.0) / 400.0

    /// Probability of a correct response: three-parameter logistic with discrimination 1.
    ///
    /// - Parameter guessing: probability a learner who knows nothing still answers
    ///   correctly. Normally zero — see `DiagnosticProbe.guessing` for why offering
    ///   "I don't know" is a better fix than modelling the floor.
    public static func probability(theta: Double, difficulty: Double,
                                   guessing: Double = 0) -> Double {
        let base = 1 / (1 + pow(10, (difficulty - theta) / 400))
        return guessing + (1 - guessing) * base
    }

    /// Fisher information a single response carries about θ.
    ///
    /// Maximised where difficulty meets ability. This is why adaptive selection works at
    /// all: an item you are certain of the answer to — in either direction — measures
    /// nothing, however long you spend on it.
    public static func information(theta: Double, difficulty: Double,
                                   guessing: Double = 0) -> Double {
        let p = probability(theta: theta, difficulty: difficulty, guessing: guessing)
        guard p > 0.000_001, p < 0.999_999 else { return 0 }
        guard guessing > 0 else { return scale * scale * p * (1 - p) }
        let numerator = (p - guessing) / (1 - guessing)
        return scale * scale * numerator * numerator * (1 - p) / p
    }

    /// The most information any single response could carry.
    public static let maxInformation = scale * scale * 0.25

    /// The difficulty at which this learner succeeds with the given probability.
    ///
    /// The inverse of `probability`, and the thing session planning actually wants: given a
    /// target success rate, what should we be showing them.
    public static func difficulty(theta: Double, forSuccess target: Double) -> Double {
        let clamped = min(max(target, 0.01), 0.99)
        return theta - 400 * log10(clamped / (1 - clamped))
    }

    /// Keeps θ inside the range the rest of the app can express. Outside it the number
    /// stops meaning anything and `Mastery.normalisedAbility` clamps regardless.
    public static func clampTheta(_ theta: Double) -> Double {
        min(max(theta, 600), 2000)
    }
}
