import Foundation
import GRDB
import LearningCore
import OSLog

/// The append-only journal (ADR-009).
///
/// Domain tables hold current state; this holds history. Rollups, mastery, and every metric
/// are projections of it — which is what makes a metric you invent in 2029 answerable over
/// data from 2026.
public actor SQLiteEventJournal: EventJournal {
    private let database: AppDatabase
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "events")

    public init(database: AppDatabase) {
        self.database = database
    }

    public func append(_ event: DomainEvent) async {
        await append([event])
    }

    public func append(_ events: [DomainEvent]) async {
        guard !events.isEmpty else { return }
        do {
            let rows = try events.map { try Self.encode($0) }
            try await database.write { db in
                for row in rows {
                    try db.execute(
                        sql: """
                            INSERT INTO event
                                (at, kind, skill_id, concept_id, session_id, item_id,
                                 card_id, payload_json, schema_version)
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                            """,
                        arguments: row
                    )
                }
            }
        } catch {
            // Deliberately swallowed. Losing an analytics event is acceptable; failing a
            // user's session because the journal write failed is not. See the protocol.
            logger.error("dropped \(events.count) event(s): \(error.localizedDescription)")
        }
    }

    public func query(
        kinds: [EventKind],
        from: Timestamp,
        to: Timestamp
    ) async throws -> [DomainEvent] {
        let kindStrings = kinds.map(\.rawValue)
        return try await database.read { db in
            let sql: String
            var arguments: StatementArguments = [from.millis, to.millis]

            if kindStrings.isEmpty {
                sql = "SELECT * FROM event WHERE at >= ? AND at <= ? ORDER BY at, id"
            } else {
                let placeholders = kindStrings.map { _ in "?" }.joined(separator: ",")
                sql = """
                    SELECT * FROM event
                    WHERE at >= ? AND at <= ? AND kind IN (\(placeholders))
                    ORDER BY at, id
                    """
                arguments += StatementArguments(kindStrings)
            }

            return try Row.fetchAll(db, sql: sql, arguments: arguments).map(Self.decode)
        }
    }

    /// Total row count, for Diagnostics and for the projection-rebuild progress bar.
    public func count() async throws -> Int {
        try await database.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM event") ?? 0
        }
    }

    // MARK: - Mapping

    private static func encode(_ event: DomainEvent) throws -> StatementArguments {
        [
            event.at.millis,
            event.kind.rawValue,
            event.skillID,
            event.conceptID,
            event.sessionID,
            event.itemID,
            event.cardID,
            try RowJSON.encodeToString(event.payload),
            event.schemaVersion,
        ]
    }

    private static func decode(_ row: Row) -> DomainEvent {
        // A payload that fails to decode is not worth losing the event over — the row's
        // identity, time, and kind are the parts every metric depends on.
        let payload = (try? RowJSON.decode(row["payload_json"] ?? "{}")) ?? [:]
        return DomainEvent(
            at: Timestamp(millis: row["at"]),
            kind: EventKind(rawValue: row["kind"]),
            skillID: row["skill_id"],
            conceptID: row["concept_id"],
            sessionID: row["session_id"],
            itemID: row["item_id"],
            cardID: row["card_id"],
            payload: payload,
            schemaVersion: row["schema_version"] ?? 1
        )
    }
}
