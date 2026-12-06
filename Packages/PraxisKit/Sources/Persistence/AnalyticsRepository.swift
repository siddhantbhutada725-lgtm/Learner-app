import Foundation
import GRDB
import LearningCore

public actor AnalyticsRepository {
    public struct DailyMetrics: Sendable, Equatable, Identifiable {
        public var id: Int64 { Int64(dateKey) * 10_000 + skillID }
        public let dateKey: Int
        public let skillID: Int64
        public let sessions: Int
        public let studySeconds: Int
        public let focusSeconds: Int
        public let itemsAttempted: Int
        public let itemsCorrect: Int
        public let reviewsDone: Int
        public let reviewsCorrect: Int
        public let mistakes: Int
    }

    public struct Streak: Sendable, Equatable {
        public let currentDays: Int
        public let longestDays: Int
        public let freezesLeft: Int
        public init(currentDays: Int, longestDays: Int, freezesLeft: Int) {
            self.currentDays = currentDays
            self.longestDays = longestDays
            self.freezesLeft = freezesLeft
        }
    }

    public enum Failure: Error, Equatable { case invalidDateRange }

    private let database: AppDatabase
    private let clock: any Clock

    public init(database: AppDatabase, clock: any Clock) {
        self.database = database
        self.clock = clock
    }

    public func daily(range: ClosedRange<Int>, skillID: Int64? = nil) async throws
        -> [DailyMetrics] {
        guard range.lowerBound <= range.upperBound else { throw Failure.invalidDateRange }
        return try await database.read { db in
            if let skillID {
                return try Row.fetchAll(db, sql: """
                    SELECT * FROM daily_rollup
                    WHERE date_key BETWEEN ? AND ? AND skill_id = ?
                    ORDER BY date_key
                    """, arguments: [range.lowerBound, range.upperBound, skillID])
                    .map(Self.decodeDaily)
            }
            return try Row.fetchAll(db, sql: """
                SELECT date_key, 0 AS skill_id,
                       SUM(sessions) AS sessions,
                       SUM(study_seconds) AS study_seconds,
                       SUM(focus_seconds) AS focus_seconds,
                       SUM(items_attempted) AS items_attempted,
                       SUM(items_correct) AS items_correct,
                       SUM(reviews_done) AS reviews_done,
                       SUM(reviews_correct) AS reviews_correct,
                       SUM(mistakes) AS mistakes
                FROM daily_rollup
                WHERE date_key BETWEEN ? AND ?
                GROUP BY date_key
                ORDER BY date_key
                """, arguments: [range.lowerBound, range.upperBound])
                .map(Self.decodeDaily)
        }
    }

    public func streak() async throws -> Streak {
        try await database.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT * FROM streak WHERE id = 1")
            guard let row else { return Streak(currentDays: 0, longestDays: 0, freezesLeft: 2) }
            return Streak(
                currentDays: row["current_days"],
                longestDays: row["longest_days"],
                freezesLeft: row["freezes_left"]
            )
        }
    }

    public func rebuildAll() async throws {
        try await database.write { db in
            try db.execute(sql: "DELETE FROM daily_rollup")
            let now = Timestamp(Date()).millis
            try db.execute(sql: """
                INSERT INTO daily_rollup
                    (date_key,skill_id,sessions,study_seconds,focus_seconds,
                     items_attempted,items_correct,reviews_done,reviews_correct,
                     cards_created,mistakes,concepts_touched,cost_usd,computed_at)
                SELECT CAST(strftime('%Y%m%d', datetime(at/1000,'unixepoch','localtime')) AS INTEGER),
                       0,
                       SUM(kind = 'sessionCompleted'),
                       0,0,
                       SUM(kind = 'attemptSubmitted'),
                       SUM(kind = 'attemptCorrect'),
                       SUM(kind = 'reviewDone'),
                       SUM(kind = 'reviewCorrect'),
                       SUM(kind = 'cardCreated'),
                       SUM(kind = 'mistakeRecorded'),
                       0,0,?
                FROM event
                GROUP BY date_key
                """, arguments: [now])
        }
    }

    private static func decodeDaily(_ row: Row) -> DailyMetrics {
        DailyMetrics(
            dateKey: row["date_key"], skillID: row["skill_id"],
            sessions: row["sessions"], studySeconds: row["study_seconds"],
            focusSeconds: row["focus_seconds"],
            itemsAttempted: row["items_attempted"],
            itemsCorrect: row["items_correct"],
            reviewsDone: row["reviews_done"], reviewsCorrect: row["reviews_correct"],
            mistakes: row["mistakes"]
        )
    }
}
