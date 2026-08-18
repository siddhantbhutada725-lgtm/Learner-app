import Testing
import Foundation
import GRDB
import LearningCore
import Persistence
import AIKit
import FeatureSession
@testable import AppShell

/// `FR-MIS-01` end to end, through the real composition root.
///
/// The capability, the heuristic and the repository are all unit-tested elsewhere. **What is
/// not tested anywhere else is that answering a question wrong causes any of them to run** —
/// which is the exact failure this repo has now shipped four times: a thing built, tested,
/// and called from nowhere. So these assertions read the `mistake` table after driving
/// `SessionStore` the way the UI does, and unwiring `onWrongAnswer` fails them.
@Suite("Mistake classification (integration)", .serialized)
@MainActor
struct MistakeClassificationTests {

    /// Answers with a fixed, well-formed classification, and counts how often it was asked.
    private actor Classifier: ModelProvider {
        nonisolated let kind: ProviderKind = .ollama
        private(set) var calls = 0
        /// Every prompt it saw. What reaches the model is the thing under test for
        /// injection — a slot rendered from the wrong source looks identical outside.
        private(set) var sawPrompts: [String] = []

        func availableModels() async throws -> [String] { ["local-model"] }
        func health() async -> ProviderHealth { ProviderHealth(isReachable: true) }

        func complete(_ request: CompletionRequest) async throws -> CompletionResponse {
            calls += 1
            sawPrompts.append(request.messages.map(\.content).joined(separator: "\n"))
            return CompletionResponse(
                text: #"{"category":"misread","summary":"answered the average case when the question asked for the worst","why":"read past the word worst"}"#,
                usage: TokenUsage(input: 10, output: 10), modelID: request.model)
        }
    }

    private struct Factory: ProviderFactory {
        let classifier: Classifier
        func provider(for model: ModelDescriptor) throws -> any ModelProvider { classifier }
    }

    private struct Harness {
        let environment: AppEnvironment
        let classifier: Classifier
        let skillID: Int64
        @MainActor func cleanUp() {
            try? FileManager.default.removeItem(at: environment.paths.root)
        }
    }

    private func harness(itemsPerConcept: Int = 6) async throws -> Harness {
        let classifier = Classifier()
        let environment = try AppEnvironment.temporary(factory: Factory(classifier: classifier))
        installPrompts(into: environment)

        // A temporary environment has an empty catalogue, so routing has nothing to resolve
        // and every call fails before reaching the classifier.
        _ = try await environment.ai.catalogue.addProvider(.init(
            kind: .ollama, displayName: "Ollama",
            models: [.init(modelID: "local-model", tier: .local, contextTokens: 32_768)]))

        let domains = try await environment.repository.domains()
        let skillID = try await environment.repository.createSkill(domainID: domains[0].id,
                                                                   name: "DSA")
        var conceptIDs: [Int64] = []
        for name in ["Arrays", "Sorting"] {
            conceptIDs.append(try await environment.repository.createConcept(
                skillID: skillID, name: name, summary: "about \(name)"))
        }

        var drafts: [ItemRepository.Draft] = []
        for conceptID in conceptIDs {
            for index in 0..<itemsPerConcept {
                drafts.append(ItemRepository.Draft(
                    item: Item(id: 0, uuid: UUID(), skillID: skillID, kind: .mcq,
                               difficulty: .medium, eloRating: 1000 + Double(index) * 60,
                               prompt: "Question \(conceptID)-\(index)",
                               explanation: "because", verification: .crossModel),
                    options: [ItemOption(sortOrder: 0, body: "right", isCorrect: true),
                              ItemOption(sortOrder: 1, body: "wrong",
                                         rationale: "a tempting mistake")],
                    conceptIDs: [conceptID]))
            }
        }
        try await environment.itemRepository.insert(drafts)

        // The composition root does this at launch. Without it every queued job is marked
        // dead on the first drain for want of a handler.
        await environment.classification.register()
        return Harness(environment: environment, classifier: classifier, skillID: skillID)
    }

    /// `AppEnvironment` resolves bundled prompts from `Bundle.main`, which under a test
    /// runner is the runner. Without this the capability fails while *loading the prompt*
    /// rather than while classifying, and the assertions pass for the wrong reason.
    private func installPrompts(into environment: AppEnvironment) {
        let source = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "prompts/capabilities")
        let destination = environment.paths.prompts
        try? FileManager.default.createDirectory(at: destination,
                                                 withIntermediateDirectories: true)
        for file in (try? FileManager.default.contentsOfDirectory(atPath: source.path)) ?? [] {
            try? FileManager.default.copyItem(at: source.appending(path: file),
                                              to: destination.appending(path: file))
        }
    }

    private func toFirstQuestion(_ h: Harness) async {
        while case .learn? = h.environment.session.screen?.stage {
            await h.environment.session.advance()
        }
    }

    @discardableResult
    private func answer(_ h: Harness, correct: Bool) async -> Bool {
        guard case .question(let question)? = h.environment.session.screen?.stage
        else { return false }
        let option = question.options.first { correct ? $0.body == "right" : $0.body == "wrong" }
        await h.environment.session.answer(option: option?.id, text: "my answer")
        return true
    }

    private func mistakeRows(_ h: Harness) async throws -> [(category: String, by: String?)] {
        try await h.environment.database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT category, classified_by FROM mistake ORDER BY id
                """).map { (category: $0["category"], by: $0["classified_by"]) }
        }
    }

    private func queuedClassifications(_ h: Harness) async throws -> Int {
        try await h.environment.database.read { db in
            try Int.fetchOne(db, sql:
                "SELECT COUNT(*) FROM ai_job WHERE capability = 'classify_mistake'") ?? 0
        }
    }

    // MARK: -

    @Test("A wrong answer produces a classified mistake")
    func wrongAnswerIsClassified() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        await toFirstQuestion(h)
        await answer(h, correct: false)
        await h.environment.classification.awaitDrain()

        let rows = try await mistakeRows(h)
        #expect(rows.count == 1)
        #expect(rows.first?.category == "misread")
        #expect(rows.first?.by == "local-model")
    }

    /// S08 is built from the ledger, so the screen and the wiring have to be checked
    /// together: a store that reads an empty table looks identical to one that is not wired.
    @Test("S08 shows the mistake the session just recorded, and counts what was left out")
    func screenReflectsTheLedger() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        await toFirstQuestion(h)
        await answer(h, correct: false)
        await h.environment.classification.awaitDrain()

        await h.environment.mistakes.load()
        let screen = h.environment.mistakes.screen
        #expect(screen?.recent.count == 1)
        #expect(screen?.recent.first?.category == .misread)
        // A model read this one, so it must not be marked as inferred from timing.
        #expect(screen?.recent.first?.isApproximate == false)
        #expect(screen?.unclassifiedCount == 0)
        // No vectoriser yet, so an empty PATTERNS section must say why (ADR-024).
        #expect(screen?.clusteringUnavailable != nil)
    }

    /// The count that stops S08 reading as a complete record of your errors.
    @Test("A wrong answer that could not be categorised is counted, not silently dropped")
    func unclassifiedIsCounted() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        await toFirstQuestion(h)
        await answer(h, correct: false)
        // Drained *without* registering, so the job cannot produce a row — standing in for
        // the classifier declining, which is the common outcome on this machine.
        await h.environment.mistakes.load()

        let screen = h.environment.mistakes.screen
        #expect(screen?.recent.isEmpty == true)
        #expect(screen?.unclassifiedCount == 1)
        #expect(screen?.unclassifiedNotice != nil)
        #expect(screen?.isEmpty == false)
    }

    /// S09 is the first thing in the app that calls `RemediationPolicy`. The policy has
    /// shipped with its own tests since the M6 domain landed and nothing consumed it — so
    /// the assertion that matters is that opening a pattern actually produces its decision.
    @Test("S09 decides what to do about a pattern, through the shipped policy")
    func patternDetailUsesTheRemediationPolicy() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        await toFirstQuestion(h)
        await answer(h, correct: false)
        await h.environment.classification.awaitDrain()

        let mistakes = try await h.environment.mistakeRepository.mistakes()
        let patternID = try await h.environment.mistakeRepository.upsertPattern(
            MistakePattern(id: 0, uuid: UUID(), skillID: h.skillID,
                           label: "Answers a different question than the one asked",
                           category: .misread, firstSeenAt: Timestamp(millis: 0),
                           lastSeenAt: Timestamp(millis: 0)),
            memberIDs: mistakes.map(\.id))

        await h.environment.mistakes.loadPattern(id: patternID)
        let detail = h.environment.mistakes.patternDetail
        #expect(detail?.label == "Answers a different question than the one asked")
        #expect(detail?.instances.count == 1)
        // `misread` needs re-teaching and one occurrence is under the threshold, so the
        // honest answer is to do nothing yet — not a drill button.
        #expect(detail?.remedy.kind == .leaveAlone)
        #expect(detail?.remedy.actionLabel == nil)
        #expect(detail?.hasDirection == false)
    }

    @Test("Opening a pattern that is gone clears the screen rather than showing a stale one")
    func missingPatternClears() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.mistakes.loadPattern(id: 999)
        #expect(h.environment.mistakes.patternDetail == nil)
    }

    /// S11 is the first caller `LearnerModelPolicy` has ever had. The policy shipped with
    /// the M6 domain — decay, the injection threshold and budget, the exploration rate — and
    /// nothing consumed it, exactly as `RemediationPolicy` had not before S09.
    @Test("S11 splits beliefs by what the policy would actually act on")
    func learnerModelUsesThePolicy() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let repository = h.environment.mistakeRepository

        try await repository.upsertTrait(
            LearnerTrait(key: "prefers_analogies", value: .bool(true), confidence: 0.8,
                         source: .observed, firstSeenAt: Timestamp(millis: 0),
                         updatedAt: Timestamp(h.environment.clock.now)),
            evidence: .init(note: "asked for one three sessions running", delta: 0.1))
        try await repository.upsertTrait(
            LearnerTrait(key: "weekend_sessions_abandoned", value: .bool(true),
                         confidence: 0.2, source: .inferred,
                         firstSeenAt: Timestamp(millis: 0),
                         updatedAt: Timestamp(h.environment.clock.now)),
            evidence: .init(note: "two of three ended early", delta: 0.05))

        await h.environment.learnerModel.load()
        let screen = h.environment.learnerModel.screen

        // 0.8 clears the 0.5 threshold; 0.2 does not. The split is the policy's, not a
        // filter re-derived on the screen.
        #expect(screen?.inUse.map(\.name) == ["Prefers analogies"])
        #expect(screen?.belowThreshold.map(\.name) == ["Weekend sessions abandoned"])
        // `FR-LMD-02`: every belief arrives with its evidence, and the row shows it.
        #expect(screen?.inUse.first?.latestEvidence == "asked for one three sessions running")
        // `prefers_analogies` is a teaching belief, so it acts and the row says how.
        #expect(screen?.inUse.first?.use == .prompt)
        #expect(screen?.inUse.first?.useLabel == "shapes how questions are written")
        // Something here acts, so there is no blanket "none of this is used" caveat.
        #expect(screen?.injectionUnavailable == nil)
    }

    /// `FR-LMD-04`. Pinning is the learner asserting something, and forgetting what someone
    /// told you because they did not repeat it is not decay.
    @Test("Pinning a belief records why, because FR-LMD-02 has no exceptions")
    func pinningIsItselfEvidence() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let repository = h.environment.mistakeRepository

        let traitID = try await repository.upsertTrait(
            LearnerTrait(key: "peak_hour", value: .int(21), confidence: 0.6,
                         source: .observed, firstSeenAt: Timestamp(millis: 0),
                         updatedAt: Timestamp(h.environment.clock.now)),
            evidence: .init(note: "measured over 40 sessions", delta: 0.2))

        await h.environment.learnerModel.setPinned(traitID: traitID, true)

        let evidence = try await repository.evidence(traitID: traitID)
        #expect(evidence.count == 2)
        #expect(evidence.contains { $0.note == "you pinned this" })
        #expect(try await repository.traits().first { $0.id == traitID }?.isPinned == true)
    }

    @Test("Deleting a belief removes it from the screen")
    func forgettingABelief() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let traitID = try await h.environment.mistakeRepository.upsertTrait(
            LearnerTrait(key: "prefers_analogies", value: .bool(true), confidence: 0.8,
                         source: .observed, firstSeenAt: Timestamp(millis: 0),
                         updatedAt: Timestamp(h.environment.clock.now)),
            evidence: .init(note: "asked for one", delta: 0.1))

        await h.environment.learnerModel.load()
        #expect(h.environment.learnerModel.screen?.all.count == 1)

        await h.environment.learnerModel.forget(traitID: traitID)
        #expect(h.environment.learnerModel.screen?.isEmpty == true)
    }

    /// Attempts for mistakes to hang off. `mistake.attempt_id` cascades from `attempt`, so
    /// a mistake without one is refused by the schema — which is the rule working.
    private func seedAttempts(_ h: Harness, _ count: Int) async throws {
        try await h.environment.database.write { db in
            let itemID = try Int64.fetchOne(db, sql: "SELECT MIN(id) FROM item")!
            for index in 1...count {
                try db.execute(sql: """
                    INSERT INTO attempt (id, uuid, item_id, started_at, submitted_at,
                                         latency_ms, is_correct, score, created_at)
                    VALUES (?, ?, ?, 0, 0, 900, 0, 0, 0)
                    """, arguments: [index, "seeded-\(index)", itemID])
            }
        }
    }

    /// **The wiring, not the renderer.** `TraitInjectionTests` calls the generator directly,
    /// so it cannot notice if `SessionStore` never passes anything — the bug this repo has
    /// shipped five times. This starts a session with an empty pool, which forces generation
    /// through the real path, and asserts the belief reached the prompt.
    @Test("A belief reaches the prompt the session actually sends")
    func traitsReachGenerationThroughTheSession() async throws {
        // No items, so starting a session must generate them.
        let h = try await harness(itemsPerConcept: 0); defer { h.cleanUp() }
        try await h.environment.mistakeRepository.upsertTrait(
            LearnerTrait(key: "prefers_analogies", value: .bool(true), confidence: 0.8,
                         source: .observed, firstSeenAt: Timestamp(millis: 0),
                         updatedAt: Timestamp(h.environment.clock.now)),
            evidence: .init(note: "asked for one three sessions running", delta: 0.2))

        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")

        let prompts = await h.classifier.sawPrompts
        guard let generation = prompts.first(where: { $0.contains("ABOUT THEM") }) else {
            Issue.record("no generation prompt was sent"); return
        }
        #expect(generation.contains("Prefers analogies"))
        #expect(!generation.contains("(nothing established yet)"))
    }

    /// **The other half of what the learner model is for.** A belief about session length
    /// is not a teaching instruction, so it never reaches a prompt — it changes what Today
    /// offers instead. Without this assertion the trait is recorded, displayed, and inert.
    @Test("A session-length belief changes the length Today offers")
    func sessionLengthTraitChangesTheOffer() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let skills = try await h.environment.repository.skills()

        await h.environment.session.loadToday(skills: skills)
        #expect(h.environment.session.today?.primary?.minutes == 25)

        try await h.environment.mistakeRepository.upsertTrait(
            LearnerTrait(key: "comfortable_session_length", value: .int(40),
                         confidence: 0.8, source: .observed,
                         firstSeenAt: Timestamp(millis: 0),
                         updatedAt: Timestamp(h.environment.clock.now)),
            evidence: .init(note: "sessions you finished ran about 40 minutes", delta: 0.2))

        await h.environment.session.loadToday(skills: skills)
        #expect(h.environment.session.today?.primary?.minutes == 40)
    }

    /// A measurement with an arithmetic bug behind it must not be able to offer a
    /// four-minute or a four-hour session. The clamp keeps a wrong belief embarrassing
    /// rather than harmful.
    @Test("An implausible session-length belief is clamped, not obeyed")
    func sessionLengthIsClamped() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let skills = try await h.environment.repository.skills()

        for (stored, expected) in [(Int64(300), 60), (Int64(2), 10)] {
            try await h.environment.mistakeRepository.upsertTrait(
                LearnerTrait(key: "comfortable_session_length", value: .int(stored),
                             confidence: 0.8, source: .observed,
                             firstSeenAt: Timestamp(millis: 0),
                             updatedAt: Timestamp(h.environment.clock.now)),
                evidence: .init(note: "measured", delta: 0.1))
            await h.environment.session.loadToday(skills: skills)
            #expect(h.environment.session.today?.primary?.minutes == expected)
        }
    }

    /// A belief below the threshold is held, not acted on — the same line S11 draws.
    @Test("An unconfident session-length belief does not change the offer")
    func unconfidentLengthIsNotActedOn() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let skills = try await h.environment.repository.skills()

        try await h.environment.mistakeRepository.upsertTrait(
            LearnerTrait(key: "comfortable_session_length", value: .int(45),
                         confidence: 0.3, source: .observed,
                         firstSeenAt: Timestamp(millis: 0),
                         updatedAt: Timestamp(h.environment.clock.now)),
            evidence: .init(note: "early days", delta: 0.1))

        await h.environment.session.loadToday(skills: skills)
        #expect(h.environment.session.today?.primary?.minutes == 25)
    }

    // MARK: - Trait extraction

    /// Seeds sessions and attempts directly: the extractor's thresholds need more history
    /// than a test can produce by playing the loop, which is the point of them.
    private func seedHistory(_ h: Harness, completed: [Int], abandoned: [Int],
                             lateDrop: Bool) async throws {
        try await h.environment.database.write { db in
            let itemID = try Int64.fetchOne(db, sql: "SELECT MIN(id) FROM item")!
            var sessionID: Int64 = 100
            var attemptID: Int64 = 100

            for (state, lengths) in [("completed", completed), ("abandoned", abandoned)] {
                for minutes in lengths {
                    sessionID += 1
                    try db.execute(sql: """
                        INSERT INTO session (id, uuid, skill_id, kind, started_at, ended_at,
                                             focus_seconds, state, created_at, updated_at)
                        VALUES (?, ?, 1, 'study', 0, 0, ?, ?, 0, 0)
                        """, arguments: [sessionID, "s\(sessionID)", minutes * 60, state])

                    // Nine attempts per session so the thirds are well defined.
                    for position in 0..<9 {
                        attemptID += 1
                        let isLate = position >= 6
                        let correct = lateDrop && isLate ? (position % 3 == 0) : true
                        try db.execute(sql: """
                            INSERT INTO attempt (id, uuid, item_id, session_id, started_at,
                                                 submitted_at, latency_ms, is_correct, score,
                                                 created_at)
                            VALUES (?, ?, ?, ?, 0, ?, 900, ?, ?, 0)
                            """, arguments: [attemptID, "a\(attemptID)", itemID, sessionID,
                                             position * 1000, correct ? 1 : 0,
                                             correct ? 1 : 0])
                    }
                }
            }
        }
    }

    /// `FR-LMD-01` end to end. Until this existed nothing wrote a `learner_trait` row, so
    /// S11 was structurally empty however much the app was used.
    @Test("Enough history produces a belief, and it reaches S11 with its evidence")
    func observationProducesTraits() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        try await seedHistory(h, completed: [25, 24, 26, 25, 23],
                              abandoned: [45, 50, 42, 48], lateDrop: true)

        let written = await h.environment.learnerModel.observe()
        #expect(written > 0)

        await h.environment.learnerModel.load()
        let screen = h.environment.learnerModel.screen
        #expect(screen?.isEmpty == false)

        guard let length = screen?.all.first(where: { $0.name == "Comfortable session length" })
        else { Issue.record("expected a session-length belief"); return }
        // `FR-LMD-02`: the evidence is stored with it and shown on the row.
        #expect(length.latestEvidence?.contains("25 minutes") == true)
        #expect(length.source == .observed)
        // A brand-new belief starts at the policy's default rather than arriving confident.
        #expect(length.confidence <= 0.35)
    }

    /// Thresholds exist because with one user, small samples are the normal case for months
    /// — and S11 shows every belief the app holds.
    @Test("Thin history produces no beliefs at all")
    func thinHistoryProducesNothing() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        try await seedHistory(h, completed: [25, 24], abandoned: [45], lateDrop: false)

        #expect(await h.environment.learnerModel.observe() == 0)
        await h.environment.learnerModel.load()
        #expect(h.environment.learnerModel.screen?.isEmpty == true)
    }

    /// The same rule `FR-MIS-08` applies to mistake categories: someone who corrected a
    /// belief about themselves should not have to correct it again after the next session.
    @Test("A belief the learner edited is never overwritten by observation")
    func userEditedBeliefsSurviveObservation() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        try await seedHistory(h, completed: [25, 24, 26, 25, 23],
                              abandoned: [45, 50, 42, 48], lateDrop: false)

        try await h.environment.mistakeRepository.upsertTrait(
            LearnerTrait(key: "comfortable_session_length", value: .int(50),
                         confidence: 0.9, source: .userEdited,
                         firstSeenAt: Timestamp(millis: 0),
                         updatedAt: Timestamp(h.environment.clock.now)),
            evidence: .init(note: "you told me 50 minutes", delta: 0.5))

        await h.environment.learnerModel.observe()

        let stored = try await h.environment.mistakeRepository.traits()
            .first { $0.key == "comfortable_session_length" }
        #expect(stored?.value == .int(50))
        #expect(stored?.source == .userEdited)
    }

    /// **The wiring, not the extractor.** Every other trait test calls `observe()` directly,
    /// so none of them notices if nothing ever calls it — which is the bug this repo has
    /// shipped five times. This plays a real session to its recap and asserts a belief
    /// appeared, so deleting the call from `onSessionCompleted` fails here.
    @Test("Finishing a session is what produces beliefs, not a test calling observe()")
    func sessionCompletionTriggersObservation() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        // History that clears the extractor's thresholds, but no traits written yet.
        try await seedHistory(h, completed: [25, 24, 26, 25, 23],
                              abandoned: [45, 50, 42, 48], lateDrop: false)
        #expect(try await h.environment.mistakeRepository.traits().isEmpty)

        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        for _ in 0..<40 {
            switch h.environment.session.screen?.stage {
            case .question: await answer(h, correct: true)
            case .learn, .feedback, .preparing, .code: await h.environment.session.advance()
            case .recap, .unavailable, .none: break
            }
            if case .recap? = h.environment.session.screen?.stage { break }
        }
        guard case .recap? = h.environment.session.screen?.stage else {
            Issue.record("expected the session to reach its recap"); return
        }
        // `onSessionCompleted` is deliberately not awaited before the recap renders — card
        // generation takes minutes on a local model. This is the seam that exists for tests.
        await h.environment.session.awaitCardGeneration()

        let traits = try await h.environment.mistakeRepository.traits()
        #expect(!traits.isEmpty)
        #expect(traits.contains { $0.key == "comfortable_session_length" })
    }

    // MARK: - Clustering

    /// `FR-MIS-04` end to end: two mistakes describing one misunderstanding become a
    /// pattern, and that pattern is what S08 and S09 read.
    @Test("Two mistakes describing the same misunderstanding become one pattern")
    func clusteringProducesAPattern() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        try await seedAttempts(h, 3)
        let repository = h.environment.mistakeRepository
        for (index, summary) in [
            "confused O(n log n) with O(n) when counting the merge step",
            "mixed up O(n) and O(n log n) while counting merge work",
        ].enumerated() {
            try await repository.record(Mistake(
                id: 0, uuid: UUID(), attemptID: Int64(index + 1), conceptID: 1,
                skillID: h.skillID, category: .conceptual, summary: summary,
                classifiedBy: "qwen3:8b"))
        }

        let written = await h.environment.classification.clusterPatterns()
        #expect(written == 1)

        await h.environment.mistakes.load()
        let screen = h.environment.mistakes.screen
        #expect(screen?.patterns.count == 1)
        #expect(screen?.patterns.first?.occurrences == 2)
        // Two occurrences is far under `FR-MIS-06`'s five, so no direction may be claimed.
        #expect(screen?.patterns.first?.hasDirection == false)
        #expect(screen?.clusteringUnavailable == nil)
    }

    /// The finding that changed the design. Heuristic summaries are near-identical text for
    /// unrelated mistakes, so clustering them would build one confident, fabricated pattern.
    @Test("Mistakes no model read are never clustered, however alike their text")
    func heuristicMistakesAreNotClustered() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        try await seedAttempts(h, 3)
        let repository = h.environment.mistakeRepository
        for (index, summary) in [
            "Answered in 6s, faster than your 45s median, marked 5/5 confident.",
            "Answered in 8s, faster than your 40s median, marked 5/5 confident.",
            "Answered in 12s, faster than your 60s median, marked 5/5 confident.",
        ].enumerated() {
            try await repository.record(Mistake(
                id: 0, uuid: UUID(), attemptID: Int64(index + 1), conceptID: 1,
                skillID: h.skillID, category: .careless, summary: summary,
                classifiedBy: "heuristic"))
        }

        #expect(await h.environment.classification.clusterPatterns() == 0)

        await h.environment.mistakes.load()
        let screen = h.environment.mistakes.screen
        #expect(screen?.patterns.isEmpty == true)
        // And the screen says why, rather than implying nothing has repeated.
        #expect(screen?.clusteringUnavailable?.contains("no description of the mistake") == true)
    }

    /// Different misunderstandings must stay apart even inside one category — the only
    /// comparison the clusterer ever makes.
    @Test("Different misunderstandings in one category do not merge")
    func differentMistakesStayApart() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        try await seedAttempts(h, 3)
        let repository = h.environment.mistakeRepository
        for (index, summary) in [
            "thought a hash table lookup is O(1) in the worst case",
            "assumed BFS explores the smallest edge weight first",
        ].enumerated() {
            try await repository.record(Mistake(
                id: 0, uuid: UUID(), attemptID: Int64(index + 1), conceptID: 1,
                skillID: h.skillID, category: .conceptual, summary: summary,
                classifiedBy: "qwen3:8b"))
        }
        #expect(await h.environment.classification.clusterPatterns() == 0)
    }

    /// **A pattern has to be able to grow.** Clustering only the unassigned mistakes meant
    /// the third instance arrived alone, never reached `minimumMembers`, and sat unassigned
    /// forever while its pattern stayed frozen at two. Found because the idempotency
    /// mutation below did not fail: the second run had nothing to do, so it proved nothing.
    @Test("A third instance joins the existing pattern instead of being stranded")
    func patternsGrow() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        try await seedAttempts(h, 3)
        let repository = h.environment.mistakeRepository

        func record(_ attemptID: Int64, _ summary: String) async throws {
            try await repository.record(Mistake(
                id: 0, uuid: UUID(), attemptID: attemptID, conceptID: 1, skillID: h.skillID,
                category: .procedural, summary: summary, classifiedBy: "qwen3:8b"))
        }
        try await record(1, "used <= where the loop should stop one before the end")
        try await record(2, "used <= in the loop bound so it ran one past the end")
        await h.environment.classification.clusterPatterns()
        #expect(try await repository.patterns().first?.occurrences == 2)

        try await record(3, "used <= in the loop bound and it ran one past the end again")
        await h.environment.classification.clusterPatterns()

        let patterns = try await repository.patterns()
        // One pattern, now of three — not two patterns, and not a stranded third mistake.
        #expect(patterns.count == 1)
        #expect(patterns.first?.occurrences == 3)
        #expect(try await repository.unclustered().isEmpty)
    }

    /// Re-running must converge. A fresh uuid per run would mint a new pattern every drain
    /// and leave the old ones behind with stale counts — S08's numbers would climb without
    /// anyone making a new mistake.
    @Test("Clustering twice updates one pattern rather than minting a second")
    func clusteringIsIdempotent() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        try await seedAttempts(h, 3)
        let repository = h.environment.mistakeRepository
        for (index, summary) in [
            "used <= where the loop should stop one before the end",
            "used <= in the loop bound so it ran one past the end",
        ].enumerated() {
            try await repository.record(Mistake(
                id: 0, uuid: UUID(), attemptID: Int64(index + 1), conceptID: 1,
                skillID: h.skillID, category: .procedural, summary: summary,
                classifiedBy: "qwen3:8b"))
        }

        await h.environment.classification.clusterPatterns()
        // Members are already assigned, so a second run has nothing unclustered to work on
        // and the first pattern must survive unchanged.
        await h.environment.classification.clusterPatterns()

        let patterns = try await repository.patterns()
        #expect(patterns.count == 1)
        #expect(patterns.first?.occurrences == 2)
    }

    @Test("A correct answer is not filed as a mistake")
    func correctAnswerFilesNothing() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        await toFirstQuestion(h)
        await answer(h, correct: true)
        await h.environment.classification.awaitDrain()

        #expect(try await mistakeRows(h).isEmpty)
        // Not `classifier.calls == 0`: the scripted factory serves every capability, so a
        // call count also picks up item generation and would pass for the wrong reason.
        // The claim is that nothing was *queued for classification*.
        #expect(try await queuedClassifications(h) == 0)
    }

    /// The bug the drain handle was hiding. The obvious guard — start a drain only when the
    /// task is nil or cancelled — never becomes true again after one completes, so wrong
    /// answers made later in a session were queued and then never worked.
    @Test("Wrong answers later in a session are classified too, not just the first")
    func laterWrongAnswersAreAlsoClassified() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")

        var wrong = 0
        for _ in 0..<12 {
            switch h.environment.session.screen?.stage {
            case .question:
                await answer(h, correct: false)
                wrong += 1
                // Drain between answers, exactly as the app does after each one.
                await h.environment.classification.awaitDrain()
            case .learn, .feedback:
                await h.environment.session.advance()
            default:
                break
            }
            if wrong == 3 { break }
        }
        await h.environment.classification.awaitDrain()

        #expect(wrong == 3)
        #expect(try await mistakeRows(h).count == 3)
    }

    /// One interpretation per attempt, enforced by the idempotency key and the unique index
    /// together. A re-drain must not file a second reading of the same wrong answer.
    @Test("Draining twice does not file the same mistake twice")
    func drainingTwiceIsIdempotent() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        await toFirstQuestion(h)
        await answer(h, correct: false)
        await h.environment.classification.awaitDrain()

        h.environment.classification.drainInBackground()
        await h.environment.classification.awaitDrain()

        #expect(try await mistakeRows(h).count == 1)
    }

    /// The classification must not be on the path to the screen. If it were, a 6.6 s p50
    /// would sit between answering and seeing the explanation.
    @Test("Feedback is on screen before the classifier has been asked anything")
    func classificationNeverBlocksTheLoop() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        await toFirstQuestion(h)
        await answer(h, correct: false)

        // Feedback is up, and the job is queued rather than done.
        guard case .feedback? = h.environment.session.screen?.stage else {
            Issue.record("expected feedback immediately after answering"); return
        }
        #expect(try await queuedClassifications(h) == 1)
    }
}
