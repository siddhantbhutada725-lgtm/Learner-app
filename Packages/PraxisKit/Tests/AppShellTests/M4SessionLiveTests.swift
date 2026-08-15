import Testing
import Foundation
import GRDB
import LearningCore
import Persistence
import AIKit
@testable import AppShell

/// The session loop against a real model, through the real composition root.
///
/// **This is the test that would have caught M4's third wiring bug.** `SessionItemGenerator`
/// was built, unit-tested, and called from nowhere; `SessionLoopTests` was green because it
/// seeds its own items. So the app's first real session showed two concept summaries and a
/// recap, having asked nothing. Nothing in the suite noticed, because nothing in the suite
/// ever asked the app to *produce* an item.
///
/// The assertion that matters is therefore not "the loop runs" — that was always true — but
/// **"the pool was empty before `start()` and is not empty after"**.
///
/// **Opt-in and outside preflight**, for the same reason as `M3FlowLiveTests`: it depends on
/// what a model returns on the day, and a milestone gate that can fail on a slow call is a
/// gate that gets switched off. It takes a few minutes — generation is a couple of minutes
/// per concept on a local 8B.
///
/// ```bash
/// PRAXIS_RUN_FLOW=1 swift test --package-path Packages/PraxisKit --filter M4SessionLiveTests
/// ```
@Suite("M4 session (live)", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["PRAXIS_RUN_FLOW"] != nil))
@MainActor
struct M4SessionLiveTests {

    private static var model: String {
        ProcessInfo.processInfo.environment["PRAXIS_FLOW_MODEL"] ?? "qwen3:8b"
    }

    @Test("Starting a session fills an empty pool and then asks real questions",
          .timeLimit(.minutes(15)))
    func generationIsWired() async throws {
        let environment = try AppEnvironment.temporary()
        defer { try? FileManager.default.removeItem(at: environment.paths.root) }

        _ = try await environment.ai.catalogue.addProvider(.init(
            kind: .ollama, displayName: "Ollama",
            models: [.init(modelID: Self.model, tier: .local, contextTokens: 32_768,
                           supportsJSONSchema: true)]))

        let domains = try await environment.repository.domains()
        let skillID = try await environment.repository.createSkill(
            domainID: domains[0].id, name: "Data Structures & Algorithms")
        // Two concepts, so the run is one or two batches rather than six.
        for (name, summary) in [
            ("Hash Tables", "Key-value storage with average O(1) lookup via hashing."),
            ("Binary Search", "Halving a sorted range to locate a value in O(log n)."),
        ] {
            _ = try await environment.repository.createConcept(
                skillID: skillID, name: name, summary: summary)
        }

        let before = try await environment.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item") ?? 0
        }
        try #require(before == 0, "the pool must start empty for this to prove anything")

        await environment.session.start(skillID: skillID, minutes: 25, skillName: "DSA")

        let after = try await environment.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item") ?? 0
        }
        #expect(after > 0, """
            start() left the pool empty — generation is not reaching the database, \
            which is the bug this test exists for
            """)

        // And the loop must actually reach one of them. A pool that fills but never gets
        // read would be the same failure wearing a different hat.
        var sawQuestion = false
        for _ in 0..<40 {
            guard let stage = environment.session.screen?.stage else { break }
            if case .question = stage { sawQuestion = true; break }
            if case .recap = stage { break }
            if case .unavailable = stage { break }
            await environment.session.advance()
        }
        #expect(sawQuestion, "the session never presented a question from the pool it filled")

        // What the generator actually produced, for the human reading the output.
        let rows = try await environment.database.read { db -> [String] in
            try Row.fetchAll(db, sql: """
                SELECT i.prompt_md, i.difficulty_band, i.elo_rating,
                       (SELECT COUNT(*) FROM item_option o WHERE o.item_id = i.id) AS options
                  FROM item i ORDER BY i.id
                """).map {
                "  [\($0["difficulty_band"] as String) \(Int($0["elo_rating"] as Double))] "
                + "\($0["options"] as Int) options — \($0["prompt_md"] as String)"
            }
        }
        print("\n\(rows.count) item(s) generated:\n" + rows.joined(separator: "\n") + "\n")
    }
}
