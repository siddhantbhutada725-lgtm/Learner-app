import Testing
import Foundation
import GRDB
import LearningCore
import Persistence
import AIKit
import FeatureSession
@testable import AppShell

/// `FR-ITM-08`. Disputing a grade re-judges **what the learner wrote**.
///
/// This was broken and fixed without a test, because there was no way to write one: every
/// model-dependent path in `AppShellTests` died at routing before reaching the behaviour
/// under test. `AppEnvironment.temporary(factory:)` is the seam that makes it observable —
/// the whole point here is capturing the prompt that actually reached the model.
///
/// The bug it pins is worse than "the escalation did nothing". `dispute()` passed
/// `answer: ""`, and `FreeTextGrader` short-circuits an empty answer without calling a model
/// at all — it returns score 0 with "Nothing was submitted for this one." `dispute()` then
/// writes that over the attempt. So contesting a grade you thought was harsh **set your
/// score to zero and told you that you had submitted nothing**.
///
/// The first version of this suite asserted on the prompt text reaching the model and passed
/// even with the bug restored, because with an empty answer no model call is made and the
/// last recorded prompt was still the original grading. Asserting the *outcome* catches it.
@Suite("Dispute", .serialized)
@MainActor
struct DisputeTests {

    /// Records every prompt it is asked to complete, and answers with a fixed grade.
    private actor Recorder: ModelProvider {
        nonisolated let kind: ProviderKind = .ollama
        private(set) var prompts: [String] = []

        func availableModels() async throws -> [String] { ["local-model"] }
        func health() async -> ProviderHealth { ProviderHealth(isReachable: true) }

        func complete(_ request: CompletionRequest) async throws -> CompletionResponse {
            prompts.append(request.messages.map(\.content).joined(separator: "\n"))
            return CompletionResponse(
                text: #"{"score":0.9,"criteria":[],"feedback":"actually right"}"#,
                usage: TokenUsage(input: 10, output: 10), modelID: request.model)
        }
    }

    private struct RecordingFactory: ProviderFactory {
        let recorder: Recorder
        func provider(for model: ModelDescriptor) throws -> any ModelProvider { recorder }
    }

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

    /// A skill with one free-text item, so answering goes through the grader.
    private func harness() async throws -> (AppEnvironment, Recorder, Int64) {
        let recorder = Recorder()
        let environment = try AppEnvironment.temporary(
            factory: RecordingFactory(recorder: recorder))
        installPrompts(into: environment)

        // Both tiers point at the recorder, so escalation resolves rather than refusing.
        _ = try await environment.ai.catalogue.addProvider(.init(
            kind: .ollama, displayName: "Ollama",
            models: [.init(modelID: "local-model", tier: .local, contextTokens: 32_768)]))
        _ = try await environment.ai.catalogue.addProvider(.init(
            kind: .gemini, displayName: "Gemini", keychainRef: "k",
            models: [.init(modelID: "cloud-model", tier: .freeCloud, contextTokens: 128_000,
                           requestsPerMinute: 10, requestsPerDay: 250)]))

        let domains = try await environment.repository.domains()
        let skillID = try await environment.repository.createSkill(domainID: domains[0].id,
                                                                    name: "DSA")
        let conceptID = try await environment.repository.createConcept(
            skillID: skillID, name: "Arrays", summary: "about arrays")

        try await environment.itemRepository.insert((0..<8).map { index in
            ItemRepository.Draft(
                item: Item(id: 0, uuid: UUID(), skillID: skillID, kind: .shortAnswer,
                           difficulty: .medium, eloRating: 1100,
                           prompt: "Explain \(index)", answer: "the reference answer",
                           verification: .crossModel),
                conceptIDs: [conceptID])
        })
        return (environment, recorder, skillID)
    }

    /// Drives to the first free-text question and answers it in the learner's own words.
    private func answerFreeText(_ environment: AppEnvironment, _ text: String) async {
        for _ in 0..<30 {
            guard let stage = environment.session.screen?.stage else { return }
            if case .question = stage {
                await environment.session.answer(option: nil, text: text)
                return
            }
            if case .recap = stage { return }
            if case .unavailable = stage { return }
            await environment.session.advance()
        }
    }

    @Test("A dispute re-grades the learner's own words, not an empty string")
    func disputeSendsTheLearnerText() async throws {
        let (environment, recorder, skillID) = try await harness()
        defer { try? FileManager.default.removeItem(at: environment.paths.root) }

        let written = "a binary search halves the range each step, so it is logarithmic"
        await environment.session.start(skillID: skillID, minutes: 25, skillName: "DSA")
        await answerFreeText(environment, written)
        await environment.session.dispute()

        // Only grading calls carry a question; the earlier ones are item generation.
        let graded = await recorder.prompts.filter { $0.contains("THEIR ANSWER") }
        try #require(graded.count >= 2, "expected a grade and a re-grade, saw \(graded.count)")
        #expect(graded.allSatisfy { $0.contains(written) },
                "a grading call did not carry the learner's answer")
    }

    /// The regression in its exact original shape, asserted on what the learner ends up with.
    @Test("Disputing a grade never zeroes the attempt")
    func disputeDoesNotZeroTheAttempt() async throws {
        let (environment, _, skillID) = try await harness()
        defer { try? FileManager.default.removeItem(at: environment.paths.root) }

        await environment.session.start(skillID: skillID, minutes: 25, skillName: "DSA")
        await answerFreeText(environment, "my actual answer")
        await environment.session.dispute()

        let attempt = try await environment.database.read { db -> [String] in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT score, feedback_md FROM attempt ORDER BY id DESC LIMIT 1
                """) else { return [] }
            return ["\(row["score"] as Double? ?? -1)", row["feedback_md"] as String? ?? ""]
        }
        try #require(attempt.count == 2, "no attempt was recorded")

        #expect(Double(attempt[0]) ?? 0 > 0,
                "disputing set the score to \(attempt[0])")
        #expect(!attempt[1].contains("Nothing was submitted"),
                "the learner was told they submitted nothing after disputing")
    }
}
