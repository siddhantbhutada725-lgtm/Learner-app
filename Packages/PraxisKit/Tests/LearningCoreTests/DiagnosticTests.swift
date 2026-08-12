import Testing
import Foundation
@testable import LearningCore

@Suite("DiagnosticEngine")
struct DiagnosticEngineTests {
    private let start = Date(timeIntervalSince1970: 1_767_225_600)   // 2026-01-01

    /// A pool spanning the usable range, three probes per concept.
    private func pool(concepts: [Int64] = [1, 2, 3, 4],
                      difficulties: [Double] = [900, 1200, 1500]) -> [DiagnosticProbe] {
        var probes: [DiagnosticProbe] = []
        var id: Int64 = 0
        for concept in concepts {
            for difficulty in difficulties {
                id += 1
                probes.append(DiagnosticProbe(
                    id: id, conceptID: concept, difficulty: difficulty,
                    prompt: "probe \(id)", options: ["a", "b", "c", "d"], correctOption: 0))
            }
        }
        return probes
    }

    private func answer(_ probe: DiagnosticProbe, _ outcome: ProbeOutcome,
                        at: Date, latency: Double = 20) -> DiagnosticResponse {
        DiagnosticResponse(probeID: probe.id, conceptID: probe.conceptID,
                           difficulty: probe.difficulty, guessing: probe.guessing,
                           outcome: outcome, latencySeconds: latency, confidence: 3, at: at)
    }

    // MARK: - The measurement model

    @Test("Information peaks where difficulty meets ability")
    func informationPeaks() {
        let atTarget = DiagnosticEngine.information(theta: 1200, difficulty: 1200)
        let off = DiagnosticEngine.information(theta: 1200, difficulty: 1600)
        let wayOff = DiagnosticEngine.information(theta: 1200, difficulty: 2400)

        #expect(atTarget > off)
        #expect(off > wayOff)
        // The whole justification for adaptive selection: a probe you are certain about
        // measures essentially nothing.
        #expect(wayOff < atTarget / 20)
    }

    @Test("Even odds at equal difficulty, and the guessing floor lifts the curve")
    func probabilityCurve() {
        #expect(abs(DiagnosticEngine.probability(theta: 1200, difficulty: 1200) - 0.5) < 1e-9)
        #expect(DiagnosticEngine.probability(theta: 1600, difficulty: 1200) > 0.9)
        #expect(DiagnosticEngine.probability(theta: 800, difficulty: 1200) < 0.1)

        let floored = DiagnosticEngine.probability(theta: 400, difficulty: 1600, guessing: 0.25)
        #expect(floored > 0.25 && floored < 0.30)
    }

    // MARK: - FR-DIA-02, selection

    @Test("Selection targets the current estimate, and follows it as it moves")
    func selectionTracksTheta() {
        let engine = DiagnosticEngine()
        var state = engine.start(at: start)
        let probes = pool(concepts: [1])

        // At the 1200 prior, the 1200 probe is the informative one.
        #expect(engine.selectNext(from: probes, state: state)?.difficulty == 1200)

        state.theta = 1500
        #expect(engine.selectNext(from: probes, state: state)?.difficulty == 1500)
        state.theta = 850
        #expect(engine.selectNext(from: probes, state: state)?.difficulty == 900)
    }

    @Test("Selection spreads across concepts instead of drilling one")
    func selectionCoversConcepts() {
        let engine = DiagnosticEngine()
        var state = engine.start(at: start)
        let probes = pool()
        var seen: Set<Int64> = []

        for _ in 0..<4 {
            guard let probe = engine.selectNext(from: probes, state: state) else { break }
            seen.insert(probe.conceptID)
            state = engine.apply(answer(probe, .correct, at: start), to: state)
        }

        // Without the coverage term this is 1 concept and 3 wasted probes, and everything
        // else on the placement screen becomes a guess.
        #expect(seen.count == 4)
    }

    @Test("A probe is never asked twice")
    func noRepeats() {
        let engine = DiagnosticEngine()
        var state = engine.start(at: start)
        let probes = pool()
        var asked: [Int64] = []

        while let probe = engine.selectNext(from: probes, state: state) {
            asked.append(probe.id)
            state = engine.apply(answer(probe, .correct, at: start), to: state)
        }

        #expect(asked.count == probes.count)
        #expect(Set(asked).count == asked.count)
    }

    @Test("Malformed probes are never selected")
    func skipsMalformed() {
        let engine = DiagnosticEngine()
        let state = engine.start(at: start)
        let broken = DiagnosticProbe(id: 99, conceptID: 1, difficulty: 1200,
                                     prompt: "  ", options: ["a"], correctOption: 5)

        #expect(engine.selectNext(from: [broken], state: state) == nil)
    }

    @Test("Selection is deterministic — a replayed run picks the same probes")
    func selectionIsDeterministic() {
        let engine = DiagnosticEngine()
        let probes = pool()

        func run() -> [Int64] {
            var state = engine.start(at: start)
            var picked: [Int64] = []
            for _ in 0..<8 {
                guard let probe = engine.selectNext(from: probes, state: state) else { break }
                picked.append(probe.id)
                state = engine.apply(answer(probe, .correct, at: start), to: state)
            }
            return picked
        }

        // A run that reordered itself between launches would make crash-resume untestable.
        #expect(run() == run())
    }

    // MARK: - Ability update

    @Test("Correct raises θ, wrong lowers it, and the step shrinks with evidence")
    func updateDirectionAndDamping() {
        let engine = DiagnosticEngine()
        let probe = pool(concepts: [1], difficulties: [1200])[0]

        var state = engine.start(at: start)
        let firstStep = engine.apply(answer(probe, .correct, at: start), to: state).theta - state.theta
        #expect(firstStep > 0)

        #expect(engine.apply(answer(probe, .incorrect, at: start), to: state).theta < state.theta)

        // Accumulate evidence, then measure the same response again.
        for candidate in pool(concepts: [1, 2, 3], difficulties: [1200]) {
            state = engine.apply(answer(candidate, .correct, at: start), to: state)
        }
        let laterStep = engine.apply(answer(probe, .correct, at: start), to: state).theta - state.theta

        // Fisher scoring gives the K-factor schedule for free.
        #expect(laterStep < firstStep)
        #expect(laterStep > 0)
    }

    @Test("No single response can throw the run")
    func stepIsBounded() {
        let engine = DiagnosticEngine(configuration: .init(maxStep: 300))
        let state = engine.start(at: start)
        let absurd = DiagnosticProbe(id: 1, conceptID: 1, difficulty: 2000,
                                     prompt: "q", options: ["a", "b"], correctOption: 0)

        let moved = engine.apply(answer(absurd, .correct, at: start), to: state)
        #expect(moved.theta - state.theta <= 300.000_001)
    }

    @Test("SE only ever shrinks, and starts at the prior")
    func standardErrorShrinks() {
        let engine = DiagnosticEngine()
        var state = engine.start(at: start)
        #expect(abs(state.thetaSE - 400) < 1e-6)

        var previous = state.thetaSE
        for probe in pool() {
            state = engine.apply(answer(probe, .correct, at: start), to: state)
            #expect(state.thetaSE <= previous)
            previous = state.thetaSE
        }
        #expect(state.thetaSE < 400)
    }

    @Test("An all-correct run converges instead of running away")
    func allCorrectConverges() {
        let engine = DiagnosticEngine()
        var state = engine.start(at: start)

        // A plain MLE diverges to +∞ here. The prior is what stops it.
        for _ in 0..<40 {
            let probe = engine.selectNext(from: pool(concepts: Array(1...12)), state: state)
                ?? pool(concepts: [1], difficulties: [1800])[0]
            state = engine.apply(answer(probe, .correct, at: start), to: state)
        }
        #expect(state.theta <= 2000)
        #expect(state.theta.isFinite)
    }

    // MARK: - FR-DIA-03, three-way termination

    /// A pool dense enough that adaptive selection always has something on target.
    private func widePool() -> [DiagnosticProbe] {
        pool(concepts: Array(1...8),
             difficulties: [700, 900, 1100, 1300, 1500, 1700])
    }

    /// Simulates a learner of a fixed true ability, answering by the same logistic the
    /// engine assumes. The estimate should walk to `trueTheta` and stop.
    private func simulate(trueTheta: Double, engine: DiagnosticEngine,
                          probes: [DiagnosticProbe])
        -> (state: DiagnosticEngine.State, count: Int, termination: DiagnosticEngine.Termination?) {
        var state = engine.start(at: start)
        var count = 0

        while engine.termination(for: state, poolRemaining: probes.count - count, at: start) == nil {
            guard let probe = engine.selectNext(from: probes, state: state) else { break }
            let outcome: ProbeOutcome = probe.difficulty <= trueTheta ? .correct : .incorrect
            state = engine.apply(answer(probe, outcome, at: start), to: state)
            count += 1
        }
        return (state, count,
                engine.termination(for: state, poolRemaining: probes.count - count, at: start))
    }

    @Test("Terminates on precision once the estimate is tight enough")
    func terminatesOnPrecision() {
        let engine = DiagnosticEngine()
        let run = simulate(trueTheta: 1200, engine: engine, probes: widePool())

        #expect(run.termination == .precisionReached)
        #expect(run.state.thetaSE <= 100)
        // The wireframe in docs/05 § S05 shows a placement from 11 items. Well-targeted
        // probes should land in that neighbourhood, not at the 25 cap.
        #expect(run.count <= 14)
    }

    @Test("The estimate lands near the ability that produced the answers, and orders them")
    func estimateRecoversTrueAbility() {
        let engine = DiagnosticEngine()
        let abilities = [900.0, 1200.0, 1500.0]
        let estimates = abilities.map {
            simulate(trueTheta: $0, engine: engine, probes: widePool()).state
        }

        for (trueTheta, run) in zip(abilities, estimates) {
            // The simulated learner answers by a step function, so the responses only
            // identify θ to within the 200-point gap between adjacent probe difficulties.
            // One SE plus half that gap is the tightest honest bound.
            #expect(abs(run.theta - trueTheta) <= run.thetaSE + 100)
        }
        // The property that actually matters for placement: stronger learners place higher.
        #expect(estimates[0].theta < estimates[1].theta)
        #expect(estimates[1].theta < estimates[2].theta)
    }

    @Test("A learner who aces a bounded pool exhausts it rather than hanging")
    func allCorrectExhaustsPool() {
        // Nothing left is informative once θ climbs past the hardest probe, so precision
        // stalls. Running out is the honest outcome, and the placement says provisional.
        let engine = DiagnosticEngine()
        let probes = pool(concepts: [1, 2], difficulties: [900, 1200])
        let run = simulate(trueTheta: 3000, engine: engine, probes: probes)

        #expect(run.count == probes.count)
        #expect(run.termination == .poolExhausted)
    }

    @Test("Terminates at 25 probes even when the estimate is still loose")
    func terminatesOnProbeCap() {
        let engine = DiagnosticEngine(configuration: .init(seThreshold: 1))
        var state = engine.start(at: start)

        for index in 0..<25 {
            let probe = DiagnosticProbe(id: Int64(index), conceptID: 1, difficulty: 1200,
                                        prompt: "q", options: ["a", "b"], correctOption: 0)
            state = engine.apply(answer(probe, .correct, at: start), to: state)
        }

        #expect(state.thetaSE > 1)
        #expect(engine.termination(for: state, poolRemaining: 99, at: start) == .probeLimit)
    }

    @Test("Terminates at twelve minutes")
    func terminatesOnTime() {
        let engine = DiagnosticEngine(configuration: .init(seThreshold: 1))
        var state = engine.start(at: start)
        let probe = pool(concepts: [1], difficulties: [1200])[0]
        state = engine.apply(answer(probe, .correct, at: start), to: state)

        #expect(engine.termination(for: state, poolRemaining: 99,
                                   at: start.addingTimeInterval(11 * 60)) == nil)
        #expect(engine.termination(for: state, poolRemaining: 99,
                                   at: start.addingTimeInterval(12 * 60)) == .timeLimit)
    }

    @Test("An empty pool terminates rather than hanging")
    func terminatesOnExhaustion() {
        let engine = DiagnosticEngine(configuration: .init(seThreshold: 1))
        let state = engine.start(at: start)
        #expect(engine.termination(for: state, poolRemaining: 0, at: start) == .poolExhausted)
    }

    @Test("Hard caps are reported ahead of precision when both are hit")
    func capsOutrankPrecision() {
        let engine = DiagnosticEngine(configuration: .init(seThreshold: 10_000, maxProbes: 3))
        var state = engine.start(at: start)
        for index in 0..<3 {
            let probe = DiagnosticProbe(id: Int64(index), conceptID: 1, difficulty: 1200,
                                        prompt: "q", options: ["a", "b"], correctOption: 0)
            state = engine.apply(answer(probe, .correct, at: start), to: state)
        }
        // Both conditions hold; the honest description of what happened is the cap.
        #expect(engine.termination(for: state, poolRemaining: 9, at: start) == .probeLimit)
    }

    @Test("Never places anyone off fewer than the minimum probes")
    func minimumProbesRespected() {
        let engine = DiagnosticEngine(configuration: .init(seThreshold: 10_000, minimumProbes: 5))
        var state = engine.start(at: start)

        for index in 0..<4 {
            #expect(engine.termination(for: state, poolRemaining: 9, at: start) == nil)
            let probe = DiagnosticProbe(id: Int64(index), conceptID: 1, difficulty: 1200,
                                        prompt: "q", options: ["a", "b"], correctOption: 0)
            state = engine.apply(answer(probe, .correct, at: start), to: state)
        }
        #expect(engine.termination(for: state, poolRemaining: 9, at: start) == nil)

        state = engine.apply(answer(pool(concepts: [9])[0], .correct, at: start), to: state)
        #expect(engine.termination(for: state, poolRemaining: 9, at: start) == .precisionReached)
    }

    @Test("Remaining-count estimate falls to zero and never goes negative")
    func remainingEstimate() {
        let engine = DiagnosticEngine()
        var state = engine.start(at: start)
        let probes = widePool()
        var count = 0

        while engine.termination(for: state, poolRemaining: probes.count - count, at: start) == nil {
            guard let probe = engine.selectNext(from: probes, state: state) else { break }
            let outcome: ProbeOutcome = probe.difficulty <= 1200 ? .correct : .incorrect
            state = engine.apply(answer(probe, outcome, at: start), to: state)
            count += 1
            #expect(engine.estimatedRemaining(for: state, at: start) >= 0)
        }
        #expect(engine.estimatedRemaining(for: state, at: start) == 0)
    }

    // MARK: - FR-DIA-04, "I don't know"

    @Test("“I don't know” scores as zero but is not a mistake")
    func dontKnowIsNotAMistake() {
        #expect(ProbeOutcome.dontKnow.score == 0)
        #expect(ProbeOutcome.incorrect.score == 0)
        // The distinction the whole diagnostic exists to make: absent knowledge and
        // mistaken knowledge need opposite remedies.
        #expect(!ProbeOutcome.dontKnow.isMistake)
        #expect(ProbeOutcome.incorrect.isMistake)
    }

    @Test("“I don't know” moves θ exactly as a wrong answer does")
    func dontKnowUpdatesAbility() {
        let engine = DiagnosticEngine()
        let state = engine.start(at: start)
        let probe = pool(concepts: [1], difficulties: [1200])[0]

        let wrong = engine.apply(answer(probe, .incorrect, at: start), to: state)
        let idk = engine.apply(answer(probe, .dontKnow, at: start), to: state)

        #expect(abs(wrong.theta - idk.theta) < 1e-9)
        #expect(abs(wrong.thetaSE - idk.thetaSE) < 1e-9)
    }

    @Test("Skipped confidence stays absent rather than becoming a zero")
    func confidenceIsOptional() {
        let response = DiagnosticResponse(probeID: 1, conceptID: 1, difficulty: 1200,
                                          outcome: .correct, latencySeconds: 5,
                                          confidence: nil, at: start)
        #expect(response.confidence == nil)
        // Out-of-range values clamp instead of corrupting the scale.
        #expect(DiagnosticResponse(probeID: 1, conceptID: 1, difficulty: 1200,
                                   outcome: .correct, latencySeconds: 5, confidence: 9,
                                   at: start).confidence == 5)
    }
}

@Suite("Placement")
struct PlacementTests {
    private let start = Date(timeIntervalSince1970: 1_767_225_600)
    private let engine = DiagnosticEngine()
    private let calculator = PlacementCalculator()

    /// 1 → 2 → 3, plus an isolated 4. Concept 3 is only reachable through 2.
    private func graph() -> ConceptGraph {
        let concepts = [
            Concept(id: 1, uuid: UUID(), skillID: 1, name: "Arrays", difficulty: .easy),
            Concept(id: 2, uuid: UUID(), skillID: 1, name: "Sorting", difficulty: .medium),
            Concept(id: 3, uuid: UUID(), skillID: 1, name: "Binary search", difficulty: .hard),
            Concept(id: 4, uuid: UUID(), skillID: 1, name: "Bit tricks", difficulty: .medium),
        ]
        return ConceptGraph(concepts: concepts, edges: [
            ConceptEdge(fromID: 1, toID: 2),
            ConceptEdge(fromID: 2, toID: 3),
        ])
    }

    private func respond(_ conceptID: Int64, _ outcome: ProbeOutcome, difficulty: Double = 1200,
                         id: Int64) -> DiagnosticResponse {
        DiagnosticResponse(probeID: id, conceptID: conceptID, difficulty: difficulty,
                           outcome: outcome, latencySeconds: 15, confidence: 3, at: start)
    }

    private func run(_ responses: [DiagnosticResponse]) -> DiagnosticEngine.State {
        var state = engine.start(at: start)
        for response in responses { state = engine.apply(response, to: state) }
        return state
    }

    // MARK: - FR-DIA-05

    @Test("Probed concepts are measured, unprobed ones are flagged as inferred")
    func testedVersusInferred() {
        let state = run([
            respond(1, .correct, difficulty: 900, id: 1),
            respond(1, .correct, difficulty: 1100, id: 2),
            respond(2, .incorrect, id: 3),
            respond(2, .dontKnow, id: 4),
        ])
        let placement = calculator.placement(state: state, termination: .precisionReached,
                                             graph: graph(), endedAt: start.addingTimeInterval(300))

        #expect(placement.entry(1)?.wasTested == true)
        #expect(placement.entry(1)?.mastery.isPropagated == false)

        // 3 sits downstream of the probed 2, so it is inferrable — and must say so.
        #expect(placement.entry(3)?.wasTested == false)
        #expect(placement.entry(3)?.mastery.isPropagated == true)
        #expect(placement.entry(3)?.reasoning.contains("Sorting") == true)

        // 4 has no probed prerequisite. Claiming anything about it would be invention.
        #expect(placement.entry(4)?.band == .unknown)
        #expect(placement.entry(4)?.mastery.score == 0)
    }

    @Test("An inferred estimate never exceeds the weakest measured prerequisite")
    func inferenceIsBoundedBelow() {
        let state = run([
            respond(1, .correct, difficulty: 900, id: 1),
            respond(2, .incorrect, id: 2),
            respond(2, .incorrect, id: 3),
        ])
        let placement = calculator.placement(state: state, termination: .precisionReached,
                                             graph: graph(), endedAt: start)

        let sorting = placement.entry(2)!.mastery.theta
        let binarySearch = placement.entry(3)!.mastery.theta
        // Being strong at arrays must not make the system confident about binary search.
        #expect(binarySearch <= sorting)
    }

    @Test("Inferred estimates carry a wider error band than measured ones")
    func inferenceIsLessCertain() {
        let state = run([
            respond(1, .correct, id: 1), respond(1, .correct, id: 2),
            respond(2, .correct, id: 3), respond(2, .correct, id: 4),
        ])
        let placement = calculator.placement(state: state, termination: .precisionReached,
                                             graph: graph(), endedAt: start)

        #expect(placement.entry(3)!.mastery.thetaSE > placement.entry(2)!.mastery.thetaSE)
        #expect(placement.entry(3)!.mastery.isReliable == false)
    }

    @Test("One unlucky answer does not strand a concept far from the placement")
    func perConceptShrinkage() {
        // Strong everywhere, one wrong answer on concept 4.
        var responses = (1...8).map { respond(1, .correct, difficulty: 1400, id: Int64($0)) }
        responses.append(respond(4, .incorrect, id: 20))

        let placement = calculator.placement(state: run(responses),
                                             termination: .precisionReached,
                                             graph: graph(), endedAt: start)
        let overall = placement.theta
        let concept4 = placement.entry(4)!.mastery.theta

        #expect(concept4 < overall)
        // Shrunk toward the overall estimate, not slammed to the floor — a bar the learner
        // knows is wrong is how a diagnostic loses its authority. The bound is roughly one
        // `conceptPriorSD`, which is exactly what that parameter is for.
        #expect(overall - concept4 < 220)
    }

    @Test("Bands are relative to the concept's own difficulty")
    func bandsUseConceptDifficulty() {
        // Identical evidence on an easy and a hard concept must not band the same.
        let state = run([
            respond(1, .correct, id: 1), respond(1, .correct, id: 2), respond(1, .correct, id: 3),
            respond(4, .correct, id: 4), respond(4, .correct, id: 5), respond(4, .correct, id: 6),
        ])
        let concepts = [
            Concept(id: 1, uuid: UUID(), skillID: 1, name: "Easy", difficulty: .easy),
            Concept(id: 4, uuid: UUID(), skillID: 1, name: "Expert", difficulty: .expert),
        ]
        let placement = calculator.placement(state: state, termination: .precisionReached,
                                             graph: ConceptGraph(concepts: concepts, edges: []),
                                             endedAt: start)

        #expect(placement.entry(1)?.band == .known)
        #expect(placement.entry(4)?.band != .known)
    }

    @Test("Reasoning separates “didn't know” from “got it wrong”")
    func reasoningNamesDontKnow() {
        let state = run([
            respond(2, .dontKnow, id: 1),
            respond(2, .incorrect, id: 2),
        ])
        let placement = calculator.placement(state: state, termination: .precisionReached,
                                             graph: graph(), endedAt: start)

        let reasoning = placement.entry(2)!.reasoning
        #expect(reasoning.contains("0/2 correct"))
        #expect(reasoning.contains("I don’t know"))
    }

    // MARK: - Starting point and provisional runs

    @Test("The starting point is unlocked and not already known")
    func startingPointIsReachable() {
        let state = run([
            respond(1, .correct, difficulty: 900, id: 1),
            respond(1, .correct, difficulty: 900, id: 2),
            respond(2, .incorrect, id: 3),
            respond(2, .incorrect, id: 4),
        ])
        let placement = calculator.placement(state: state, termination: .precisionReached,
                                             graph: graph(), endedAt: start)

        // Not 3: its prerequisite is unmet, and sending someone straight at the weakest
        // thing is how a plan fails in week one.
        #expect(placement.startingPointConceptID == 2)
    }

    @Test("A capped run is labelled provisional")
    func provisionalWhenCapped() {
        let state = run([respond(1, .correct, id: 1)])
        let graph = graph()

        #expect(calculator.placement(state: state, termination: .precisionReached,
                                     graph: graph, endedAt: start).isProvisional == false)
        for termination: DiagnosticEngine.Termination in [.probeLimit, .timeLimit, .poolExhausted] {
            #expect(calculator.placement(state: state, termination: termination,
                                         graph: graph, endedAt: start).isProvisional)
        }
    }

    @Test("Every concept in the graph appears exactly once")
    func everyConceptIsAccountedFor() {
        let placement = calculator.placement(state: run([respond(1, .correct, id: 1)]),
                                             termination: .probeLimit,
                                             graph: graph(), endedAt: start)
        #expect(placement.entries.count == 4)
        #expect(Set(placement.entries.map(\.conceptID)) == [1, 2, 3, 4])
    }

    @Test("A run with no responses at all still produces a usable, honest placement")
    func emptyRun() {
        let placement = calculator.placement(state: engine.start(at: start),
                                             termination: .poolExhausted,
                                             graph: graph(), endedAt: start)

        #expect(placement.probeCount == 0)
        #expect(placement.isProvisional)
        #expect(placement.entries.allSatisfy { $0.band == .unknown })
        #expect(placement.startingPointConceptID != nil)
    }
}
