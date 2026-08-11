import Foundation
import GRDB
import LearningCore
import OSLog

/// Reads and writes the knowledge structure.
///
/// Returns domain types and writes SQL — no query DSL over SQLite (`CLAUDE.md`). Every
/// destructive operation goes through `UndoCoordinator`, so deleting a concept is always
/// recoverable and always says so.
public actor KnowledgeRepository {
    private let database: AppDatabase
    private let undo: UndoCoordinator
    private let events: SQLiteEventJournal
    private let clock: any Clock
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "knowledge")

    public init(database: AppDatabase, undo: UndoCoordinator,
                events: SQLiteEventJournal, clock: any Clock) {
        self.database = database
        self.undo = undo
        self.events = events
        self.clock = clock
    }

    public enum Failure: Error, Equatable {
        /// The edge would make the prerequisite graph cyclic.
        case wouldCreateCycle(from: Int64, to: Int64)
        case notFound(String)
        case duplicateName(String)
    }

    // MARK: - Domains

    public func domains() async throws -> [Domain] {
        try await database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM domain WHERE deleted_at IS NULL ORDER BY sort_order, name
                """).map(Self.decodeDomain)
        }
    }

    // MARK: - Skills

    public func skills(includeArchived: Bool = false) async throws -> [Skill] {
        try await database.read { db in
            let clause = includeArchived ? "" : "AND status != 'archived'"
            return try Row.fetchAll(db, sql: """
                SELECT * FROM skill WHERE deleted_at IS NULL \(clause)
                ORDER BY last_studied_at DESC NULLS LAST, name
                """).map(Self.decodeSkill)
        }
    }

    public func skill(id: Int64) async throws -> Skill? {
        try await database.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM skill WHERE id = ? AND deleted_at IS NULL",
                             arguments: [id]).map(Self.decodeSkill)
        }
    }

    @discardableResult
    public func createSkill(domainID: Int64, name: String, summary: String? = nil,
                            goal: String? = nil) async throws -> Int64 {
        let now = Timestamp(clock.now).millis
        let id = try await undo.perform(label: "Add skill “\(name)”") { scope, _ in
            try scope.insert(into: "skill", values: [
                "uuid": UUID().uuidString.databaseValue,
                "domain_id": domainID.databaseValue,
                "name": name.databaseValue,
                "summary": summary?.databaseValue ?? .null,
                "goal": goal?.databaseValue ?? .null,
                "status": SkillStatus.active.rawValue.databaseValue,
                "created_at": now.databaseValue, "updated_at": now.databaseValue,
            ])
        }
        await events.append(DomainEvent(at: Timestamp(clock.now), kind: .skillCreated,
                                        skillID: id, payload: ["name": .string(name)]))
        return id
    }

    public func deleteSkill(id: Int64, name: String) async throws {
        try await undo.perform(label: "Delete skill “\(name)”") { scope, _ in
            try scope.softDelete("skill", id: id)
        }
    }

    // MARK: - Concepts

    public func concepts(forSkill skillID: Int64) async throws -> [Concept] {
        try await database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM concept WHERE skill_id = ? AND deleted_at IS NULL
                ORDER BY depth, name
                """, arguments: [skillID]).map(Self.decodeConcept)
        }
    }

    public func concept(id: Int64) async throws -> Concept? {
        try await database.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM concept WHERE id = ? AND deleted_at IS NULL",
                             arguments: [id]).map(Self.decodeConcept)
        }
    }

    public func edges(forSkill skillID: Int64) async throws -> [ConceptEdge] {
        try await database.read { db in
            // Both endpoints must be alive: a soft-deleted concept must not keep gating
            // things from beyond the grave.
            try Row.fetchAll(db, sql: """
                SELECT e.* FROM concept_edge e
                JOIN concept a ON a.id = e.from_id AND a.deleted_at IS NULL
                JOIN concept b ON b.id = e.to_id   AND b.deleted_at IS NULL
                WHERE a.skill_id = ? AND b.skill_id = ?
                """, arguments: [skillID, skillID]).map(Self.decodeEdge)
        }
    }

    /// The graph plus its mastery projection — what every screen and analyser actually wants.
    public func graph(forSkill skillID: Int64) async throws -> (ConceptGraph, [Int64: Mastery]) {
        async let concepts = concepts(forSkill: skillID)
        async let edges = edges(forSkill: skillID)
        async let masteries = masteries(forSkill: skillID)
        return (ConceptGraph(concepts: try await concepts, edges: try await edges),
                try await masteries)
    }

    @discardableResult
    public func createConcept(skillID: Int64, name: String, summary: String? = nil,
                              difficulty: DifficultyBand = .medium,
                              estimatedMinutes: Int = 30,
                              origin: Origin = .user) async throws -> Int64 {
        let now = Timestamp(clock.now).millis
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Failure.duplicateName(name) }

        if try await conceptExists(skillID: skillID, name: trimmed) {
            throw Failure.duplicateName(trimmed)
        }

        return try await undo.perform(label: "Add concept “\(trimmed)”") { scope, _ in
            try scope.insert(into: "concept", values: [
                "uuid": UUID().uuidString.databaseValue,
                "skill_id": skillID.databaseValue,
                "name": trimmed.databaseValue,
                "summary": summary?.databaseValue ?? .null,
                "difficulty_band": difficulty.rawValue.databaseValue,
                "est_minutes": estimatedMinutes.databaseValue,
                "origin": origin.rawValue.databaseValue,
                "user_state": ConceptUserState.normal.rawValue.databaseValue,
                "created_at": now.databaseValue, "updated_at": now.databaseValue,
            ])
        }
    }

    public func updateConcept(id: Int64, name: String? = nil, summary: String? = nil,
                              difficulty: DifficultyBand? = nil,
                              estimatedMinutes: Int? = nil) async throws {
        var edits: [String: any DatabaseValueConvertible & Sendable] = [
            "updated_at": Timestamp(clock.now).millis.databaseValue,
            // A hand edit is a statement of intent, and regeneration must never overwrite
            // it (FR-KNW-06).
            "origin": Origin.user.rawValue.databaseValue,
        ]
        if let name { edits["name"] = name.databaseValue }
        if let summary { edits["summary"] = summary.databaseValue }
        if let difficulty { edits["difficulty_band"] = difficulty.rawValue.databaseValue }
        if let estimatedMinutes { edits["est_minutes"] = estimatedMinutes.databaseValue }

        let values = edits
        try await undo.perform(label: "Edit concept") { scope, _ in
            try scope.update("concept", id: id, set: values)
        }
    }

    public func setUserState(_ state: ConceptUserState, conceptID: Int64,
                             name: String) async throws {
        let now = Timestamp(clock.now).millis
        let label = switch state {
        case .known:       "Mark “\(name)” as known"
        case .notRelevant: "Skip “\(name)”"
        case .focus:       "Focus on “\(name)”"
        case .normal:      "Reset “\(name)”"
        }

        try await undo.perform(label: label) { scope, _ in
            try scope.update("concept", id: conceptID, set: [
                "user_state": state.rawValue.databaseValue,
                "updated_at": now.databaseValue,
            ])
        }
    }

    public func deleteConcept(id: Int64, name: String) async throws {
        try await undo.perform(label: "Delete concept “\(name)”") { scope, _ in
            try scope.softDelete("concept", id: id)
        }
    }

    // MARK: - Edges

    /// Adds an edge, refusing any prerequisite that would close a cycle.
    ///
    /// Checked before the write rather than repaired after: a user drawing an edge by hand
    /// wants to be told "that's circular", not to have a different edge silently deleted.
    public func addEdge(from: Int64, to: Int64, kind: EdgeKind = .prerequisite,
                        weight: Double = 1.0, skillID: Int64) async throws {
        if kind.constrainsOrder {
            let (graph, _) = try await graph(forSkill: skillID)
            let candidate = ConceptEdge(fromID: from, toID: to, kind: kind, weight: weight)
            let probe = ConceptGraph(concepts: Array(graph.concepts.values),
                                     edges: graph.edges + [candidate])
            guard !probe.hasCycle else { throw Failure.wouldCreateCycle(from: from, to: to) }
        }

        let createdAt = Timestamp(clock.now).millis
        try await undo.perform(label: "Add prerequisite") { scope, _ in
            try scope.insert(into: "concept_edge", values: [
                "from_id": from.databaseValue, "to_id": to.databaseValue,
                "kind": kind.rawValue.databaseValue, "weight": weight.databaseValue,
                "origin": Origin.user.rawValue.databaseValue,
                "created_at": createdAt.databaseValue,
            ])
        }
        try await recomputeDepths(skillID: skillID)
    }

    public func removeEdge(from: Int64, to: Int64, kind: EdgeKind = .prerequisite,
                           skillID: Int64) async throws {
        let id = try await database.read { db in
            try Int64.fetchOne(db, sql: """
                SELECT id FROM concept_edge WHERE from_id = ? AND to_id = ? AND kind = ?
                """, arguments: [from, to, kind.rawValue])
        }
        guard let id else { throw Failure.notFound("edge \(from)→\(to)") }

        try await undo.perform(label: "Remove prerequisite") { scope, _ in
            try scope.delete("concept_edge", id: id)
        }
        try await recomputeDepths(skillID: skillID)
    }

    /// Recomputes the cached topological depth for every concept in a skill.
    ///
    /// `depth` is derived and only cached so the skill overview can group without loading
    /// the whole graph. Stale depths are cosmetic, never load-bearing.
    public func recomputeDepths(skillID: Int64) async throws {
        let concepts = try await concepts(forSkill: skillID)
        let edges = try await edges(forSkill: skillID)
        let depths = ConceptGraph(concepts: concepts, edges: edges).depths()
        guard !depths.isEmpty else { return }

        _ = try await database.write { db in
            for (id, depth) in depths {
                try db.execute(sql: "UPDATE concept SET depth = ? WHERE id = ?",
                               arguments: [depth, id])
            }
        }
    }

    // MARK: - Mastery

    public func masteries(forSkill skillID: Int64) async throws -> [Int64: Mastery] {
        // Decoded inside the closure: GRDB's `Row` is tied to its statement and is
        // deliberately not Sendable, so it must never escape the read.
        try await database.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT m.* FROM concept_mastery m
                JOIN concept c ON c.id = m.concept_id AND c.deleted_at IS NULL
                WHERE c.skill_id = ?
                """, arguments: [skillID])
            return Dictionary(uniqueKeysWithValues: rows.map {
                ($0["concept_id"] as Int64, Self.decodeMastery($0))
            })
        }
    }

    /// Writes the projection for one concept.
    public func setMastery(_ mastery: Mastery, conceptID: Int64) async throws {
        let now = Timestamp(clock.now).millis
        _ = try await database.write { db in
            try db.execute(sql: """
                INSERT INTO concept_mastery
                    (concept_id, theta, theta_se, evidence_n, retention_est, coverage,
                     card_count, mastery_score, is_propagated, computed_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(concept_id) DO UPDATE SET
                    theta = excluded.theta, theta_se = excluded.theta_se,
                    evidence_n = excluded.evidence_n, retention_est = excluded.retention_est,
                    coverage = excluded.coverage, card_count = excluded.card_count,
                    mastery_score = excluded.mastery_score,
                    is_propagated = excluded.is_propagated, computed_at = excluded.computed_at
                """,
                arguments: [conceptID, mastery.theta, mastery.thetaSE, mastery.evidenceCount,
                            mastery.hasRetentionData ? mastery.retention : nil,
                            mastery.coverage, mastery.hasRetentionData ? 1 : 0,
                            mastery.score, mastery.isPropagated ? 1 : 0, now])
        }
    }

    private func conceptExists(skillID: Int64, name: String) async throws -> Bool {
        try await database.read { db in
            try Int.fetchOne(db, sql: """
                SELECT count(*) FROM concept
                WHERE skill_id = ? AND name = ? AND deleted_at IS NULL
                """, arguments: [skillID, name]) ?? 0 > 0
        }
    }

    // MARK: - Decoding

    private static func decodeDomain(_ row: Row) -> Domain {
        Domain(id: row["id"], uuid: UUID(uuidString: row["uuid"]) ?? UUID(),
               name: row["name"], icon: row["icon"], colorHex: row["color_hex"],
               sortOrder: row["sort_order"], isBuiltIn: (row["is_builtin"] as Int) == 1)
    }

    private static func decodeSkill(_ row: Row) -> Skill {
        Skill(id: row["id"], uuid: UUID(uuidString: row["uuid"]) ?? UUID(),
              domainID: row["domain_id"], name: row["name"], summary: row["summary"],
              goal: row["goal"],
              targetDate: (row["target_date"] as Int64?).map(Timestamp.init(millis:)),
              status: SkillStatus(rawValue: row["status"]) ?? .active,
              weeklyMinutesTarget: row["weekly_minutes_target"],
              diagnosticDoneAt: (row["diagnostic_done_at"] as Int64?).map(Timestamp.init(millis:)),
              lastStudiedAt: (row["last_studied_at"] as Int64?).map(Timestamp.init(millis:)))
    }

    private static func decodeConcept(_ row: Row) -> Concept {
        Concept(id: row["id"], uuid: UUID(uuidString: row["uuid"]) ?? UUID(),
                skillID: row["skill_id"], name: row["name"], summary: row["summary"],
                difficulty: DifficultyBand(rawValue: row["difficulty_band"]) ?? .medium,
                estimatedMinutes: row["est_minutes"], depth: row["depth"],
                origin: Origin(rawValue: row["origin"]) ?? .ai,
                userState: ConceptUserState(rawValue: row["user_state"]) ?? .normal)
    }

    private static func decodeEdge(_ row: Row) -> ConceptEdge {
        ConceptEdge(fromID: row["from_id"], toID: row["to_id"],
                    kind: EdgeKind(rawValue: row["kind"]) ?? .prerequisite,
                    weight: row["weight"], origin: Origin(rawValue: row["origin"]) ?? .ai)
    }

    private static func decodeMastery(_ row: Row) -> Mastery {
        let retention: Double? = row["retention_est"]
        let lastPractised: Int64? = row["last_practised_at"]
        return Mastery(
            theta: row["theta"], thetaSE: row["theta_se"],
            retention: retention ?? 0, coverage: row["coverage"],
            recency: 0,
            evidenceCount: row["evidence_n"],
            isPropagated: (row["is_propagated"] as Int) == 1,
            hasRetentionData: retention != nil,
            hasCoverageData: (row["subtopics_total"] as Int) > 0,
            hasRecencyData: lastPractised != nil
        )
    }
}
