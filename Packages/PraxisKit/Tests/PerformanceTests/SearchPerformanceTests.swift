import Foundation
import GRDB
import LearningCore
import Testing
@testable import AppShell

@Suite("Performance baselines")
@MainActor
struct SearchPerformanceTests {
    @Test("Warm full-text search stays under 150 ms at 200,000 chunks",
          .timeLimit(.minutes(3)))
    func searchBaseline() async throws {
        let environment = try AppEnvironment.temporary()
        defer { try? FileManager.default.removeItem(at: environment.paths.root) }

        let documentID = try await environment.knowledgeBase.insertDocument(
            title: "Search performance fixture",
            originalName: "fixture.txt",
            uti: "public.plain-text",
            byteSize: 1,
            sha256: String(repeating: "a", count: 64)
        )
        try await environment.database.write { db in
            try db.execute(sql: """
                INSERT INTO doc_version (document_id, version, extractor, created_at)
                VALUES (?, 1, 'performance-fixture', 0)
                """, arguments: [documentID])
            let versionID = db.lastInsertedRowID

            for index in 0..<200_000 {
                try db.execute(sql: """
                    INSERT INTO chunk
                        (doc_version_id, sort_order, text, token_count, kind, content_hash)
                    VALUES (?, ?, ?, 8, 'prose', ?)
                    """, arguments: [
                        versionID,
                        index,
                        "red black tree balancing rotations node \(index)",
                        String(repeating: "0", count: 64),
                    ])
            }
        }

        _ = try await environment.knowledgeBase.search("red black tree", limit: 50)
        let start = ContinuousClock.now
        let results = try await environment.knowledgeBase.search("red black tree", limit: 50)
        let elapsed = ContinuousClock.now - start
        let components = elapsed.components
        let milliseconds = Double(components.seconds) * 1_000
            + Double(components.attoseconds) / 1_000_000_000_000_000

        #expect(results.count == 50)
        #expect(milliseconds < 150, "search took \(milliseconds) ms")
    }
}
