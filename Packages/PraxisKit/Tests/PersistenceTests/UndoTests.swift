import Testing
import Foundation
import GRDB
import LearningCore
import TestSupport
@testable import Persistence

@Suite("Undo")
struct UndoTests {

    private func make() throws -> (Fixtures.TestDatabase, UndoCoordinator, TestClock) {
        let fixture = try Fixtures.TestDatabase.make()
        let clock = TestClock()
        return (fixture, UndoCoordinator(database: fixture.database, clock: clock), clock)
    }

    @Test("Undoing an insert removes the row")
    func undoInsert() async throws {
        let (fixture, undo, _) = try make()
        defer { fixture.cleanUp() }

        try await undo.perform(label: "Add setting") { scope, _ in
            try scope.insert(into: "setting",
                             values: ["key": "theme", "value_json": "\"dark\"", "updated_at": 0])
        }
        #expect(try await count(fixture, "setting") == 1)

        let label = try await undo.undo()
        #expect(label == "Add setting")
        #expect(try await count(fixture, "setting") == 0)
    }

    @Test("Undoing an update restores the previous value exactly")
    func undoUpdate() async throws {
        let (fixture, undo, _) = try make()
        defer { fixture.cleanUp() }

        try await undo.perform(label: "Add") { scope, _ in
            try scope.insert(into: "setting",
                             values: ["key": "theme", "value_json": "\"dark\"", "updated_at": 0])
        }
        let id = try await fixture.database.read { db in
            try Int64.fetchOne(db, sql: "SELECT rowid FROM setting WHERE key = 'theme'")!
        }

        try await undo.perform(label: "Change theme") { scope, _ in
            try scope.update("setting", id: id, set: ["value_json": "\"light\""])
        }
        #expect(try await value(fixture, key: "theme") == "\"light\"")

        _ = try await undo.undo()
        #expect(try await value(fixture, key: "theme") == "\"dark\"")
    }

    @Test("Undoing a hard delete restores the row at its original rowid")
    func undoDelete() async throws {
        let (fixture, undo, _) = try make()
        defer { fixture.cleanUp() }

        try await undo.perform(label: "Add") { scope, _ in
            try scope.insert(into: "setting",
                             values: ["key": "theme", "value_json": "\"dark\"", "updated_at": 0])
        }
        let id = try await fixture.database.read { db in
            try Int64.fetchOne(db, sql: "SELECT rowid FROM setting WHERE key = 'theme'")!
        }

        try await undo.perform(label: "Delete theme") { scope, _ in
            try scope.delete("setting", id: id)
        }
        #expect(try await count(fixture, "setting") == 0)

        _ = try await undo.undo()

        // Same rowid matters: anything still referencing it lines up again.
        let restored = try await fixture.database.read { db in
            try Int64.fetchOne(db, sql: "SELECT rowid FROM setting WHERE key = 'theme'")
        }
        #expect(restored == id)
        #expect(try await value(fixture, key: "theme") == "\"dark\"")
    }

    @Test("A group undoes atomically, not row by row")
    func groupIsAtomic() async throws {
        let (fixture, undo, _) = try make()
        defer { fixture.cleanUp() }

        try await undo.perform(label: "Add three") { scope, _ in
            for i in 1...3 {
                try scope.insert(into: "setting",
                                 values: ["key": "k\(i)", "value_json": "\(i)", "updated_at": 0])
            }
        }
        #expect(try await count(fixture, "setting") == 3)

        _ = try await undo.undo()
        #expect(try await count(fixture, "setting") == 0)   // all three, or the test is wrong
    }

    @Test("Redo reapplies, and a new action clears the redo stack")
    func redo() async throws {
        let (fixture, undo, _) = try make()
        defer { fixture.cleanUp() }

        try await undo.perform(label: "Add A") { scope, _ in
            try scope.insert(into: "setting",
                             values: ["key": "a", "value_json": "1", "updated_at": 0])
        }
        _ = try await undo.undo()
        #expect(try await count(fixture, "setting") == 0)

        let label = try await undo.redo()
        #expect(label == "Add A")
        #expect(try await count(fixture, "setting") == 1)

        _ = try await undo.undo()
        // Branching: redoing after this would apply an inverse against a state that no
        // longer exists, so the stack must be gone.
        try await undo.perform(label: "Add B") { scope, _ in
            try scope.insert(into: "setting",
                             values: ["key": "b", "value_json": "2", "updated_at": 0])
        }
        #expect(await undo.canRedo == false)
        #expect(try await undo.redo() == nil)
    }

    @Test("Undo survives a new coordinator — the journal is on disk, not in memory")
    func survivesRelaunch() async throws {
        let (fixture, undo, clock) = try make()
        defer { fixture.cleanUp() }

        try await undo.perform(label: "Add before quit") { scope, _ in
            try scope.insert(into: "setting",
                             values: ["key": "x", "value_json": "1", "updated_at": 0])
        }

        // This is the whole reason change_log exists rather than UndoManager alone.
        let afterRelaunch = UndoCoordinator(database: fixture.database, clock: clock)
        #expect(await afterRelaunch.canUndo)
        #expect(try await afterRelaunch.undo() == "Add before quit")
        #expect(try await count(fixture, "setting") == 0)
    }

    @Test("Undo is last-in-first-out across separate actions")
    func lifo() async throws {
        let (fixture, undo, _) = try make()
        defer { fixture.cleanUp() }

        for key in ["a", "b", "c"] {
            try await undo.perform(label: "Add \(key)") { scope, _ in
                try scope.insert(into: "setting",
                                 values: ["key": key, "value_json": "1", "updated_at": 0])
            }
        }

        #expect(try await undo.undo() == "Add c")
        #expect(try await undo.undo() == "Add b")
        #expect(try await count(fixture, "setting") == 1)
    }

    @Test("History reports each action once, newest first")
    func history() async throws {
        let (fixture, undo, _) = try make()
        defer { fixture.cleanUp() }

        try await undo.perform(label: "First") { scope, _ in
            try scope.insert(into: "setting", values: ["key": "a", "value_json": "1", "updated_at": 0])
        }
        try await undo.perform(label: "Second") { scope, _ in
            for k in ["b", "c"] {
                try scope.insert(into: "setting", values: ["key": k, "value_json": "1", "updated_at": 0])
            }
        }

        let entries = try await undo.history()
        #expect(entries.map(\.label) == ["Second", "First"])
        #expect(entries[0].changeCount == 2)
        #expect(entries.allSatisfy { !$0.isUndone })
    }

    @Test("Undoing an edit does not cascade-delete dependent rows")
    func undoDoesNotCascade() async throws {
        let (fixture, undo, _) = try make()
        defer { fixture.cleanUp() }

        // `INSERT OR REPLACE` resolves a conflict by DELETING the existing row first, and
        // that delete fires ON DELETE CASCADE. Undoing an edit to a concept would therefore
        // silently destroy every edge attached to it — data loss caused by the undo system,
        // which is about the worst bug this subsystem could have.
        try await fixture.database.write { db in
            try db.execute(sql: """
                INSERT INTO domain (uuid, name, sort_order, is_builtin, created_at, updated_at)
                VALUES ('d', 'D', 0, 0, 0, 0)
                """)
            try db.execute(sql: """
                INSERT INTO skill (uuid, domain_id, name, status, created_at, updated_at)
                VALUES ('s', 1, 'S', 'active', 0, 0)
                """)
            for name in ["A", "B"] {
                try db.execute(sql: """
                    INSERT INTO concept (uuid, skill_id, name, created_at, updated_at)
                    VALUES (?, 1, ?, 0, 0)
                    """, arguments: [name, name])
            }
            try db.execute(sql: """
                INSERT INTO concept_edge (from_id, to_id, kind, created_at)
                VALUES (1, 2, 'prerequisite', 0)
                """)
        }

        try await undo.perform(label: "Edit A") { scope, _ in
            try scope.update("concept", id: 1, set: ["summary": "edited"])
        }
        _ = try await undo.undo()

        let edges = try await fixture.database.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM concept_edge") ?? -1
        }
        #expect(edges == 1, "undo must not destroy rows that reference the row it restores")
    }

    // MARK: - Helpers

    private func count(_ fixture: Fixtures.TestDatabase, _ table: String) async throws -> Int {
        try await fixture.database.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)") ?? -1
        }
    }

    private func value(_ fixture: Fixtures.TestDatabase, key: String) async throws -> String? {
        try await fixture.database.read { db in
            try String.fetchOne(db, sql: "SELECT value_json FROM setting WHERE key = ?",
                                arguments: [key])
        }
    }
}
