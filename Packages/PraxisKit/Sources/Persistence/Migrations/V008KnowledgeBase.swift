import Foundation
import GRDB

enum V008KnowledgeBase {
    static func register(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v008_knowledge_base") { db in
            try db.execute(sql: """
                CREATE TABLE document (
                    id INTEGER PRIMARY KEY,
                    uuid TEXT NOT NULL UNIQUE,
                    title TEXT NOT NULL,
                    original_name TEXT NOT NULL,
                    uti TEXT NOT NULL,
                    byte_size INTEGER NOT NULL,
                    sha256 TEXT NOT NULL,
                    page_count INTEGER,
                    language TEXT,
                    privacy TEXT NOT NULL DEFAULT 'normal'
                        CHECK (privacy IN ('normal','private')),
                    summary_md TEXT,
                    import_state TEXT NOT NULL DEFAULT 'pending'
                        CHECK (import_state IN ('pending','extracting','chunking','embedding','ready','failed')),
                    error_message TEXT,
                    imported_at INTEGER NOT NULL,
                    updated_at INTEGER NOT NULL,
                    deleted_at INTEGER
                )
                """)
            try db.execute(sql: "CREATE INDEX idx_document_sha ON document(sha256)")
            try db.execute(sql: "CREATE INDEX idx_document_state ON document(import_state, updated_at)")

            try db.execute(sql: """
                CREATE TABLE doc_version (
                    id INTEGER PRIMARY KEY,
                    document_id INTEGER NOT NULL REFERENCES document(id) ON DELETE CASCADE,
                    version INTEGER NOT NULL,
                    text_md TEXT,
                    extractor TEXT NOT NULL,
                    created_at INTEGER NOT NULL,
                    UNIQUE (document_id, version)
                )
                """)

            try db.execute(sql: """
                CREATE TABLE chunk (
                    id INTEGER PRIMARY KEY,
                    doc_version_id INTEGER NOT NULL REFERENCES doc_version(id) ON DELETE CASCADE,
                    sort_order INTEGER NOT NULL,
                    text TEXT NOT NULL,
                    token_count INTEGER NOT NULL,
                    heading_path TEXT,
                    page_from INTEGER,
                    page_to INTEGER,
                    kind TEXT NOT NULL DEFAULT 'prose'
                        CHECK (kind IN ('prose','code','table','list','caption')),
                    embedding_row INTEGER,
                    content_hash TEXT NOT NULL
                )
                """)
            try db.execute(sql:
                "CREATE INDEX idx_chunk_docv ON chunk(doc_version_id, sort_order)")

            try db.execute(sql: """
                CREATE VIRTUAL TABLE chunk_fts USING fts5(
                    text,
                    heading_path,
                    content='chunk',
                    content_rowid='id',
                    tokenize='porter unicode61 remove_diacritics 2'
                )
                """)
            try db.execute(sql: """
                CREATE TRIGGER chunk_ai AFTER INSERT ON chunk BEGIN
                    INSERT INTO chunk_fts(rowid, text, heading_path)
                    VALUES (new.id, new.text, new.heading_path);
                END
                """)
            try db.execute(sql: """
                CREATE TRIGGER chunk_ad AFTER DELETE ON chunk BEGIN
                    INSERT INTO chunk_fts(chunk_fts, rowid, text, heading_path)
                    VALUES ('delete', old.id, old.text, old.heading_path);
                END
                """)
            try db.execute(sql: """
                CREATE TRIGGER chunk_au AFTER UPDATE ON chunk BEGIN
                    INSERT INTO chunk_fts(chunk_fts, rowid, text, heading_path)
                    VALUES ('delete', old.id, old.text, old.heading_path);
                    INSERT INTO chunk_fts(rowid, text, heading_path)
                    VALUES (new.id, new.text, new.heading_path);
                END
                """)

            try db.execute(sql: """
                CREATE TABLE chunk_concept (
                    chunk_id INTEGER NOT NULL REFERENCES chunk(id) ON DELETE CASCADE,
                    concept_id INTEGER NOT NULL REFERENCES concept(id) ON DELETE CASCADE,
                    weight REAL NOT NULL DEFAULT 1.0,
                    origin TEXT NOT NULL DEFAULT 'ai'
                        CHECK (origin IN ('ai','user')),
                    PRIMARY KEY (chunk_id, concept_id)
                )
                """)
            try db.execute(sql: """
                CREATE TABLE annotation (
                    id INTEGER PRIMARY KEY,
                    chunk_id INTEGER NOT NULL REFERENCES chunk(id) ON DELETE CASCADE,
                    body_md TEXT NOT NULL,
                    color TEXT,
                    created_at INTEGER NOT NULL,
                    deleted_at INTEGER
                )
                """)

            try db.execute(sql: """
                CREATE TABLE resource (
                    id INTEGER PRIMARY KEY,
                    uuid TEXT NOT NULL UNIQUE,
                    title TEXT NOT NULL,
                    url TEXT,
                    source_name TEXT NOT NULL,
                    kind TEXT NOT NULL
                        CHECK (kind IN ('problem','article','video','doc','course','repo')),
                    difficulty TEXT,
                    tags_json TEXT NOT NULL DEFAULT '[]'
                        CHECK (json_valid(tags_json)),
                    license TEXT,
                    content_md TEXT,
                    fetched_at INTEGER,
                    created_at INTEGER NOT NULL,
                    deleted_at INTEGER
                )
                """)
            try db.execute(sql: """
                CREATE TABLE resource_concept (
                    resource_id INTEGER NOT NULL REFERENCES resource(id) ON DELETE CASCADE,
                    concept_id INTEGER NOT NULL REFERENCES concept(id) ON DELETE CASCADE,
                    PRIMARY KEY (resource_id, concept_id)
                )
                """)
        }
    }
}
