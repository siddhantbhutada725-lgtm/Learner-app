import Foundation
import LearningCore

/// Everything S05 renders, derived once (`docs/05 § S05`).
///
/// Pure and `Sendable`. The whole screen — including "does the progress bar say roughly four
/// more" and "is this concept shown as tested or inferred" — is testable without rendering
/// anything, which matters because the diagnostic is the first thing a user ever does and
/// the hardest screen to exercise by hand.
public struct DiagnosticScreenModel: Sendable {

    public enum Phase: Sendable, Equatable {
        /// Building the probe pool. The one place a spinner is honest.
        case preparing
        case asking(Question)
        case finished(Outcome)
        /// No probes could be produced at all.
        case unavailable(reason: String)
    }

    public struct Question: Sendable, Equatable, Identifiable {
        public let id: Int64
        public let prompt: String
        public let options: [Option]
        public let conceptName: String
        /// 1-based, for "question 8".
        public let number: Int
        /// `nil` once past the point where an estimate is meaningful.
        public let estimatedRemaining: Int?
        public let elapsed: TimeInterval

        public struct Option: Sendable, Equatable, Identifiable {
            public let id: Int
            public let text: String
        }

        /// 0–1. Blends how many probes have been asked against how much precision is left,
        /// so the bar keeps moving even when the estimate stalls.
        public let progress: Double

        public var remainingLabel: String {
            guard let estimatedRemaining, estimatedRemaining > 0 else { return "nearly done" }
            return "roughly \(estimatedRemaining) more"
        }
    }

    public struct Outcome: Sendable, Equatable {
        public let placement: Placement
        public let headline: String
        public let caveat: String?
        public let known: [Entry]
        public let shaky: [Entry]
        public let notMet: [Entry]
        public let inferred: [Entry]
        public let startingPoint: Entry?

        public struct Entry: Sendable, Equatable, Identifiable {
            public let id: Int64
            public let name: String
            public let reasoning: String
            public let wasTested: Bool
            public let theta: Double
        }
    }

    public let skillName: String
    public let phase: Phase
    /// "I don't know" is part of the model, never a view-level afterthought — it carries
    /// different information from a wrong guess and the screen must always offer it.
    public let dontKnowLabel = "I don't know"
    public let helpText = "This adapts as you go. Wrong answers are useful — "
                        + "they're how it finds your edge faster."

    public init(skillName: String, phase: Phase) {
        self.skillName = skillName
        self.phase = phase
    }

    // MARK: - Building

    /// The in-progress state.
    public static func asking(skillName: String, probe: DiagnosticProbe,
                              conceptName: String, state: DiagnosticEngine.State,
                              engine: DiagnosticEngine, now: Date) -> DiagnosticScreenModel {
        let remaining = engine.estimatedRemaining(for: state, at: now)
        let asked = state.probeCount

        // Two independent signals, and the bar takes the more advanced of them. Precision
        // alone stalls on an unlucky run; count alone ignores an estimate that converged
        // early. Taking the max means the bar never appears to go backwards.
        let byCount = Double(asked) / Double(engine.configuration.maxProbes)
        let byPrecision = remaining + asked > 0
            ? Double(asked) / Double(asked + remaining)
            : 1
        let progress = min(max(max(byCount, byPrecision), 0), 1)

        return DiagnosticScreenModel(skillName: skillName, phase: .asking(Question(
            id: probe.id,
            prompt: probe.prompt,
            options: probe.options.enumerated().map { .init(id: $0.offset, text: $0.element) },
            conceptName: conceptName,
            number: asked + 1,
            estimatedRemaining: remaining > 0 ? remaining : nil,
            elapsed: state.elapsed(at: now),
            progress: progress)))
    }

    /// The placement result.
    public static func finished(skillName: String, placement: Placement,
                                graph: ConceptGraph) -> DiagnosticScreenModel {
        func entries(_ list: [Placement.Entry]) -> [Outcome.Entry] {
            list.compactMap { entry in
                guard let concept = graph.concepts[entry.conceptID] else { return nil }
                return Outcome.Entry(id: entry.conceptID, name: concept.name,
                                     reasoning: entry.reasoning, wasTested: entry.wasTested,
                                     theta: entry.mastery.theta)
            }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        }

        let minutes = Int((placement.duration / 60).rounded())
        let headline = "Overall: \(placement.levelLabel) · θ \(Int(placement.theta.rounded())) "
                     + "±\(Int(placement.thetaSE.rounded())) · from \(placement.probeCount) "
                     + "question\(placement.probeCount == 1 ? "" : "s") in \(minutes) min"

        // Tested and inferred are separated everywhere, including here. The result screen is
        // where over-claiming costs the most trust (`FR-DIA-05`).
        let tested = placement.tested
        return DiagnosticScreenModel(skillName: skillName, phase: .finished(Outcome(
            placement: placement,
            headline: headline,
            caveat: Self.caveat(for: placement),
            known: entries(tested.filter { $0.band == .known }),
            shaky: entries(tested.filter { $0.band == .shaky }),
            notMet: entries(tested.filter { $0.band == .notMet }),
            inferred: entries(placement.inferred),
            startingPoint: placement.startingPointConceptID
                .flatMap { id in entries(placement.entries.filter { $0.conceptID == id }).first })))
    }

    private static func caveat(for placement: Placement) -> String? {
        switch placement.termination {
        case .precisionReached:
            nil
        case .probeLimit:
            "This stopped at the 25-question cap, so the estimate is rougher than usual."
        case .timeLimit:
            "This stopped at the 12-minute cap. A short placement beats an abandoned one, "
            + "but treat it as provisional."
        case .poolExhausted:
            "This ran out of questions, so the placement is provisional. "
            + "Re-run it when a model is available to generate more."
        }
    }
}
