import Foundation
import GRDB
import LearningCore
import CryptoKit

public actor KnowledgeBaseRepository {
    public struct Document: Sendable, Identifiable, Equatable {
        public let id: Int64
        public let uuid: UUID
        public let title: String
        public let originalName: String
        public let uti: String
        public let byteSize: Int64
        public let sha256: String
        public let pageCount: Int?
        public let privacy: Privacy
        public let importState: ImportState
        public let errorMessage: String?
        public let importedAt: Timestamp
        public let updatedAt: Timestamp
        public enum Privacy: String, Sendable { case normal, privateValue = "private" }
        public enum ImportState: String, Sendable {
            case pending, extracting, chunking, embedding, ready, failed
        }
    }

    public struct Chunk: Sendable, Identifiable, Equatable {
        public let id: Int64
        public let documentID: Int64
        public let sortOrder: Int
        public let text: String
        public let tokenCount: Int
        public let headingPath: String?
        public let pageFrom: Int?
        public let pageTo: Int?
    }

    public struct SearchHit: Sendable, Equatable {
        public let chunkID: Int64
        public let documentID: Int64
        public let documentTitle: String
        public let headingPath: String?
        public let snippet: String
        public let rank: Double
    }

    public enum Failure: Error, Equatable {
        case invalidDocument
        case notFound
    }

    private let database: AppDatabase
    private let undo: UndoCoordinator
    private let clock: any Clock

    public init(database: AppDatabase, undo: UndoCoordinator, clock: any Clock) {
        self.database = database
        self.undo = undo
        self.clock = clock
    }

    public func documents() async throws -> [Document] {
        try await database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM document
                WHERE deleted_at IS NULL
                ORDER BY imported_at DESC
                """).map(Self.decodeDocument)
        }
    }

    @discardableResult
    public func insertDocument(title: String, originalName: String, uti: String,
                               byteSize: Int64, sha256: String,
                               privacy: Document.Privacy = .normal) async throws -> Int64 {
        guard !title.isEmpty, sha256.count == 64 else { throw Failure.invalidDocument }
        let now = Timestamp(clock.now).millis
        return try await database.write { db in
            try db.execute(sql: """
                INSERT INTO document
                    (uuid,title,original_name,uti,byte_size,sha256,privacy,import_state,
                     imported_at,updated_at)
                VALUES (?,?,?,?,?,?,?, 'pending', ?, ?)
                """, arguments: [UUID().uuidString, title, originalName, uti, byteSize,
                                 sha256, privacy.rawValue, now, now])
            return db.lastInsertedRowID
        }
    }

    public func updateImportState(documentID: Int64, state: Document.ImportState,
                                  error: String? = nil) async throws {
        let now = Timestamp(clock.now).millis
        try await database.write { db in
            try db.execute(sql: """
                UPDATE document
                SET import_state = ?, error_message = ?, updated_at = ?
                WHERE id = ?
                """, arguments: [state.rawValue, error, now, documentID])
        }
    }

    public func addChunk(documentID: Int64, sortOrder: Int, text: String,
                         tokenCount: Int, headingPath: String?,
                         kind: String = "prose") async throws -> Int64 {
        guard !text.isEmpty else { throw Failure.invalidDocument }
        let versionID = try await database.read { db in
            try Int64.fetchOne(db, sql: """
                SELECT id FROM doc_version
                WHERE document_id = ? ORDER BY version DESC LIMIT 1
                """, arguments: [documentID])
        }
        guard let versionID else { throw Failure.notFound }
        let hash = sha256(text)
        return try await database.write { db in
            try db.execute(sql: """
                INSERT INTO chunk
                    (doc_version_id,sort_order,text,token_count,heading_path,kind,content_hash)
                VALUES (?,?,?,?,?,?,?)
                """, arguments: [versionID, sortOrder, text, tokenCount, headingPath,
                                 kind, hash])
            return db.lastInsertedRowID
        }
    }

    public func search(_ query: String, limit: Int = 50) async throws -> [SearchHit] {
        let cleaned = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return [] }
        return try await database.read { db in
            let words = cleaned.split(separator: " ").prefix(8)
                .map { $0.replacingOccurrences(of: "\"", with: "") }
                .filter { !$0.isEmpty }
                .joined(separator: " OR ")
            guard !words.isEmpty else { return [] }
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.id AS chunk_id, d.id AS document_id, d.title AS document_title,
                       c.heading_path, c.text, bm25(chunk_fts) AS rank
                FROM chunk_fts
                JOIN chunk c ON c.id = chunk_fts.rowid
                JOIN doc_version dv ON dv.id = c.doc_version_id
                JOIN document d ON d.id = dv.document_id
                WHERE chunk_fts MATCH ? AND d.deleted_at IS NULL
                ORDER BY rank
                LIMIT ?
                """, arguments: [words, limit])
            return rows.map { row in
                let text = row["text"] as String? ?? ""
                let snippet = text.count > 240
                    ? String(text.prefix(240)) + "..."
                    : text
                return SearchHit(
                    chunkID: row["chunk_id"],
                    documentID: row["document_id"],
                    documentTitle: row["document_title"],
                    headingPath: row["heading_path"],
                    snippet: snippet,
                    rank: Double(row["rank"] as Double? ?? 0)
                )
            }
        }
    }

    public func deleteDocument(id: Int64) async throws {
        try await undo.perform(label: "Delete document") { scope, _ in
            try scope.softDelete("document", id: id)
        }
    }

    private func sha256(_ text: String) -> String {
        guard let data = text.data(using: .utf8) else {
            return String(repeating: "0", count: 64)
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func decodeDocument(_ row: Row) -> Document {
        Document(
            id: row["id"], uuid: UUID(uuidString: row["uuid"]) ?? UUID(),
            title: row["title"], originalName: row["original_name"],
            uti: row["uti"], byteSize: row["byte_size"],
            sha256: row["sha256"], pageCount: row["page_count"],
            privacy: Document.Privacy(rawValue: row["privacy"]) ?? .normal,
            importState: Document.ImportState(rawValue: row["import_state"]) ?? .pending,
            errorMessage: row["error_message"], importedAt: Timestamp(row["imported_at"]),
            updatedAt: Timestamp(row["updated_at"])
        )
    }
}
