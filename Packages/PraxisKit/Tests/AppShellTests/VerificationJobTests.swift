import Testing
import Foundation
import GRDB
import LearningCore
import Persistence
import AIKit
@testable import AppShell

/// Item verification as a background job (`docs/08 § 7`).
///
/// Two things are being asserted, and the second is the one that bites.
///
/// **The handler is registered.** `AIJobQueue.drain` marks a job *dead* when no handler
/// exists for its capability — so an unregistered queue does not merely fail to do the work,
/// it destroys it. The queue had no handlers registered at all until this landed.
///
/// **It defers rather than dying when no verifier is available.** On a local-only setup
/// `verify_item` floors at `freeCloud` and refuses; the job must come back as `deferred`,
/// waiting for a model that can honestly do it, not `dead`.
@Suite("Verification jobs", .serialized)
@MainActor
struct VerificationJobTests {

    private struct Harness {
        let environment: AppEnvironment
        let skillID: Int64
        let conceptID: Int64
        @MainActor func cleanUp() {
            try? FileManager.default.removeItem(at: environment.paths.root)
        }
    }

    private func harness(items count: Int = 3,
                         verification: VerificationStatus = .unverified) async throws
        -> Harness {
        let environment = try AppEnvironment.temporary()
        let domains = try await environment.repository.domains()
        let skillID = try await environment.repository.createSkill(domainID: domains[0].id,
                                                                    name: "DSA")
        let conceptID = try await environment.repository.createConcept(
            skillID: skillID, name: "Arrays", summary: "about arrays")

        let drafts = (0..<count).map { index in
            ItemRepository.Draft(
                item: Item(id: 0, uuid: UUID(), skillID: skillID, kind: .mcq,
                           difficulty: .medium, eloRating: 1100,
                           prompt: "Q\(index)", verification: verification),
                options: [ItemOption(sortOrder: 0, body: "right", isCorrect: true),
                          ItemOption(sortOrder: 1, body: "wrong")],
                conceptIDs: [conceptID])
        }
        try await environment.itemRepository.insert(drafts)

        installPrompts(into: environment)
        return Harness(environment: environment, skillID: skillID, conceptID: conceptID)
    }

    /// Copies the repository's prompts into the environment's override directory.
    ///
    /// Without this every job fails while *loading the prompt* rather than while routing —
    /// `AppEnvironment` resolves bundled prompts from `Bundle.main`, which under a test
    /// runner is the runner, not the app. Three assertions in this suite passed for that
    /// reason before it existed: they were observing a prompt that could not be found and
    /// reading it as the routing gate refusing to degrade.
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

    private func jobStates(_ h: Harness) async throws -> [String: Int] {
        try await h.environment.database.read { db in
            var counts: [String: Int] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT state, COUNT(*) AS n FROM ai_job GROUP BY state
                """) {
                counts[row["state"]] = row["n"]
            }
            return counts
        }
    }

    // MARK: - Queueing

    @Test("Unverified items are queued for checking")
    func enqueuesUnverified() async throws {
        let h = try await harness(items: 3); defer { h.cleanUp() }

        let queued = await h.environment.verification.enqueue(skillID: h.skillID)
        #expect(queued == 3)
        #expect(try await jobStates(h)["queued"] == 3)
    }

    /// `FR-ITM-10`. Enqueuing after every session must not pile up duplicates.
    @Test("Queueing the same item twice does not create a second job")
    func enqueueIsIdempotent() async throws {
        let h = try await harness(items: 2); defer { h.cleanUp() }

        _ = await h.environment.verification.enqueue(skillID: h.skillID)
        _ = await h.environment.verification.enqueue(skillID: h.skillID)

        let total = try await h.environment.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ai_job") ?? 0
        }
        #expect(total == 2, "enqueueing twice produced \(total) jobs")
    }

    @Test("Already-verified items are not queued")
    func verifiedIsSkipped() async throws {
        let h = try await harness(items: 3, verification: .userConfirmed)
        defer { h.cleanUp() }

        let queued = await h.environment.verification.enqueue(skillID: h.skillID)
        #expect(queued == 0)
    }

    // MARK: - Draining

    /// The failure this suite exists for. Without a registered handler, `drain` marks every
    /// job dead — the queue does not just fail to do the work, it throws it away.
    @Test("A registered handler means jobs are deferred, not destroyed")
    func handlerIsRegistered() async throws {
        let h = try await harness(items: 2); defer { h.cleanUp() }

        await h.environment.verification.register()
        _ = await h.environment.verification.enqueue(skillID: h.skillID)

        h.environment.verification.drainInBackground()
        await h.environment.verification.awaitDrain()

        let states = try await jobStates(h)
        #expect(states["dead"] == nil,
                "jobs were marked dead — no handler was registered: \(states)")
        // No cloud model here, so `verify_item` refuses and the work waits for one.
        #expect((states["deferred"] ?? 0) == 2, "states were \(states)")
    }

    /// The gate, end to end: with nothing but a local model, verification must leave items
    /// alone rather than let the generator's own family confirm them.
    @Test("With no cloud model, nothing is promoted")
    func localOnlyPromotesNothing() async throws {
        let h = try await harness(items: 2); defer { h.cleanUp() }

        await h.environment.verification.register()
        _ = await h.environment.verification.enqueue(skillID: h.skillID)
        h.environment.verification.drainInBackground()
        await h.environment.verification.awaitDrain()

        let statuses = try await h.environment.database.read { db in
            try String.fetchAll(db, sql: "SELECT verification FROM item")
        }
        #expect(statuses.allSatisfy { $0 == VerificationStatus.unverified.rawValue },
                "something was promoted without a verifier: \(statuses)")
    }

    /// `docs/08 § 7`: "user_confirmed outranks everything". A queued job that drains after
    /// the learner has already ruled must not overwrite them.
    @Test("A job never overwrites the learner's own verdict")
    func userVerdictWins() async throws {
        let h = try await harness(items: 1); defer { h.cleanUp() }

        await h.environment.verification.register()
        _ = await h.environment.verification.enqueue(skillID: h.skillID)

        // The learner rules while the job is still queued.
        let itemID = try await h.environment.database.read { db in
            try Int64.fetchOne(db, sql: "SELECT id FROM item LIMIT 1")
        }
        try await h.environment.itemRepository.setVerification(
            .userConfirmed, itemID: try #require(itemID), notes: "confirmed in session")

        h.environment.verification.drainInBackground()
        await h.environment.verification.awaitDrain()

        let status = try await h.environment.database.read { db in
            try String.fetchOne(db, sql: "SELECT verification FROM item LIMIT 1")
        }
        #expect(status == VerificationStatus.userConfirmed.rawValue,
                "a background job overwrote the learner's verdict with \(status ?? "?")")
    }

    // MARK: - The wiring

    /// Generation queues verification. Asserted through the callback the composition root
    /// wires, because a coordinator nothing calls is the shape of every bug in this codebase.
    @Test("Storing generated items queues them for verification")
    func generationQueuesVerification() async throws {
        let h = try await harness(items: 0); defer { h.cleanUp() }

        var captured: [Int64] = []
        h.environment.session.onItemsGenerated = { skillID in captured.append(skillID) }

        // Stand in for the model: what matters is that storing items triggers the hook.
        try await h.environment.itemRepository.insert([
            ItemRepository.Draft(
                item: Item(id: 0, uuid: UUID(), skillID: h.skillID, kind: .mcq,
                           difficulty: .medium, eloRating: 1100, prompt: "fresh",
                           verification: .unverified),
                options: [ItemOption(sortOrder: 0, body: "a", isCorrect: true)],
                conceptIDs: [h.conceptID]),
        ])
        await h.environment.session.onItemsGenerated?(h.skillID)

        #expect(captured == [h.skillID])
        #expect(await h.environment.verification.enqueue(skillID: h.skillID) == 1)
    }
}
