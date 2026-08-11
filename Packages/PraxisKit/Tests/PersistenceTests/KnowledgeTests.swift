import Testing
import Foundation
import GRDB
import LearningCore
import TestSupport
@testable import Persistence

@Suite("Knowledge repository")
struct KnowledgeRepositoryTests {

    private func make() throws -> (Fixtures.TestDatabase, KnowledgeRepository, UndoCoordinator) {
        let fixture = try Fixtures.TestDatabase.make()
        let clock = TestClock()
        let undo = UndoCoordinator(database: fixture.database, clock: clock)
        let events = SQLiteEventJournal(database: fixture.database)
        let repository = KnowledgeRepository(database: fixture.database, undo: undo,
                                             events: events, clock: clock)
        return (fixture, repository, undo)
    }

    @Test("v002 seeds the twelve built-in domains")
    func seedDomains() async throws {
        let (fixture, repository, _) = try make()
        defer { fixture.cleanUp() }

        let domains = try await repository.domains()
        #expect(domains.count == 12)
        #expect(domains.allSatisfy { $0.isBuiltIn })
        #expect(domains.first?.name == "Data Structures & Algorithms")
        // Seeded in the migration, so every database at v002 has identical ids.
        #expect(domains.map(\.sortOrder) == Array(0..<12))
    }

    @Test("A skill round-trips and records an event")
    func createSkill() async throws {
        let (fixture, repository, _) = try make()
        defer { fixture.cleanUp() }

        let domain = try await repository.domains()[0]
        let id = try await repository.createSkill(domainID: domain.id, name: "Graph algorithms",
                                                  goal: "Interview depth")

        let skill = try #require(try await repository.skill(id: id))
        #expect(skill.name == "Graph algorithms")
        #expect(skill.goal == "Interview depth")
        #expect(skill.status == .active)

        let events = try await SQLiteEventJournal(database: fixture.database)
            .query(kinds: [.skillCreated], from: Timestamp(millis: 0),
                   to: Timestamp(millis: 9_999_999_999_999))
        #expect(events.count == 1)
        #expect(events.first?.skillID == id)
    }

    @Test("Concepts are unique per skill among the living")
    func duplicateNames() async throws {
        let (fixture, repository, _) = try make()
        defer { fixture.cleanUp() }

        let domain = try await repository.domains()[0]
        let skill = try await repository.createSkill(domainID: domain.id, name: "DSA")
        let bfs = try await repository.createConcept(skillID: skill, name: "BFS")

        await #expect(throws: KnowledgeRepository.Failure.duplicateName("BFS")) {
            _ = try await repository.createConcept(skillID: skill, name: "BFS")
        }

        // Deleting must release the name — otherwise a delete permanently reserves it.
        try await repository.deleteConcept(id: bfs, name: "BFS")
        let recreated = try await repository.createConcept(skillID: skill, name: "BFS")
        #expect(recreated != bfs)
    }

    @Test("The graph loads with edges and mastery")
    func loadGraph() async throws {
        let (fixture, repository, _) = try make()
        defer { fixture.cleanUp() }

        let domain = try await repository.domains()[0]
        let skill = try await repository.createSkill(domainID: domain.id, name: "DSA")
        let arrays = try await repository.createConcept(skillID: skill, name: "Arrays")
        let graphs = try await repository.createConcept(skillID: skill, name: "Graphs")
        let bfs = try await repository.createConcept(skillID: skill, name: "BFS")

        try await repository.addEdge(from: arrays, to: graphs, skillID: skill)
        try await repository.addEdge(from: graphs, to: bfs, skillID: skill)
        try await repository.setMastery(
            Mastery(theta: 1500, evidenceCount: 20), conceptID: arrays)

        let (graph, masteries) = try await repository.graph(forSkill: skill)
        #expect(graph.count == 3)
        #expect(graph.prerequisites(of: bfs) == [graphs])
        #expect(try! graph.topologicalOrder() == [arrays, graphs, bfs])
        #expect(masteries[arrays]?.evidenceCount == 20)
        #expect(masteries[arrays]?.score ?? 0 > 60)
    }

    @Test("An edge that would close a cycle is refused, not repaired")
    func cyclePrevention() async throws {
        let (fixture, repository, _) = try make()
        defer { fixture.cleanUp() }

        let domain = try await repository.domains()[0]
        let skill = try await repository.createSkill(domainID: domain.id, name: "DSA")
        let a = try await repository.createConcept(skillID: skill, name: "A")
        let b = try await repository.createConcept(skillID: skill, name: "B")
        let c = try await repository.createConcept(skillID: skill, name: "C")

        try await repository.addEdge(from: a, to: b, skillID: skill)
        try await repository.addEdge(from: b, to: c, skillID: skill)

        // Someone drawing this by hand wants to be told it's circular, not to have a
        // different edge silently deleted underneath them.
        await #expect(throws: KnowledgeRepository.Failure.wouldCreateCycle(from: c, to: a)) {
            try await repository.addEdge(from: c, to: a, skillID: skill)
        }

        let (graph, _) = try await repository.graph(forSkill: skill)
        #expect(!graph.hasCycle)
        #expect(graph.edges.count == 2)
    }

    @Test("Depths are recomputed when the graph changes")
    func depthMaintenance() async throws {
        let (fixture, repository, _) = try make()
        defer { fixture.cleanUp() }

        let domain = try await repository.domains()[0]
        let skill = try await repository.createSkill(domainID: domain.id, name: "DSA")
        let a = try await repository.createConcept(skillID: skill, name: "A")
        let b = try await repository.createConcept(skillID: skill, name: "B")
        let c = try await repository.createConcept(skillID: skill, name: "C")

        try await repository.addEdge(from: a, to: b, skillID: skill)
        try await repository.addEdge(from: b, to: c, skillID: skill)

        var concepts = try await repository.concepts(forSkill: skill)
        #expect(concepts.first { $0.id == c }?.depth == 2)

        // Removing the middle link must flatten what was behind it.
        try await repository.removeEdge(from: a, to: b, skillID: skill)
        concepts = try await repository.concepts(forSkill: skill)
        #expect(concepts.first { $0.id == b }?.depth == 0)
        #expect(concepts.first { $0.id == c }?.depth == 1)
    }

    @Test("A soft-deleted concept stops gating what it used to block")
    func deletedConceptsReleaseTheirEdges() async throws {
        let (fixture, repository, _) = try make()
        defer { fixture.cleanUp() }

        let domain = try await repository.domains()[0]
        let skill = try await repository.createSkill(domainID: domain.id, name: "DSA")
        let a = try await repository.createConcept(skillID: skill, name: "A")
        let b = try await repository.createConcept(skillID: skill, name: "B")
        try await repository.addEdge(from: a, to: b, skillID: skill)

        try await repository.deleteConcept(id: a, name: "A")

        let (graph, masteries) = try await repository.graph(forSkill: skill)
        #expect(graph.count == 1)
        #expect(graph.edges.isEmpty)
        // B must not stay locked behind something that no longer exists.
        #expect(graph.isUnlocked(b, masteries: masteries))
    }

    @Test("Deleting a concept is undoable")
    func deleteIsUndoable() async throws {
        let (fixture, repository, undo) = try make()
        defer { fixture.cleanUp() }

        let domain = try await repository.domains()[0]
        let skill = try await repository.createSkill(domainID: domain.id, name: "DSA")
        let heaps = try await repository.createConcept(skillID: skill, name: "Heaps")

        try await repository.deleteConcept(id: heaps, name: "Heaps")
        #expect(try await repository.concepts(forSkill: skill).isEmpty)

        #expect(try await undo.undo() == "Delete concept “Heaps”")
        let restored = try await repository.concepts(forSkill: skill)
        #expect(restored.map(\.name) == ["Heaps"])
        #expect(restored.first?.id == heaps)
    }

    @Test("Marking a concept known unlocks what it gates, and undoes cleanly")
    func userStateRoundTrip() async throws {
        let (fixture, repository, undo) = try make()
        defer { fixture.cleanUp() }

        let domain = try await repository.domains()[0]
        let skill = try await repository.createSkill(domainID: domain.id, name: "DSA")
        let a = try await repository.createConcept(skillID: skill, name: "A")
        let b = try await repository.createConcept(skillID: skill, name: "B")
        try await repository.addEdge(from: a, to: b, skillID: skill)

        var (graph, masteries) = try await repository.graph(forSkill: skill)
        #expect(!graph.isUnlocked(b, masteries: masteries))

        try await repository.setUserState(.known, conceptID: a, name: "A")
        (graph, masteries) = try await repository.graph(forSkill: skill)
        #expect(graph.isUnlocked(b, masteries: masteries))

        #expect(try await undo.undo() == "Mark “A” as known")
        (graph, masteries) = try await repository.graph(forSkill: skill)
        #expect(!graph.isUnlocked(b, masteries: masteries))
    }

    @Test("Editing a concept marks it user-authored so regeneration can't clobber it")
    func editsAreSticky() async throws {
        let (fixture, repository, _) = try make()
        defer { fixture.cleanUp() }

        let domain = try await repository.domains()[0]
        let skill = try await repository.createSkill(domainID: domain.id, name: "DSA")
        let id = try await repository.createConcept(skillID: skill, name: "BFS", origin: .ai)
        #expect(try await repository.concept(id: id)?.origin == .ai)

        try await repository.updateConcept(id: id, summary: "Layer-by-layer traversal")
        let edited = try #require(try await repository.concept(id: id))
        #expect(edited.origin == .user)
        #expect(edited.summary == "Layer-by-layer traversal")
    }

    @Test("The bottleneck analyser works end to end against real storage")
    func bottleneckOverStoredGraph() async throws {
        let (fixture, repository, _) = try make()
        defer { fixture.cleanUp() }

        let domain = try await repository.domains()[0]
        let skill = try await repository.createSkill(domainID: domain.id, name: "DSA")

        let arrays = try await repository.createConcept(skillID: skill, name: "Arrays")
        let graphs = try await repository.createConcept(skillID: skill, name: "Graphs")
        let paths = try await repository.createConcept(skillID: skill, name: "Shortest paths",
                                                       estimatedMinutes: 150)
        let dijkstra = try await repository.createConcept(skillID: skill, name: "Dijkstra")
        let bellman = try await repository.createConcept(skillID: skill, name: "Bellman-Ford")

        try await repository.addEdge(from: arrays, to: graphs, skillID: skill)
        try await repository.addEdge(from: graphs, to: paths, skillID: skill)
        try await repository.addEdge(from: paths, to: dijkstra, skillID: skill)
        try await repository.addEdge(from: paths, to: bellman, skillID: skill)

        try await repository.setMastery(Mastery(theta: 1700, evidenceCount: 30), conceptID: arrays)
        try await repository.setMastery(Mastery(theta: 1600, evidenceCount: 20), conceptID: graphs)
        try await repository.setMastery(Mastery(theta: 950, evidenceCount: 6), conceptID: paths)

        let (graph, masteries) = try await repository.graph(forSkill: skill)
        let primary = try #require(
            BottleneckAnalyzer().primary(graph: graph, masteries: masteries)
        )
        #expect(primary.id == paths)
        #expect(primary.blockedCount == 2)
    }
}

@Suite("Schema migration")
struct MigrationV002Tests {

    @Test("A v001 database migrates forward with its data intact")
    func migratesFromV001() async throws {
        // The fixture is built by running only v001, which is what a database created by
        // the previous release actually looks like (NFR-REL-05).
        var v001 = DatabaseMigrator()
        V001Foundation.register(in: &v001)

        let dir = URL.temporaryDirectory.appending(path: "praxis-migrate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "praxis.sqlite")

        let old = try AppDatabase(url: url, migrator: v001)
        try await old.write { db in
            try db.execute(sql: """
                INSERT INTO setting (key, value_json, updated_at) VALUES ('carried', '"over"', 0)
                """)
            try db.execute(sql: """
                INSERT INTO event (at, kind, payload_json, schema_version)
                VALUES (1, 'session_started', '{}', 1)
                """)
        }
        try await old.checkpoint()

        // Reopening with the full migrator is exactly what the next launch does.
        let migrated = try AppDatabase(url: url)
        #expect(try await migrated.integrityCheck().isOK)

        let carried = try await migrated.read { db in
            try String.fetchOne(db, sql: "SELECT value_json FROM setting WHERE key = 'carried'")
        }
        #expect(carried == "\"over\"")

        let events = try await migrated.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM event") ?? 0
        }
        #expect(events == 1)

        let domains = try await migrated.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM domain") ?? 0
        }
        #expect(domains == 12)
    }

    @Test("Schema version tracks the registered migrations")
    func schemaVersion() {
        // Asserting the relationship rather than a literal: the bug worth catching is
        // "added a migration and forgot to bump the version", which would make every backup
        // claim a schema it doesn't have. A hardcoded number just breaks on every migration.
        #expect(AppMigrator.currentSchemaVersion == AppMigrator.current.migrations.count)
    }
}
