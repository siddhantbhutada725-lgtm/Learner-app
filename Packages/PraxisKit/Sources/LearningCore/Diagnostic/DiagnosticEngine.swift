import Foundation

/// The adaptive placement engine (`FR-DIA-01`–`FR-DIA-05`, `UF-03`).
///
/// A computerised adaptive test in the Elo metric: pick the probe that tells us the most
/// about where the learner currently sits, update the estimate by Fisher scoring, stop as
/// soon as the estimate is precise enough — or as soon as the learner has spent long enough
/// that a better estimate is no longer worth the cost of getting it.
///
/// Everything here is pure and synchronous. Time arrives as a `Date` argument rather than
/// from a clock, so "what happens at the twelve-minute boundary" is a test and not a wait.
public struct DiagnosticEngine: Sendable {

    public struct Configuration: Sendable, Equatable {
        public var priorTheta: Double
        public var priorSE: Double
        /// Stop once the standard error drops below this. 100 is roughly eleven
        /// well-targeted probes — which is what the placement screen in
        /// `docs/05 § S05` shows, and it is not a coincidence.
        public var seThreshold: Double
        public var maxProbes: Int
        public var maxDuration: TimeInterval
        /// Never place someone off two questions, however tight the arithmetic looks.
        public var minimumProbes: Int
        /// How hard to pull selection toward concepts not yet probed, 0–1.
        ///
        /// Zero gives a textbook maximum-information test that will happily ask
        /// twenty-five probes about one concept and leave the other nineteen to
        /// propagation. The placement is only as good as its breadth, so this is high.
        public var coverageWeight: Double
        /// Cap on a single response's effect on θ. Early responses carry enormous leverage
        /// under a wide prior; without a cap, one unlucky first answer visibly throws the
        /// whole run and the learner watches it happen.
        public var maxStep: Double

        public init(priorTheta: Double = 1200, priorSE: Double = 400,
                    seThreshold: Double = 100, maxProbes: Int = 25,
                    maxDuration: TimeInterval = 12 * 60, minimumProbes: Int = 5,
                    coverageWeight: Double = 0.6, maxStep: Double = 300) {
            self.priorTheta = priorTheta
            self.priorSE = priorSE
            self.seThreshold = seThreshold
            self.maxProbes = maxProbes
            self.maxDuration = maxDuration
            self.minimumProbes = minimumProbes
            self.coverageWeight = min(max(coverageWeight, 0), 1)
            self.maxStep = maxStep
        }
    }

    public var configuration: Configuration

    public init(configuration: Configuration = .init()) {
        self.configuration = configuration
    }

    // MARK: - The logistic in the Elo metric

    /// d/dθ of the log-odds. 400 Elo points is one logit-decade, so this converts between
    /// the two metrics everywhere below.
    static let scale = log(10.0) / 400.0

    /// Probability of a correct response — three-parameter logistic with a = 1.
    public static func probability(theta: Double, difficulty: Double,
                                   guessing: Double = 0) -> Double {
        let base = 1 / (1 + pow(10, (difficulty - theta) / 400))
        return guessing + (1 - guessing) * base
    }

    /// Fisher information a probe carries about θ.
    ///
    /// Maximised where difficulty meets ability, which is the entire justification for
    /// adaptive selection: a probe you are certain of the answer to — in either direction —
    /// measures nothing.
    public static func information(theta: Double, difficulty: Double,
                                   guessing: Double = 0) -> Double {
        let p = probability(theta: theta, difficulty: difficulty, guessing: guessing)
        guard p > 0.000_001, p < 0.999_999 else { return 0 }
        guard guessing > 0 else { return scale * scale * p * (1 - p) }
        let numerator = (p - guessing) / (1 - guessing)
        return scale * scale * numerator * numerator * (1 - p) / p
    }

    /// The most information any single probe could carry — the normaliser for selection.
    static let maxInformation = scale * scale * 0.25

    // MARK: - State

    /// The accumulating estimate. A value type, so a checkpoint is a copy and resuming a
    /// crashed diagnostic is replaying responses rather than restoring an object graph.
    public struct State: Sendable, Equatable {
        public var theta: Double
        /// Sum of Fisher information, prior included. `thetaSE` derives from it.
        public var totalInformation: Double
        public var responses: [DiagnosticResponse]
        public var startedAt: Date

        /// Public so persistence can rebuild a run exactly as it stopped, rather than
        /// replaying responses and hoping the arithmetic lands in the same place.
        public init(theta: Double, totalInformation: Double,
                    responses: [DiagnosticResponse], startedAt: Date) {
            self.theta = theta
            self.totalInformation = totalInformation
            self.responses = responses
            self.startedAt = startedAt
        }

        public var thetaSE: Double { 1 / sqrt(totalInformation) }
        public var probeCount: Int { responses.count }
        public var askedProbeIDs: Set<Int64> { Set(responses.map(\.probeID)) }

        public func elapsed(at now: Date) -> TimeInterval {
            max(now.timeIntervalSince(startedAt), 0)
        }

        /// How many probes each concept has actually been asked about.
        public var probeCountsByConcept: [Int64: Int] {
            responses.reduce(into: [:]) { $0[$1.conceptID, default: 0] += 1 }
        }
    }

    public func start(at now: Date) -> State {
        State(theta: configuration.priorTheta,
              totalInformation: 1 / (configuration.priorSE * configuration.priorSE),
              responses: [],
              startedAt: now)
    }

    // MARK: - Selection

    /// The next probe to ask, or `nil` when the pool is exhausted.
    ///
    /// Maximum information, discounted for concepts already covered (`FR-DIA-02`). Ties
    /// break on probe id so a diagnostic replays identically — a run that reordered itself
    /// between launches would make the crash-resume path untestable.
    public func selectNext(from pool: [DiagnosticProbe], state: State) -> DiagnosticProbe? {
        let asked = state.askedProbeIDs
        let counts = state.probeCountsByConcept

        var best: (probe: DiagnosticProbe, score: Double)?

        for probe in pool where !asked.contains(probe.id) && probe.isWellFormed {
            let info = Self.information(theta: state.theta, difficulty: probe.difficulty,
                                        guessing: probe.guessing) / Self.maxInformation
            let novelty = 1 / (1 + Double(counts[probe.conceptID] ?? 0))
            let score = info * (1 - configuration.coverageWeight
                                + configuration.coverageWeight * novelty)

            if let current = best {
                guard score > current.score
                        || (score == current.score && probe.id < current.probe.id)
                else { continue }
            }
            best = (probe, score)
        }
        return best?.probe
    }

    // MARK: - Update

    /// Folds one response into the estimate.
    ///
    /// One Fisher-scoring step against the prior-inclusive information total. This is what
    /// "update θ via Elo" in `UF-03` means done properly: the step size falls automatically
    /// as evidence accumulates, so there is no K-factor schedule to hand-tune, and an
    /// all-correct or all-wrong run converges instead of diverging the way a plain MLE would.
    public func apply(_ response: DiagnosticResponse, to state: State) -> State {
        var next = state

        let p = Self.probability(theta: state.theta, difficulty: response.difficulty,
                                 guessing: response.guessing)
        let info = Self.information(theta: state.theta, difficulty: response.difficulty,
                                    guessing: response.guessing)

        let gradient = Self.scale * (response.outcome.score - p)
        let denominator = state.totalInformation + info
        let step = denominator > 0 ? gradient / denominator : 0

        next.theta = state.theta + min(max(step, -configuration.maxStep), configuration.maxStep)
        // Keep θ inside the range `Mastery.normalisedAbility` can express. Outside it the
        // number stops meaning anything and the UI clamps anyway.
        next.theta = min(max(next.theta, 600), 2000)
        next.totalInformation = denominator
        next.responses.append(response)
        return next
    }

    // MARK: - Termination

    public enum Termination: Equatable, Sendable {
        case precisionReached
        case probeLimit
        case timeLimit
        /// Nothing left to ask. Real whenever the pool is thin — offline, or a small
        /// generated set — and the placement must be labelled provisional (`UF-03`).
        case poolExhausted
    }

    /// Why the run should stop, or `nil` to keep going (`FR-DIA-03`).
    ///
    /// Order matters: the hard caps are checked before precision so that a run which hits
    /// both reports the cap, which is the honest description of what happened.
    public func termination(for state: State, poolRemaining: Int,
                            at now: Date) -> Termination? {
        if state.probeCount >= configuration.maxProbes { return .probeLimit }
        if state.elapsed(at: now) >= configuration.maxDuration { return .timeLimit }
        if poolRemaining <= 0 { return .poolExhausted }
        guard state.probeCount >= configuration.minimumProbes else { return nil }
        if state.thetaSE <= configuration.seThreshold { return .precisionReached }
        return nil
    }

    /// Rough number of probes still to come, for the progress bar in `S05`.
    ///
    /// Deliberately an estimate and deliberately shown as "roughly": information accrues at
    /// a rate that depends on how well-targeted the remaining pool is, so a precise-looking
    /// countdown would be a lie that the run then fails to honour.
    public func estimatedRemaining(for state: State, at now: Date) -> Int {
        guard state.probeCount >= 1 else { return configuration.minimumProbes }

        let target = 1 / (configuration.seThreshold * configuration.seThreshold)
        let deficit = target - state.totalInformation
        guard deficit > 0 else { return 0 }

        // Assume future probes are as informative as the ones already asked have been.
        let earned = state.totalInformation - 1 / (configuration.priorSE * configuration.priorSE)
        let perProbe = earned > 0 ? earned / Double(state.probeCount) : Self.maxInformation
        guard perProbe > 0 else { return 0 }

        let byPrecision = Int(ceil(deficit / perProbe))
        let byCap = configuration.maxProbes - state.probeCount
        return max(min(byPrecision, byCap), 0)
    }
}
