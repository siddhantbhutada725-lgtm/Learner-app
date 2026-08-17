import Testing
import Foundation
import LearningCore
@testable import FeatureDiagnostic
@testable import FeaturePlan
@testable import FeatureChat
@testable import FeatureSkills

/// The M3 screens are verified through their models, the same way M1's and M2's are. The
/// pixels are not covered by any of this — see `CLAUDE.md`.

@Suite("S05 Diagnostic screen")
struct DiagnosticScreenModelTests {
    private let start = Date(timeIntervalSince1970: 1_767_225_600)
    private let engine = DiagnosticEngine()

    private func probe(_ id: Int64 = 1, conceptID: Int64 = 1) -> DiagnosticProbe {
        DiagnosticProbe(id: id, conceptID: conceptID, difficulty: 1200,
                        prompt: "Can another task enter the actor?",
                        options: ["No", "Yes", "Only on MainActor"], correctOption: 1)
    }

    private func graph() -> ConceptGraph {
        ConceptGraph(concepts: [
            Concept(id: 1, uuid: UUID(), skillID: 1, name: "Actors", difficulty: .easy),
            Concept(id: 2, uuid: UUID(), skillID: 1, name: "Reentrancy", difficulty: .hard),
        ], edges: [ConceptEdge(fromID: 1, toID: 2)])
    }

    @Test("The asking state carries the question, its number, and a rough remaining count")
    func askingState() {
        let state = engine.start(at: start)
        let model = DiagnosticScreenModel.asking(
            skillName: "Swift concurrency", probe: probe(), conceptName: "Actors",
            state: state, engine: engine, now: start)

        guard case .asking(let question) = model.phase else {
            Issue.record("expected asking"); return
        }
        #expect(question.number == 1)
        #expect(question.options.count == 3)
        #expect(question.prompt.contains("actor"))
        // "roughly N more", never a precise-looking countdown the run then fails to honour.
        #expect(question.remainingLabel.contains("roughly") || question.remainingLabel == "nearly done")
    }

    @Test("“I don't know” is part of the model, not a view-level afterthought")
    func dontKnowIsModelled() {
        let model = DiagnosticScreenModel(skillName: "X", phase: .preparing)
        #expect(model.dontKnowLabel == "I don't know")
        // The options list holds only the real choices; IDK is a separate outcome so it can
        // never be scored as a wrong answer by accident.
        let asking = DiagnosticScreenModel.asking(
            skillName: "X", probe: probe(), conceptName: "Actors",
            state: engine.start(at: start), engine: engine, now: start)
        // `guard ... else { return }` here, which passed the test without asserting
        // anything whenever the phase was not `.asking`. A skip that reports success is the
        // failure mode that hid a broken swift runtime for two milestones.
        guard case .asking(let question) = asking.phase else {
            Issue.record("expected .asking, got \(asking.phase)"); return
        }
        #expect(!question.options.contains { $0.text == "I don't know" })
    }

    @Test("Progress never goes backwards across a run")
    func progressIsMonotonic() {
        var state = engine.start(at: start)
        var previous = 0.0

        for index in 0..<12 {
            let candidate = DiagnosticProbe(id: Int64(index), conceptID: Int64(index % 3),
                                            difficulty: 1200, prompt: "q",
                                            options: ["a", "b"], correctOption: 0)
            let model = DiagnosticScreenModel.asking(
                skillName: "X", probe: candidate, conceptName: "C",
                state: state, engine: engine, now: start)
            guard case .asking(let question) = model.phase else { continue }

            #expect(question.progress >= previous)
            #expect(question.progress <= 1)
            previous = question.progress

            state = engine.apply(DiagnosticResponse(
                probeID: candidate.id, conceptID: candidate.conceptID, difficulty: 1200,
                outcome: index.isMultiple(of: 2) ? .correct : .incorrect,
                latencySeconds: 10, at: start), to: state)
        }
    }

    @Test("The result separates tested from inferred")
    func resultSeparatesTestedFromInferred() {
        var state = engine.start(at: start)
        for id in 1...3 {
            state = engine.apply(DiagnosticResponse(
                probeID: Int64(id), conceptID: 1, difficulty: 900, outcome: .correct,
                latencySeconds: 8, at: start), to: state)
        }
        let placement = PlacementCalculator().placement(
            state: state, termination: .precisionReached, graph: graph(),
            endedAt: start.addingTimeInterval(360))
        let model = DiagnosticScreenModel.finished(skillName: "Swift concurrency",
                                                   placement: placement, graph: graph())

        guard case .finished(let outcome) = model.phase else {
            Issue.record("expected finished"); return
        }
        // Actors was probed; Reentrancy was inferred from it. They must not appear together.
        let testedNames = (outcome.known + outcome.shaky + outcome.notMet).map(\.name)
        #expect(testedNames.contains("Actors"))
        #expect(!testedNames.contains("Reentrancy"))
        #expect(outcome.inferred.map(\.name) == ["Reentrancy"])
        #expect(outcome.inferred.allSatisfy { !$0.wasTested })
        #expect(outcome.headline.contains("6 min"))
        #expect(outcome.caveat == nil)
    }

    @Test("Every early termination gets a caveat that says what happened")
    func caveatsExplainTermination() {
        let state = engine.start(at: start)
        for termination: DiagnosticEngine.Termination in [.probeLimit, .timeLimit, .poolExhausted] {
            let placement = PlacementCalculator().placement(
                state: state, termination: termination, graph: graph(), endedAt: start)
            let model = DiagnosticScreenModel.finished(skillName: "X", placement: placement,
                                                       graph: graph())
            guard case .finished(let outcome) = model.phase else { continue }
            #expect(outcome.caveat?.isEmpty == false)
        }
    }
}

@Suite("S15 Plan screen")
struct PlanScreenModelTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }
    private let created = Timestamp(millis: 1_767_225_600_000)

    private func roadmap(generatedBy: String? = nil) -> Roadmap {
        Roadmap(id: 1, skillID: 1, generatedBy: generatedBy, rationale: "Arrays first.",
                createdAt: created)
    }

    private func days() -> [PlanDay] {
        (0..<14).map { offset in
            let key = DateKey(value: Int32(20_260_101 + offset))
            let isRest = offset % 7 == 6
            return PlanDay(
                id: Int64(offset + 1), dateKey: key,
                plannedMinutes: isRest ? 0 : 40,
                actualMinutes: 0,
                status: isRest ? .rest : (offset < 3 ? .missed : .planned),
                items: isRest ? [] : [
                    PlanItem(id: Int64(offset * 10 + 1), conceptID: 1, kind: .learn,
                             estimatedMinutes: 25, sortOrder: 0,
                             status: offset == 0 ? .done : .pending, title: "Arrays"),
                    PlanItem(id: Int64(offset * 10 + 2), conceptID: 1, kind: .practice,
                             estimatedMinutes: 15, sortOrder: 1, title: "Practice: Arrays"),
                ])
        }
    }

    @Test("Days group into weeks and today is marked exactly once")
    func groupsIntoWeeks() {
        let model = PlanScreenModel(skillName: "DSA", roadmap: roadmap(), days: days(),
                                    today: DateKey(value: 20_260_104), calendar: calendar)

        #expect(model.weeks.count == 2)
        #expect(model.weeks[0].days.count == 7)
        #expect(model.weeks.flatMap(\.days).filter(\.isToday).count == 1)
        #expect(model.today?.dateKey.value == 20_260_104)
    }

    @Test("Past and future are distinguished, and rest days hold nothing")
    func pastAndRest() {
        let model = PlanScreenModel(skillName: "DSA", roadmap: roadmap(), days: days(),
                                    today: DateKey(value: 20_260_104), calendar: calendar)
        let all = model.weeks.flatMap(\.days)

        #expect(all.filter(\.isPast).allSatisfy { $0.dateKey.value < 20_260_104 })
        #expect(all.filter(\.isRest).allSatisfy { $0.isEmpty })
        // A rest day owes nothing, so it counts as complete rather than dragging the bar down.
        #expect(all.filter(\.isRest).allSatisfy { $0.completion == 1 })
    }

    @Test("Drift is reported as information, not as a scold")
    func driftLabel() {
        let model = PlanScreenModel(skillName: "DSA", roadmap: roadmap(), days: days(),
                                    today: DateKey(value: 20_260_104), calendar: calendar)
        let drift = model.summary.driftLabel

        #expect(model.summary.missedDays == 3)
        #expect(drift?.contains("Regenerating") == true)
        // Information, not instruction: no "you should have".
        #expect(drift?.lowercased().contains("should") == false)
    }

    @Test("An on-track plan says nothing about drift")
    func noDriftWhenOnTrack() {
        let onTrack = days().map { day in
            PlanDay(id: day.id, dateKey: day.dateKey, plannedMinutes: day.plannedMinutes,
                    actualMinutes: day.plannedMinutes,
                    status: day.status == .missed ? .done : day.status, items: day.items)
        }
        let model = PlanScreenModel(skillName: "DSA", roadmap: roadmap(), days: onTrack,
                                    today: DateKey(value: 20_260_104), calendar: calendar)
        #expect(model.summary.driftLabel == nil)
    }

    @Test("Provenance distinguishes an ordered-by-model plan from an algorithmic one")
    func provenanceIsVisible() {
        let algorithmic = PlanScreenModel(skillName: "DSA", roadmap: roadmap(), days: days(),
                                          today: DateKey(value: 20_260_101), calendar: calendar)
        #expect(algorithmic.isAlgorithmic)
        #expect(algorithmic.provenance.contains("no model"))

        let byModel = PlanScreenModel(skillName: "DSA", roadmap: roadmap(generatedBy: "qwen3:8b"),
                                      days: days(), today: DateKey(value: 20_260_101),
                                      calendar: calendar)
        #expect(!byModel.isAlgorithmic)
        #expect(byModel.provenance.contains("qwen3:8b"))
    }

    @Test("Totals count every item exactly once")
    func totals() {
        let model = PlanScreenModel(skillName: "DSA", roadmap: roadmap(), days: days(),
                                    today: DateKey(value: 20_260_101), calendar: calendar)
        #expect(model.summary.totalItems == 24)     // 12 working days × 2
        #expect(model.summary.doneItems == 1)
        #expect(model.summary.totalMinutes == 12 * 40)
        #expect(model.summary.horizonDays == 14)
    }

    @Test("An empty plan doesn't crash or claim progress")
    func emptyPlan() {
        let model = PlanScreenModel(skillName: "DSA", roadmap: roadmap(), days: [],
                                    today: DateKey(value: 20_260_101), calendar: calendar)
        #expect(model.weeks.isEmpty)
        #expect(model.today == nil)
        #expect(model.summary.completion == 0)
    }
}

@Suite("S14 Chat screen")
struct ChatScreenModelTests {
    private let now = Date(timeIntervalSince1970: 1_767_225_600)

    private func context() -> ChatScreenModel.Context {
        .init(conceptID: 1, conceptName: "Actor reentrancy", skillName: "Swift concurrency",
              masteryScore: 42, isPropagated: false)
    }

    @Test("An anchored chat suggests concrete openings")
    func suggestions() {
        let model = ChatScreenModel(messages: [], context: context())
        #expect(model.suggestions.count == 3)
        #expect(model.suggestions.allSatisfy { $0.contains("Actor reentrancy") })
        #expect(model.placeholder == "Ask about Actor reentrancy")
    }

    @Test("An unanchored chat suggests nothing rather than something generic")
    func noContextNoSuggestions() {
        let model = ChatScreenModel(messages: [])
        #expect(model.suggestions.isEmpty)
        #expect(model.placeholder == "Ask anything")
    }

    @Test("An inferred mastery is hedged in the context chip")
    func propagatedContextIsHedged() {
        let measured = context()
        #expect(measured.detail.contains("42"))

        let inferred = ChatScreenModel.Context(
            conceptID: 1, conceptName: "X", skillName: "Y", masteryScore: 42,
            isPropagated: true)
        #expect(inferred.detail == "inferred, not tested")
    }

    @Test("Sending is blocked while a reply is pending or the tier is unavailable")
    func canSend() {
        #expect(ChatScreenModel(messages: []).canSend)
        #expect(!ChatScreenModel(messages: [], isAwaitingReply: true).canSend)
        #expect(!ChatScreenModel(messages: [], unavailableReason: "You're offline.").canSend)
    }

    @Test("A failure is a message in the transcript, not a disappearing alert")
    func failuresAreInTranscript() {
        let model = ChatScreenModel(messages: [
            .init(id: 1, role: .user, text: "hi", at: now),
            .init(id: 2, role: .failure, text: "Free-tier quota is used up.", at: now),
        ])
        #expect(model.messages.last?.role == .failure)
        #expect(model.messages.last?.isFromUser == false)
    }

    @Test("A degraded answer is labelled with the model that gave it")
    func degradedIsLabelled() {
        let message = ChatScreenModel.Message(
            id: 1, role: .assistant, text: "…", at: now,
            modelID: "llama3.2:1b", isDegraded: true)
        #expect(message.modelID == "llama3.2:1b")
        #expect(message.isDegraded)
    }
}

@Suite("S19 New Skill screen")
struct NewSkillModelTests {

    private func draft() -> ConceptGraphDraft {
        ConceptGraphNormalizer().normalize(
            concepts: [
                .init(name: "Arrays", summary: "Contiguous storage", difficulty: .easy),
                .init(name: "Sorting", summary: "Ordering", difficulty: .medium),
                .init(name: "arrays", summary: "duplicate"),
            ],
            edges: [.init(from: "Arrays", to: "Sorting")])
    }

    @Test("Generating is blocked until there's a description and a domain")
    func canGenerate() {
        #expect(!NewSkillModel().canGenerate)
        #expect(!NewSkillModel(description: "Swift concurrency").canGenerate)
        #expect(!NewSkillModel(description: "   ", domainID: 1).canGenerate)
        #expect(NewSkillModel(description: "Swift concurrency", domainID: 1).canGenerate)
    }

    @Test("The review lists concepts in teaching order with prerequisites resolved")
    func reviewOrder() {
        let review = NewSkillModel.review(draft(), modelID: "qwen3:8b", isDegraded: false)

        #expect(review.concepts.map(\.name) == ["Arrays", "Sorting"])
        #expect(review.concepts[0].prerequisites.isEmpty)
        #expect(review.concepts[1].prerequisites == ["Arrays"])
        #expect(review.edgeCount == 1)
    }

    @Test("Repairs made on the way in are surfaced, not swallowed")
    func repairsAreSurfaced() {
        let review = NewSkillModel.review(draft(), modelID: "qwen3:8b", isDegraded: false)

        #expect(!review.repairs.isEmpty)
        #expect(review.repairSummary?.contains("adjusted") == true)
        #expect(review.repairs.allSatisfy { !$0.isEmpty })
    }

    @Test("A degraded generation warns that it will need editing")
    func degradedProvenance() {
        let good = NewSkillModel.review(draft(), modelID: "gemini-2.0-flash", isDegraded: false)
        #expect(good.provenance.contains("gemini-2.0-flash"))
        #expect(!good.provenance.contains("expect to edit"))

        let degraded = NewSkillModel.review(draft(), modelID: "llama3.2:1b", isDegraded: true)
        #expect(degraded.provenance.contains("expect to edit"))
    }

    @Test("A seed-template graph says so rather than naming a model")
    func seedProvenance() {
        let review = NewSkillModel.review(draft(), modelID: nil, isDegraded: false)
        #expect(review.provenance.contains("seed template"))
    }

    @Test("Every proposed concept starts included")
    func startsIncluded() {
        let review = NewSkillModel.review(draft(), modelID: nil, isDegraded: false)
        #expect(review.includedCount == review.concepts.count)
        #expect(review.concepts.allSatisfy { !$0.isExcluded })
    }
}
