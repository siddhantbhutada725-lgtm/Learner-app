import Foundation
import GRDB
import LearningCore
import OSLog

/// Application-level undo (ADR-010).
///
/// `UndoManager` handles text editing inside a field — free, native, expected. It is also
/// in-memory, so it forgets everything on quit, which is precisely when you most want undo
/// ("I deleted that skill yesterday"). This is the other tier: an inverse-operation journal
/// in `change_log`, plus soft deletion, both of which survive relaunch.
///
/// One user action is one group. Undo replays a group's inverse operations in reverse order
/// inside a single transaction, so a partially-undone state is not reachable.
public actor UndoCoordinator {
    private let database: AppDatabase
    private let clock: any Clock
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "undo")

    /// Groups undone but not yet superseded, newest last. Cleared by any new action —
    /// redoing after branching would apply an inverse against a state that no longer exists.
    private var redoStack: [String] = []

    public init(database: AppDatabase, clock: any Clock) {
        self.database = database
        self.clock = clock
    }

    // MARK: - Performing

    /// Runs `body` as one undoable action.
    ///
    /// Every mutation inside must go through the supplied `UndoScope`; anything written
    /// directly against the `Database` is invisible to undo and will not be reverted.
    @discardableResult
    public func perform<T: Sendable>(
        label: String,
        durable: Bool = false,
        _ body: @Sendable @escaping (UndoScope, GRDB.Database) throws -> T
    ) async throws -> T {
        let group = UUID().uuidString
        let at = Timestamp(clock.now).millis

        let work: @Sendable (GRDB.Database) throws -> T = { db in
            let scope = UndoScope(db: db, group: group, label: label, at: at)
            return try body(scope, db)
        }

        let result = durable
            ? try await database.writeDurable(work)
            : try await database.write(work)

        redoStack.removeAll()
        return result
    }

    // MARK: - Undo / redo

    public var canUndo: Bool {
        get async { ((try? await lastUndoableGroup()) ?? nil) != nil }
    }

    public var canRedo: Bool {
        get async { !redoStack.isEmpty }
    }

    /// Reverts the most recent action. Returns its label, for the toast.
    @discardableResult
    public func undo() async throws -> String? {
        guard let group = try await lastUndoableGroup() else { return nil }
        let label = try await revert(group: group, undoing: true)
        redoStack.append(group)
        logger.info("undid \(label, privacy: .public)")
        return label
    }

    @discardableResult
    public func redo() async throws -> String? {
        guard let group = redoStack.popLast() else { return nil }
        let label = try await revert(group: group, undoing: false)
        logger.info("redid \(label, privacy: .public)")
        return label
    }

    public struct Entry: Sendable, Identifiable, Equatable {
        public let id: String
        public let label: String
        public let at: Timestamp
        public let changeCount: Int
        public let isUndone: Bool
    }

    /// Recent actions, newest first — the visible history in Settings › Diagnostics.
    public func history(limit: Int = 200) async throws -> [Entry] {
        try await database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT group_uuid, label, min(at) AS at, count(*) AS n,
                       max(undone_at IS NOT NULL) AS undone
                FROM change_log
                GROUP BY group_uuid
                ORDER BY min(id) DESC
                LIMIT ?
                """, arguments: [limit])
            .map {
                Entry(id: $0["group_uuid"], label: $0["label"],
                      at: Timestamp(millis: $0["at"]),
                      changeCount: $0["n"], isUndone: ($0["undone"] as Int) == 1)
            }
        }
    }

    // MARK: - Internals

    private func lastUndoableGroup() async throws -> String? {
        try await database.read { db in
            try String.fetchOne(db, sql: """
                SELECT group_uuid FROM change_log
                WHERE undone_at IS NULL
                GROUP BY group_uuid
                ORDER BY min(id) DESC
                LIMIT 1
                """)
        }
    }

    /// Applies a group's changes in the given direction, in one transaction.
    private func revert(group: String, undoing: Bool) async throws -> String {
        let now = Timestamp(clock.now).millis

        return try await database.writeDurable { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM change_log WHERE group_uuid = ?
                    ORDER BY id \(undoing ? "DESC" : "ASC")
                    """,
                arguments: [group]
            )
            guard let label: String = rows.first?["label"] else {
                throw UndoError.groupNotFound(group)
            }

            for row in rows {
                let table = RowJSON.quoted(row["table_name"])
                let rowID: Int64 = row["row_id"]
                let operation: String = row["operation"]

                // Undoing walks the operation backwards; redoing re-applies it forwards.
                let target: String? = undoing ? row["before_json"] : row["after_json"]
                let effectiveOp = undoing ? Self.inverse(of: operation) : operation

                switch effectiveOp {
                case "delete":
                    try db.execute(sql: "DELETE FROM \(table) WHERE rowid = ?", arguments: [rowID])

                case "insert", "update":
                    guard let json = target else {
                        throw UndoError.missingSnapshot(table: row["table_name"], rowID: rowID)
                    }
                    try Self.restore(db, table: table, rowID: rowID,
                                     values: try RowJSON.decode(json))

                default:
                    throw UndoError.unknownOperation(operation)
                }
            }

            try db.execute(
                sql: "UPDATE change_log SET undone_at = ? WHERE group_uuid = ?",
                arguments: [undoing ? now : nil, group]
            )
            return label
        }
    }

    private static func inverse(of operation: String) -> String {
        switch operation {
        case "insert": return "delete"
        case "delete": return "insert"
        default:       return "update"
        }
    }

    /// Writes `values` at `rowID`, whether or not the row currently exists.
    ///
    /// **Not `INSERT OR REPLACE`.** REPLACE resolves a conflict by *deleting* the existing
    /// row and inserting a new one, and that delete fires `ON DELETE CASCADE`. Undoing an
    /// edit to a concept would therefore silently destroy every edge attached to it — the
    /// exact class of data loss this whole subsystem exists to prevent. Existing rows are
    /// updated in place; only a genuinely missing row is inserted.
    private static func restore(
        _ db: GRDB.Database,
        table: String,
        rowID: Int64,
        values: [String: JSONValue]
    ) throws {
        let exists = try Bool.fetchOne(
            db, sql: "SELECT EXISTS(SELECT 1 FROM \(table) WHERE rowid = ?)", arguments: [rowID]
        ) ?? false

        let columns = values.keys.sorted()
        let arguments = columns.map { RowJSON.databaseValue(from: values[$0]!) }

        if exists {
            let assignments = columns.map { "\(RowJSON.quoted($0)) = ?" }.joined(separator: ", ")
            try db.execute(
                sql: "UPDATE \(table) SET \(assignments) WHERE rowid = ?",
                arguments: StatementArguments(arguments + [rowID.databaseValue])
            )
        } else {
            // Undoing a delete: recreate at the original rowid so anything still
            // referencing it lines up again.
            var insertColumns = columns
            var insertArguments = arguments
            if !insertColumns.contains("id") {
                insertColumns.append("rowid")
                insertArguments.append(rowID.databaseValue)
            }
            let columnList = insertColumns.map(RowJSON.quoted).joined(separator: ", ")
            let placeholders = insertColumns.map { _ in "?" }.joined(separator: ", ")
            try db.execute(
                sql: "INSERT INTO \(table) (\(columnList)) VALUES (\(placeholders))",
                arguments: StatementArguments(insertArguments)
            )
        }
    }
}

public enum UndoError: Error, Equatable {
    case groupNotFound(String)
    case missingSnapshot(table: String, rowID: Int64)
    case unknownOperation(String)
}

// MARK: - Scope

/// The recording surface for one undoable action.
///
/// Mutations go through these methods so that before/after snapshots are captured
/// automatically. That is what keeps `change_log` generic — a new table becomes undoable the
/// moment it exists, with no bespoke inverse-operation code to write and forget.
///
/// Not `Sendable`, deliberately: it holds a `GRDB.Database`, which is bound to its
/// connection's queue. The scope is created and consumed entirely inside one write closure
/// and must never escape it.
public struct UndoScope {
    let db: GRDB.Database
    let group: String
    let label: String
    let at: Int64

    /// Values are constrained to `& Sendable` so the dictionary can cross into the
    /// writer's `@Sendable` closure — a plain `any DatabaseValueConvertible` existential
    /// cannot. `String`, `Int`, `Double`, and `DatabaseValue` all qualify, so call sites
    /// keep writing ordinary dictionary literals.
    @discardableResult
    public func insert(
        into table: String,
        values: [String: any DatabaseValueConvertible & Sendable]
    ) throws -> Int64 {
        let columns = values.keys.sorted()
        let columnList = columns.map(RowJSON.quoted).joined(separator: ", ")
        let placeholders = columns.map { _ in "?" }.joined(separator: ", ")

        try db.execute(
            sql: "INSERT INTO \(RowJSON.quoted(table)) (\(columnList)) VALUES (\(placeholders))",
            arguments: StatementArguments(columns.map { values[$0]!.databaseValue })
        )

        let rowID = db.lastInsertedRowID
        try journal(table: table, rowID: rowID, operation: "insert",
                    before: nil, after: RowJSON.snapshot(db, table: table, id: rowID))
        return rowID
    }

    public func update(
        _ table: String,
        id: Int64,
        set values: [String: any DatabaseValueConvertible & Sendable]
    ) throws {
        let before = try RowJSON.snapshot(db, table: table, id: id)

        let assignments = values.keys.sorted()
            .map { "\(RowJSON.quoted($0)) = ?" }
            .joined(separator: ", ")
        try db.execute(
            sql: "UPDATE \(RowJSON.quoted(table)) SET \(assignments) WHERE rowid = ?",
            arguments: StatementArguments(
                values.keys.sorted().map { values[$0]!.databaseValue } + [id.databaseValue]
            )
        )

        try journal(table: table, rowID: id, operation: "update",
                    before: before, after: RowJSON.snapshot(db, table: table, id: id))
    }

    /// Soft delete. The row stays; `deleted_at` is set and every read filters it.
    ///
    /// Use this for anything the user can see. Disk is cheap and a hard delete you cannot
    /// take back is the thing that makes people afraid to press buttons.
    public func softDelete(_ table: String, id: Int64) throws {
        try update(table, id: id, set: ["deleted_at": at])
    }

    /// Hard delete, still undoable — the full row is snapshotted first.
    ///
    /// For rows with no `deleted_at` column. Prefer `softDelete` where one exists.
    public func delete(_ table: String, id: Int64) throws {
        let before = try RowJSON.snapshot(db, table: table, id: id)
        try db.execute(sql: "DELETE FROM \(RowJSON.quoted(table)) WHERE rowid = ?", arguments: [id])
        try journal(table: table, rowID: id, operation: "delete", before: before, after: nil)
    }

    private func journal(
        table: String,
        rowID: Int64,
        operation: String,
        before: [String: JSONValue]?,
        after: [String: JSONValue]?
    ) throws {
        try db.execute(
            sql: """
                INSERT INTO change_log
                    (group_uuid, label, table_name, row_id, operation, before_json, after_json, at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                group, label, table, rowID, operation,
                try before.map(RowJSON.encodeToString),
                try after.map(RowJSON.encodeToString),
                at,
            ]
        )
    }
}
