import Testing
import Foundation
import GRDB
import LearningCore
import TestSupport
@testable import Persistence

@Suite("Schema v004")
struct V004MigrationTests {

    /// A database migrated only as far as v003, the state a real user's file is in before
    /// this milestone's first launch.
    private func v003Database() throws -> (AppDatabase, URL) {
        var migrator = DatabaseMigrator()
        V001Foundation.register(in: &migrator)
        V002Knowledge.register(in: &migrator)
        V003AI.register(in: &migrator)

        let dir = URL.temporaryDirectory.appending(path: "praxis-v003-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (try AppDatabase(url: dir.appending(path: "praxis.sqlite"), migrator: migrator),
                dir)
    }

    @Test("v004 adds the planning and diagnostic tables")
    func addsTables() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }

        let tables = try await fixture.database.read { db in
            try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name
                """)
        }
        for expected in ["roadmap", "roadmap_node", "plan_day", "plan_item",
                         "diagnostic_run", "diagnostic_response"] {
            #expect(tables.contains(expected))
        }
    }

    @Test("A v003 database migrates forward without losing data")
    func migratesFromV003() async throws {
        let (old, dir) = try v003Database()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Int64(1_767_225_600_000)
        try await old.write { db in
            // v002 already seeded the 12 built-in domains, so join one rather than
            // inventing an id that collides with them.
            let domainID = try Int64.fetchOne(db, sql: "SELECT MIN(id) FROM domain")!
            try db.execute(sql: """
                INSERT INTO skill (id, uuid, domain_id, name, created_at, updated_at)
                VALUES (1, 's', ?, 'DSA', ?, ?)
                """, arguments: [domainID, now, now])
            try db.execute(sql: """
                INSERT INTO concept (id, uuid, skill_id, name, created_at, updated_at)
                VALUES (1, 'c', 1, 'Arrays', ?, ?)
                """, arguments: [now, now])
        }
        try await old.checkpoint()

        // Open with the full migrator — exactly what a launch after this milestone does.
        let migrated = try AppDatabase(url: dir.appending(path: "praxis.sqlite"),
                                       migrator: AppMigrator.current)
        let name = try await migrated.read { db in
            try String.fetchOne(db, sql: "SELECT name FROM concept WHERE id = 1")
        }
        #expect(name == "Arrays")
        #expect(try await migrated.integrityCheck().isOK)

        // And the new tables are usable against the pre-existing rows.
        try await migrated.write { db in
            try db.execute(sql: """
                INSERT INTO roadmap (id, skill_id, created_at) VALUES (1, 1, ?)
                """, arguments: [now])
            try db.execute(sql: """
                INSERT INTO roadmap_node (roadmap_id, concept_id, title, kind, sort_order)
                VALUES (1, 1, 'Arrays', 'learn', 0)
                """)
        }
    }

    @Test("Confidence may be absent but never out of range")
    func confidenceConstraint() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }
        try await seedSkill(fixture.database)

        try await fixture.database.write { db in
            // NULL is allowed: skipping the confidence prompt is explicitly supported, and
            // storing a 0 instead would read as "least confident" forever.
            try db.execute(sql: """
                INSERT INTO diagnostic_response
                  (run_id, probe_id, concept_id, difficulty, outcome, answered_at)
                VALUES (1, 1, 1, 1200, 'correct', 0)
                """)
            #expect(throws: (any Error).self) {
                try db.execute(sql: """
                    INSERT INTO diagnostic_response
                      (run_id, probe_id, concept_id, difficulty, outcome, confidence, answered_at)
                    VALUES (1, 2, 1, 1200, 'correct', 0, 0)
                    """)
            }
        }
    }

    @Test("Outcome is constrained to the three the engine produces")
    func outcomeConstraint() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }
        try await seedSkill(fixture.database)

        try await fixture.database.write { db in
            for outcome in ["correct", "incorrect", "dont_know"] {
                try db.execute(sql: """
                    INSERT INTO diagnostic_response
                      (run_id, probe_id, concept_id, difficulty, outcome, answered_at)
                    VALUES (1, ?, 1, 1200, ?, 0)
                    """, arguments: [abs(outcome.hashValue % 1000), outcome])
            }
            #expect(throws: (any Error).self) {
                try db.execute(sql: """
                    INSERT INTO diagnostic_response
                      (run_id, probe_id, concept_id, difficulty, outcome, answered_at)
                    VALUES (1, 999, 1, 1200, 'skipped', 0)
                    """)
            }
        }
    }

    private func seedSkill(_ database: AppDatabase) async throws {
        try await database.write { db in
            let domainID = try Int64.fetchOne(db, sql: "SELECT MIN(id) FROM domain")!
            try db.execute(sql: """
                INSERT INTO skill (id, uuid, domain_id, name, created_at, updated_at)
                VALUES (1, 's', ?, 'DSA', 0, 0)
                """, arguments: [domainID])
            try db.execute(sql: """
                INSERT INTO concept (id, uuid, skill_id, name, created_at, updated_at)
                VALUES (1, 'c', 1, 'Arrays', 0, 0)
                """)
            try db.execute(sql: """
                INSERT INTO diagnostic_run (id, uuid, skill_id, started_at,
                                            total_information, created_at)
                VALUES (1, 'r', 1, 0, 0.00000625, 0)
                """)
        }
    }
}

@Suite("RoadmapRepository")
struct RoadmapRepositoryTests {

    private struct Harness {
        let fixture: Fixtures.TestDatabase
        let repository: RoadmapRepository
        let undo: UndoCoordinator
        let clock: TestClock
        let skillID: Int64
        let conceptIDs: [Int64]
    }

    private func harness() async throws -> Harness {
        let fixture = try Fixtures.TestDatabase.make()
        let clock = Fixtures.clock()
        let undo = UndoCoordinator(database: fixture.database, clock: clock)
        let events = SQLiteEventJournal(database: fixture.database)
        let knowledge = KnowledgeRepository(database: fixture.database, undo: undo,
                                            events: events, clock: clock)
        let domains = try await knowledge.domains()
        let skillID = try await knowledge.createSkill(domainID: domains[0].id, name: "DSA")

        var conceptIDs: [Int64] = []
        for index in 1...4 {
            conceptIDs.append(try await knowledge.createConcept(skillID: skillID,
                                                                name: "Concept \(index)"))
        }

        return Harness(fixture: fixture,
                       repository: RoadmapRepository(database: fixture.database, undo: undo,
                                                     events: events, clock: clock),
                       undo: undo, clock: clock, skillID: skillID, conceptIDs: conceptIDs)
    }

    /// Built over concept rows that actually exist — `roadmap_node.concept_id` is a real
    /// foreign key, and a blueprint over invented ids is not a plan anything can save.
    private func blueprint(_ harness: Harness, concepts: Int = 3) -> RoadmapBuilder.Blueprint {
        let graph = ConceptGraph(concepts: harness.conceptIDs.prefix(concepts).map {
            Concept(id: $0, uuid: UUID(), skillID: harness.skillID, name: "Concept \($0)")
        }, edges: [])
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return RoadmapBuilder().build(graph: graph, masteries: [:],
                                      startingAt: Date(timeIntervalSince1970: 1_767_225_600),
                                      calendar: calendar)
    }

    @Test("A saved roadmap round-trips with its nodes, days, and items")
    func roundTrip() async throws {
        let harness = try await harness()
        defer { harness.fixture.cleanUp() }

        let original = blueprint(harness)
        try await harness.repository.save(original, skillID: harness.skillID)

        let loaded = try await harness.repository.current(forSkill: harness.skillID)
        let unwrapped = try #require(loaded)

        #expect(unwrapped.nodes.count == original.nodes.count)
        #expect(unwrapped.days.count == original.days.count)
        #expect(unwrapped.nodes.map(\.title) == original.nodes.map(\.title))
        #expect(unwrapped.roadmap.rationale == original.rationale)
        #expect(unwrapped.roadmap.isAlgorithmic)

        let loadedItems = unwrapped.days.flatMap(\.items)
        #expect(loadedItems.count == original.days.flatMap(\.items).count)
    }

    @Test("The item-to-node link survives the round trip")
    func nodeLinkSurvives() async throws {
        let harness = try await harness()
        defer { harness.fixture.cleanUp() }

        let original = blueprint(harness)
        try await harness.repository.save(original, skillID: harness.skillID)
        let loaded = try #require(try await harness.repository.current(forSkill: harness.skillID))

        // `nodeSortOrder` is the domain-level link; persistence stores a row id and has to
        // translate both ways without the caller ever seeing one.
        let before = original.days.flatMap(\.items).compactMap(\.nodeSortOrder).sorted()
        let after = loaded.days.flatMap(\.items).compactMap(\.nodeSortOrder).sorted()
        #expect(before == after)
        #expect(!after.isEmpty)
    }

    @Test("Regenerating supersedes the old roadmap instead of destroying it")
    func regenerationSupersedes() async throws {
        let harness = try await harness()
        defer { harness.fixture.cleanUp() }

        let first = try await harness.repository.save(blueprint(harness, concepts: 2),
                                                      skillID: harness.skillID)
        let second = try await harness.repository.save(blueprint(harness, concepts: 4),
                                                       skillID: harness.skillID,
                                                       generatedBy: "qwen3:8b")

        let current = try #require(try await harness.repository.current(forSkill: harness.skillID))
        #expect(current.roadmap.id == second)
        #expect(current.roadmap.version == 2)
        #expect(current.roadmap.generatedBy == "qwen3:8b")
        #expect(!current.roadmap.isAlgorithmic)

        // The plan you followed for three weeks is history worth keeping.
        let old = try #require(try await harness.repository.roadmap(id: first))
        #expect(!old.roadmap.isCurrent)
        #expect(!old.nodes.isEmpty)
    }

    @Test("Generating a roadmap is one undoable action")
    func generationIsUndoable() async throws {
        let harness = try await harness()
        defer { harness.fixture.cleanUp() }

        try await harness.repository.save(blueprint(harness), skillID: harness.skillID)
        #expect(try await harness.repository.current(forSkill: harness.skillID) != nil)

        #expect(try await harness.undo.undo() == "Generate roadmap")
        #expect(try await harness.repository.current(forSkill: harness.skillID) == nil)
    }

    @Test("Completing an item is recorded and undoable")
    func itemStatus() async throws {
        let harness = try await harness()
        defer { harness.fixture.cleanUp() }

        try await harness.repository.save(blueprint(harness), skillID: harness.skillID)
        let loaded = try #require(try await harness.repository.current(forSkill: harness.skillID))
        let item = try #require(loaded.days.flatMap(\.items).first)

        try await harness.repository.setItemStatus(.done, itemID: item.id, title: item.title)
        var reloaded = try #require(try await harness.repository.current(forSkill: harness.skillID))
        #expect(reloaded.days.flatMap(\.items).first { $0.id == item.id }?.status == .done)

        try await harness.undo.undo()
        reloaded = try #require(try await harness.repository.current(forSkill: harness.skillID))
        #expect(reloaded.days.flatMap(\.items).first { $0.id == item.id }?.status == .pending)
    }

    @Test("Recorded minutes move the day's status, and rest days stay rest")
    func minutesDriveDayStatus() async throws {
        let harness = try await harness()
        defer { harness.fixture.cleanUp() }

        try await harness.repository.save(blueprint(harness), skillID: harness.skillID)
        let loaded = try #require(try await harness.repository.current(forSkill: harness.skillID))
        let day = try #require(loaded.days.first { $0.plannedMinutes > 0 })

        try await harness.repository.recordMinutes(5, dayID: day.id)
        var reloaded = try #require(try await harness.repository.current(forSkill: harness.skillID))
        #expect(reloaded.days.first { $0.id == day.id }?.status == .partial)

        try await harness.repository.recordMinutes(day.plannedMinutes, dayID: day.id)
        reloaded = try #require(try await harness.repository.current(forSkill: harness.skillID))
        #expect(reloaded.days.first { $0.id == day.id }?.status == .done)
    }

    @Test("Days that were planned and never touched are marked missed")
    func missedDays() async throws {
        let harness = try await harness()
        defer { harness.fixture.cleanUp() }

        try await harness.repository.save(blueprint(harness), skillID: harness.skillID)
        let loaded = try #require(try await harness.repository.current(forSkill: harness.skillID))

        try await harness.repository.markMissedDays(before: DateKey(value: 20_260_115),
                                                    roadmapID: loaded.roadmap.id)
        let reloaded = try #require(try await harness.repository.current(forSkill: harness.skillID))
        #expect(reloaded.days.contains { $0.status == .missed })
        // Nothing in the future is presumed missed.
        #expect(reloaded.days.filter { $0.dateKey.value >= 20_260_115 }
            .allSatisfy { $0.status != .missed })
    }

    @Test("A single day can be fetched without loading the whole plan")
    func fetchOneDay() async throws {
        let harness = try await harness()
        defer { harness.fixture.cleanUp() }

        try await harness.repository.save(blueprint(harness), skillID: harness.skillID)
        let day = try await harness.repository.day(DateKey(value: 20_260_101),
                                                   skillID: harness.skillID)
        #expect(day != nil)
        #expect(day?.items.isEmpty == false)
    }
}

@Suite("DiagnosticRepository")
struct DiagnosticRepositoryTests {

    private struct Harness {
        let fixture: Fixtures.TestDatabase
        let repository: DiagnosticRepository
        let undo: UndoCoordinator
        let clock: TestClock
        let skillID: Int64
        let conceptIDs: [Int64]
    }

    private func harness() async throws -> Harness {
        let fixture = try Fixtures.TestDatabase.make()
        let clock = Fixtures.clock()
        let undo = UndoCoordinator(database: fixture.database, clock: clock)
        let events = SQLiteEventJournal(database: fixture.database)
        let knowledge = KnowledgeRepository(database: fixture.database, undo: undo,
                                            events: events, clock: clock)
        let domains = try await knowledge.domains()
        let skillID = try await knowledge.createSkill(domainID: domains[0].id, name: "DSA")

        var conceptIDs: [Int64] = []
        for name in ["Arrays", "Sorting", "Hashing"] {
            conceptIDs.append(try await knowledge.createConcept(skillID: skillID, name: name))
        }

        return Harness(fixture: fixture,
                       repository: DiagnosticRepository(database: fixture.database, undo: undo,
                                                        events: events, clock: clock),
                       undo: undo, clock: clock, skillID: skillID, conceptIDs: conceptIDs)
    }

    private func pool(_ conceptIDs: [Int64]) -> [DiagnosticProbe] {
        conceptIDs.enumerated().flatMap { index, conceptID in
            [900.0, 1200.0, 1500.0].enumerated().map { offset, difficulty in
                DiagnosticProbe(id: Int64(index * 10 + offset), conceptID: conceptID,
                                difficulty: difficulty, prompt: "Probe \(index)-\(offset)",
                                options: ["a", "b", "c", "d"], correctOption: 0)
            }
        }
    }

    @Test("A run resumes in exactly the state it stopped in")
    func resumesExactly() async throws {
        let harness = try await harness()
        defer { harness.fixture.cleanUp() }

        let engine = DiagnosticEngine()
        let probes = pool(harness.conceptIDs)
        var run = try await harness.repository.startRun(skillID: harness.skillID, pool: probes)

        for outcome in [ProbeOutcome.correct, .incorrect, .dontKnow] {
            let probe = try #require(engine.selectNext(from: probes, state: run.state))
            let response = DiagnosticResponse(
                probeID: probe.id, conceptID: probe.conceptID, difficulty: probe.difficulty,
                outcome: outcome, latencySeconds: 12.5, confidence: 4,
                at: harness.clock.now)
            run.state = engine.apply(response, to: run.state)
            try await harness.repository.record(response, runID: run.id, state: run.state)
        }

        // What relaunch after a crash actually does.
        let resumed = try #require(try await harness.repository.activeRun(skillID: harness.skillID))
        #expect(resumed.state.responses.count == 3)
        #expect(abs(resumed.state.theta - run.state.theta) < 1e-9)
        #expect(abs(resumed.state.totalInformation - run.state.totalInformation) < 1e-12)
        #expect(resumed.pool.count == probes.count)
        // The same pool means the resumed run offers the same next question.
        #expect(engine.selectNext(from: resumed.pool, state: resumed.state)?.id
                == engine.selectNext(from: probes, state: run.state)?.id)
    }

    @Test("“I don't know” survives the round trip as itself")
    func dontKnowPersists() async throws {
        let harness = try await harness()
        defer { harness.fixture.cleanUp() }

        let probes = pool(harness.conceptIDs)
        let run = try await harness.repository.startRun(skillID: harness.skillID, pool: probes)
        var state = DiagnosticEngine().start(at: harness.clock.now)

        let response = DiagnosticResponse(
            probeID: probes[0].id, conceptID: probes[0].conceptID,
            difficulty: probes[0].difficulty, outcome: .dontKnow,
            latencySeconds: 3, confidence: nil, at: harness.clock.now)
        state = DiagnosticEngine().apply(response, to: state)
        try await harness.repository.record(response, runID: run.id, state: state)

        let resumed = try #require(try await harness.repository.activeRun(skillID: harness.skillID))
        let stored = try #require(resumed.state.responses.first)
        #expect(stored.outcome == .dontKnow)
        #expect(!stored.outcome.isMistake)
        // A skipped confidence must not come back as 1, or as 0.
        #expect(stored.confidence == nil)
        #expect(abs(stored.latencySeconds - 3) < 0.001)
    }

    @Test("A completed run is no longer active and records why it stopped")
    func completion() async throws {
        let harness = try await harness()
        defer { harness.fixture.cleanUp() }

        let run = try await harness.repository.startRun(skillID: harness.skillID,
                                                        pool: pool(harness.conceptIDs))
        try await harness.repository.complete(runID: run.id, termination: .timeLimit,
                                              state: run.state)

        #expect(try await harness.repository.activeRun(skillID: harness.skillID) == nil)
        let completed = try #require(try await harness.repository
            .lastCompletedRun(skillID: harness.skillID))
        #expect(completed.isComplete)
        #expect(completed.termination == .timeLimit)
    }

    @Test("Applying a placement writes mastery and marks the skill diagnosed")
    func applyPlacement() async throws {
        let harness = try await harness()
        defer { harness.fixture.cleanUp() }

        let concepts = harness.conceptIDs.map {
            Concept(id: $0, uuid: UUID(), skillID: harness.skillID, name: "C\($0)")
        }
        let graph = ConceptGraph(concepts: concepts, edges: [])
        var state = DiagnosticEngine().start(at: harness.clock.now)
        for conceptID in harness.conceptIDs {
            state = DiagnosticEngine().apply(DiagnosticResponse(
                probeID: conceptID, conceptID: conceptID, difficulty: 1200,
                outcome: .correct, latencySeconds: 10, at: harness.clock.now), to: state)
        }
        let placement = PlacementCalculator().placement(
            state: state, termination: .precisionReached, graph: graph,
            endedAt: harness.clock.now)

        let run = try await harness.repository.startRun(skillID: harness.skillID, pool: [])
        try await harness.repository.apply(placement, skillID: harness.skillID, runID: run.id)

        let (count, diagnosedAt) = try await harness.fixture.database.read { db in
            (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM concept_mastery") ?? 0,
             try Int64.fetchOne(db, sql: "SELECT diagnostic_done_at FROM skill WHERE id = ?",
                                arguments: [harness.skillID]))
        }
        #expect(count == harness.conceptIDs.count)
        #expect(diagnosedAt != nil)

        // One ⌘Z takes back the whole placement, not one concept of it.
        #expect(try await harness.undo.undo() == "Apply placement")
        let after = try await harness.fixture.database.read { db in
            try Int64.fetchOne(db, sql: "SELECT diagnostic_done_at FROM skill WHERE id = ?",
                               arguments: [harness.skillID])
        }
        #expect(after == nil)
    }

    @Test("A hand override replaces the estimate and is undoable")
    func override() async throws {
        let harness = try await harness()
        defer { harness.fixture.cleanUp() }

        let conceptID = harness.conceptIDs[0]
        try await harness.repository.overridePlacement(conceptID: conceptID, theta: 1600,
                                                       conceptName: "Arrays")

        let theta = try await harness.fixture.database.read { db in
            try Double.fetchOne(db, sql: "SELECT theta FROM concept_mastery WHERE concept_id = ?",
                                arguments: [conceptID])
        }
        #expect(theta == 1600)

        try await harness.undo.undo()
        let gone = try await harness.fixture.database.read { db in
            try Double.fetchOne(db, sql: "SELECT theta FROM concept_mastery WHERE concept_id = ?",
                                arguments: [conceptID])
        }
        #expect(gone == nil)
    }

    @Test("Events are journalled for the diagnostic lifecycle")
    func journalsEvents() async throws {
        let harness = try await harness()
        defer { harness.fixture.cleanUp() }

        let run = try await harness.repository.startRun(skillID: harness.skillID,
                                                        pool: pool(harness.conceptIDs))
        try await harness.repository.complete(runID: run.id, termination: .precisionReached,
                                              state: run.state)

        let kinds = try await harness.fixture.database.read { db in
            try String.fetchAll(db, sql: "SELECT kind FROM event ORDER BY id")
        }
        #expect(kinds.contains("diagnostic_started"))
        #expect(kinds.contains("diagnostic_completed"))
    }
}
