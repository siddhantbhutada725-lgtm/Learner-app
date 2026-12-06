import Foundation
import GRDB

/// The migration registry.
///
/// **Forward-only, and shipped migrations are never edited.** Rollback is
/// restore-from-backup, not a down-migration. Every migration gets a fixture test that
/// migrates a checked-in database from the prior version (`NFR-REL-05`).
public enum AppMigrator {

    /// Bump when adding a migration. Recorded in every backup so a restore knows what it holds.
    public static let currentSchemaVersion = 9

    public static var current: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        #if DEBUG
        // DEBUG only, always. In a release build this would silently destroy real data.
        migrator.eraseDatabaseOnSchemaChange = false
        #endif

        V001Foundation.register(in: &migrator)
        V002Knowledge.register(in: &migrator)
        V003AI.register(in: &migrator)
        V004Planning.register(in: &migrator)
        V005Session.register(in: &migrator)
        V006Memory.register(in: &migrator)
        V007Mistakes.register(in: &migrator)
        V008KnowledgeBase.register(in: &migrator)
        V009Analytics.register(in: &migrator)

        return migrator
    }

    /// Migrations that have not yet been applied to the database at `writer`.
    public static func pending(for writer: some DatabaseWriter) throws -> [String] {
        let migrator = current
        let applied = try writer.read { try migrator.appliedIdentifiers($0) }
        return migrator.migrations.filter { !applied.contains($0) }
    }

    public static func hasPendingMigrations(for writer: some DatabaseWriter) throws -> Bool {
        try !pending(for: writer).isEmpty
    }
}
