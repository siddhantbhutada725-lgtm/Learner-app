import Foundation
import GRDB
import LearningCore
import OSLog

/// Persists roadmaps and the day-by-day plan.
///
/// Regeneration supersedes rather than overwrites: the previous roadmap keeps its rows and
/// loses `is_current`. A plan you followed for three weeks is history worth keeping, and
/// "what was I supposed to be doing in March" should stay answerable.
public actor RoadmapRepository {
    private let database: AppDatabase
    private let undo: UndoCoordinator
    private let events: SQLiteEventJournal
    private let clock: any Clock
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "roadmap")

    public init(database: AppDatabase, undo: UndoCoordinator,
                events: SQLiteEventJournal, clock: any Clock) {
        self.database = database
        self.undo = undo
        self.events = events
        self.clock = clock
    }

    public enum Failure: Error, Equatable {
        case notFound(Int64)
    }

    /// A roadmap with everything hanging off it.
    public struct Loaded: Sendable {
        public let roadmap: Roadmap
        public let nodes: [RoadmapNode]
        public let days: [PlanDay]

        public func day(_ key: DateKey) -> PlanDay? { days.first { $0.dateKey == key } }
    }

    // MARK: - Writing

    /// Stores a blueprint as the current roadmap for a skill.
    ///
    /// `generatedBy` is `nil` when `RoadmapBuilder` produced it with no model involved —
    /// which is a fact worth keeping, because "the plan the machine wrote" and "the plan
    /// arithmetic wrote" deserve different amounts of scrutiny from the user.
    @discardableResult
    public func save(_ blueprint: RoadmapBuilder.Blueprint, skillID: Int64,
                     horizonDays: Int = 30, generatedBy: String? = nil,
                     promptVersion: String? = nil) async throws -> Int64 {
        let now = Timestamp(clock.now).millis
        let nodes = blueprint.nodes
        let days = blueprint.days
        let rationale = blueprint.rationale

        let roadmapID = try await undo.perform(label: "Generate roadmap") { scope, db in
            let previous = try Int.fetchOne(db, sql: """
                SELECT MAX(version) FROM roadmap WHERE skill_id = ?
                """, arguments: [skillID]) ?? 0

            // Supersede rather than delete. Not routed through `scope` because undoing the
            // generation restores the row it superseded anyway, and journalling one update
            // per historical roadmap would bloat the change log for no gain.
            try db.execute(sql: """
                UPDATE roadmap SET is_current = 0 WHERE skill_id = ? AND is_current = 1
                """, arguments: [skillID])

            let roadmapID = try scope.insert(into: "roadmap", values: [
                "skill_id": skillID, "version": previous + 1,
                "horizon_days": horizonDays,
                "generated_by": generatedBy?.databaseValue ?? .null,
                "prompt_version": promptVersion?.databaseValue ?? .null,
                "rationale_md": rationale, "is_current": 1, "created_at": now,
            ])

            // sortOrder → row id, so plan items can be linked to the nodes they came from.
            var nodeIDs: [Int: Int64] = [:]
            for node in nodes {
                nodeIDs[node.sortOrder] = try scope.insert(into: "roadmap_node", values: [
                    "roadmap_id": roadmapID,
                    "concept_id": node.conceptID?.databaseValue ?? .null,
                    "title": node.title, "kind": node.kind.rawValue,
                    "sort_order": node.sortOrder, "est_minutes": node.estimatedMinutes,
                    "is_milestone": node.isMilestone ? 1 : 0,
                    "status": node.status.rawValue,
                ])
            }

            for day in days {
                let dayID = try scope.insert(into: "plan_day", values: [
                    "roadmap_id": roadmapID, "date_key": Int(day.dateKey.value),
                    "planned_minutes": day.plannedMinutes,
                    "actual_minutes": day.actualMinutes, "status": day.status.rawValue,
                ])
                for item in day.items {
                    try scope.insert(into: "plan_item", values: [
                        "plan_day_id": dayID,
                        "node_id": item.nodeSortOrder.flatMap { nodeIDs[$0] }?.databaseValue ?? .null,
                        "concept_id": item.conceptID?.databaseValue ?? .null,
                        "title": item.title, "kind": item.kind.rawValue,
                        "est_minutes": item.estimatedMinutes,
                        "sort_order": item.sortOrder, "status": item.status.rawValue,
                    ])
                }
            }
            return roadmapID
        }

        let payload: [String: JSONValue] = [
            "nodes": .int(Int64(nodes.count)),
            "algorithmic": .bool(generatedBy == nil),
            "unscheduled": .int(Int64(blueprint.unscheduled.count)),
        ]
        await events.append(DomainEvent(at: Timestamp(clock.now), kind: .roadmapGenerated,
                                        skillID: skillID, payload: payload))
        return roadmapID
    }

    public func setItemStatus(_ status: PlanItemStatus, itemID: Int64,
                              title: String) async throws {
        try await undo.perform(label: "\(status == .done ? "Complete" : "Update") “\(title)”") {
            scope, _ in
            try scope.update("plan_item", id: itemID, set: ["status": status.rawValue])
        }
        if status == .done {
            await events.append(DomainEvent(at: Timestamp(clock.now),
                                            kind: .planItemCompleted,
                                            payload: ["title": .string(title)]))
        }
    }

    public func setNodeStatus(_ status: RoadmapNodeStatus, nodeID: Int64) async throws {
        try await undo.perform(label: "Update roadmap step") { scope, _ in
            try scope.update("roadmap_node", id: nodeID, set: ["status": status.rawValue])
        }
    }

    /// Records time actually spent against a day, and lets the day's status follow from it.
    public func recordMinutes(_ minutes: Int, dayID: Int64) async throws {
        try await database.write { db in
            try db.execute(sql: """
                UPDATE plan_day
                   SET actual_minutes = actual_minutes + ?,
                       status = CASE
                         WHEN status = 'rest' THEN 'rest'
                         WHEN actual_minutes + ? >= planned_minutes THEN 'done'
                         WHEN actual_minutes + ? > 0 THEN 'partial'
                         ELSE status END
                 WHERE id = ?
                """, arguments: [minutes, minutes, minutes, dayID])
        }
    }

    /// Marks past days that were planned and never touched. Drives the "you're behind"
    /// nudge, and is the input to replanning.
    public func markMissedDays(before key: DateKey, roadmapID: Int64) async throws {
        try await database.write { db in
            try db.execute(sql: """
                UPDATE plan_day SET status = 'missed'
                 WHERE roadmap_id = ? AND date_key < ? AND status = 'planned'
                   AND actual_minutes = 0
                """, arguments: [roadmapID, Int(key.value)])
        }
    }

    // MARK: - Reading

    public func current(forSkill skillID: Int64) async throws -> Loaded? {
        guard let roadmap = try await database.read({ db in
            try Row.fetchOne(db, sql: """
                SELECT * FROM roadmap WHERE skill_id = ? AND is_current = 1
                ORDER BY version DESC LIMIT 1
                """, arguments: [skillID]).map(Self.decodeRoadmap)
        }) else { return nil }
        return try await load(roadmap)
    }

    public func roadmap(id: Int64) async throws -> Loaded? {
        guard let roadmap = try await database.read({ db in
            try Row.fetchOne(db, sql: "SELECT * FROM roadmap WHERE id = ?",
                             arguments: [id]).map(Self.decodeRoadmap)
        }) else { return nil }
        return try await load(roadmap)
    }

    private func load(_ roadmap: Roadmap) async throws -> Loaded {
        try await database.read { db in
            let nodes = try Row.fetchAll(db, sql: """
                SELECT * FROM roadmap_node WHERE roadmap_id = ? ORDER BY sort_order
                """, arguments: [roadmap.id]).map(Self.decodeNode)

            // node_id → sort_order, so the domain type's `nodeSortOrder` link survives the
            // round trip without the caller needing to know row ids exist.
            let sortOrders = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0.sortOrder) })

            var itemsByDay: [Int64: [PlanItem]] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT i.* FROM plan_item i
                JOIN plan_day d ON d.id = i.plan_day_id
                WHERE d.roadmap_id = ? ORDER BY i.plan_day_id, i.sort_order
                """, arguments: [roadmap.id]) {
                let dayID: Int64 = row["plan_day_id"]
                itemsByDay[dayID, default: []].append(Self.decodeItem(row, sortOrders: sortOrders))
            }

            let days = try Row.fetchAll(db, sql: """
                SELECT * FROM plan_day WHERE roadmap_id = ? ORDER BY date_key
                """, arguments: [roadmap.id]).map { row in
                    Self.decodeDay(row, items: itemsByDay[row["id"] as Int64] ?? [])
                }

            return Loaded(roadmap: roadmap, nodes: nodes, days: days)
        }
    }

    /// The plan for one day — what Today asks for.
    public func day(_ key: DateKey, skillID: Int64) async throws -> PlanDay? {
        try await database.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT d.* FROM plan_day d
                JOIN roadmap r ON r.id = d.roadmap_id
                WHERE r.skill_id = ? AND r.is_current = 1 AND d.date_key = ?
                """, arguments: [skillID, Int(key.value)]) else { return nil }

            let items = try Row.fetchAll(db, sql: """
                SELECT * FROM plan_item WHERE plan_day_id = ? ORDER BY sort_order
                """, arguments: [row["id"] as Int64])
                .map { Self.decodeItem($0, sortOrders: [:]) }

            return Self.decodeDay(row, items: items)
        }
    }

    public func delete(roadmapID: Int64) async throws {
        try await undo.perform(label: "Delete roadmap") { scope, _ in
            // Hard delete: `roadmap` has no `deleted_at`, and the cascade takes its nodes,
            // days, and items with it. Still undoable — the row is snapshotted first.
            try scope.delete("roadmap", id: roadmapID)
        }
    }

    // MARK: - Decoding

    private static func decodeRoadmap(_ row: Row) -> Roadmap {
        Roadmap(id: row["id"], skillID: row["skill_id"], version: row["version"],
                horizonDays: row["horizon_days"], generatedBy: row["generated_by"],
                promptVersion: row["prompt_version"], rationale: row["rationale_md"],
                isCurrent: (row["is_current"] as Int) == 1,
                createdAt: Timestamp(millis: row["created_at"]))
    }

    private static func decodeNode(_ row: Row) -> RoadmapNode {
        RoadmapNode(id: row["id"], conceptID: row["concept_id"], title: row["title"],
                    kind: RoadmapNodeKind(rawValue: row["kind"]) ?? .learn,
                    sortOrder: row["sort_order"], estimatedMinutes: row["est_minutes"],
                    isMilestone: (row["is_milestone"] as Int) == 1,
                    status: RoadmapNodeStatus(rawValue: row["status"]) ?? .pending)
    }

    private static func decodeDay(_ row: Row, items: [PlanItem]) -> PlanDay {
        PlanDay(id: row["id"], dateKey: DateKey(value: Int32(row["date_key"] as Int)),
                plannedMinutes: row["planned_minutes"], actualMinutes: row["actual_minutes"],
                status: PlanDayStatus(rawValue: row["status"]) ?? .planned, items: items)
    }

    private static func decodeItem(_ row: Row, sortOrders: [Int64: Int]) -> PlanItem {
        PlanItem(id: row["id"],
                 nodeSortOrder: (row["node_id"] as Int64?).flatMap { sortOrders[$0] },
                 conceptID: row["concept_id"],
                 kind: PlanItemKind(rawValue: row["kind"]) ?? .learn,
                 estimatedMinutes: row["est_minutes"], sortOrder: row["sort_order"],
                 status: PlanItemStatus(rawValue: row["status"]) ?? .pending,
                 title: row["title"])
    }
}
