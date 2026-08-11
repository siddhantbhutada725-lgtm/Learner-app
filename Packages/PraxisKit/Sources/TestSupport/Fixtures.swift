import Foundation
import GRDB
import LearningCore
import Persistence

/// Shared test fixtures. Never linked into the app.
public enum Fixtures {

    /// A migrated database in a temporary directory, plus a cleanup handle.
    ///
    /// ```swift
    /// let db = try await TestDatabase.make()
    /// defer { db.cleanUp() }
    /// ```
    public struct TestDatabase: Sendable {
        public let database: AppDatabase
        public let directory: URL

        public static func make() throws -> TestDatabase {
            let (db, dir) = try AppDatabase.temporary()
            return TestDatabase(database: db, directory: dir)
        }

        public func cleanUp() {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// A clock pinned to 2026-01-01T00:00:00Z, UTC. Every time-dependent test starts here so
    /// failures are reproducible and reviewable.
    public static func clock() -> TestClock { TestClock() }

    public static func event(
        kind: EventKind = .sessionStarted,
        at: Timestamp = Timestamp(millis: 1_767_225_600_000),
        payload: [String: JSONValue] = [:]
    ) -> DomainEvent {
        DomainEvent(at: at, kind: kind, payload: payload)
    }
}
