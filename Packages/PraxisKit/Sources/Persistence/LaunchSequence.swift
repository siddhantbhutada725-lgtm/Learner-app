import Foundation
import GRDB
import LearningCore
import OSLog

/// What the app knows about itself at launch, and what it had to do about it.
///
/// Backs the recovery screen (S20), which appears automatically after an unclean shutdown
/// and is otherwise reachable from Settings › Diagnostics.
public struct LaunchReport: Sendable, Equatable {
    public var wasCleanShutdown: Bool
    public var integrity: AppDatabase.IntegrityResult?
    public var lastBackup: BackupService.Record?
    public var checkDuration: Duration

    /// True when nothing needs the user's attention — the common case, and the one where
    /// the recovery screen must stay out of the way.
    public var isHealthy: Bool {
        wasCleanShutdown && (integrity?.isOK ?? true)
    }
}

/// Runs the launch checks and owns the clean-shutdown flag.
///
/// The flag is the cheap trick that makes recovery possible: cleared on every launch, set on
/// orderly termination. Finding it clear means the last run ended in a crash, a force quit,
/// or a power loss — which is exactly when an integrity check is worth 200 ms.
public actor LaunchSequence {
    private static let flagKey = "clean_shutdown"

    private let database: AppDatabase
    private let clock: any Clock
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "launch")

    public init(database: AppDatabase, clock: any Clock) {
        self.database = database
        self.clock = clock
    }

    /// Reads and clears the flag, checking integrity only when the last run ended badly.
    ///
    /// Integrity checking unconditionally would cost every launch ~200 ms against a 400 ms
    /// budget, to catch something that cannot happen after an orderly quit.
    public func begin(backups: BackupService? = nil) async -> LaunchReport {
        let state = Signposts.launch.beginInterval("launch checks")
        defer { Signposts.launch.endInterval("launch checks", state) }

        let start = ContinuousClock.now
        let previousShutdown: Bool?
        do {
            previousShutdown = try await readFlag()
        } catch {
            logger.error("could not read clean-shutdown flag: \(error.localizedDescription)")
            previousShutdown = false
        }
        let wasClean = previousShutdown ?? true
        try? await setFlag(false)

        var report = LaunchReport(
            wasCleanShutdown: wasClean,
            integrity: nil,
            lastBackup: nil,
            checkDuration: .zero
        )

        if previousShutdown == false {
            logger.warning("previous run did not shut down cleanly — checking integrity")
            report.integrity = try? await database.integrityCheck()

            if report.integrity?.isOK == false {
                logger.fault("database integrity check FAILED")
                report.lastBackup = try? await backups?.list().first(where: \.isVerified)
            }
        }

        report.checkDuration = ContinuousClock.now - start
        return report
    }

    /// Called on orderly termination. Checkpoints the WAL, compacts a little, sets the flag.
    public func end() async {
        do {
            try await setFlag(true)
            try await database.checkpoint()
            try await database.vacuumStep()
        } catch {
            logger.error("shutdown housekeeping failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Flag

    private func readFlag() async throws -> Bool? {
        try await database.read { db in
            guard let value = try String.fetchOne(
                db, sql: "SELECT value_json FROM setting WHERE key = ?",
                arguments: [Self.flagKey]
            ) else { return nil }
            return value == "true"
        }
    }

    private func setFlag(_ value: Bool) async throws {
        let now = Timestamp(clock.now).millis
        // Durable: the whole mechanism depends on this write having actually reached disk
        // before the process goes away.
        try await database.writeDurable { db in
            try db.execute(
                sql: """
                    INSERT INTO setting (key, value_json, updated_at) VALUES (?, ?, ?)
                    ON CONFLICT(key) DO UPDATE SET value_json = excluded.value_json,
                                                   updated_at = excluded.updated_at
                    """,
                arguments: [Self.flagKey, value ? "true" : "false", now]
            )
        }
    }
}
