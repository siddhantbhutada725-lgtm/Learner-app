import Testing
import Foundation
import GRDB
import LearningCore
import TestSupport
@testable import Persistence

@Suite("Launch → backup sequence", .serialized)
struct LaunchBackupSequenceTests {

    @Test("A backup right after the launch sequence completes", .timeLimit(.minutes(1)))
    func backupAfterLaunch() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }
        let paths = StoragePaths(root: fixture.directory)
        try paths.createIfNeeded()
        let clock = TestClock()

        let backups = BackupService(database: fixture.database, paths: paths, clock: clock)
        let launch = LaunchSequence(database: fixture.database, clock: clock)

        _ = await launch.begin(backups: backups)                 // exactly what the app does
        let record = try await backups.createBackup(kind: .daily)
        #expect(record.isVerified)
    }

    @Test("A backup contains writes that were still in the WAL")
    func capturesUncheckpointedWrites() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }
        let paths = StoragePaths(root: fixture.directory)
        try paths.createIfNeeded()

        let backups = BackupService(database: fixture.database, paths: paths, clock: TestClock())

        // Written and committed, but deliberately never checkpointed — this lives in the
        // -wal file, which is exactly the data an unchecked backup silently drops.
        try await fixture.database.write { db in
            try db.execute(sql: """
                INSERT INTO setting (key, value_json, updated_at)
                VALUES ('in-the-wal', '"present"', 0)
                """)
        }

        let record = try await backups.createBackup(kind: .manual)
        let displaced = try await backups.restore(record)
        defer { try? FileManager.default.removeItem(at: displaced) }

        let restored = try AppDatabase(url: paths.database)
        let value = try await restored.read { db in
            try String.fetchOne(db, sql: "SELECT value_json FROM setting WHERE key = 'in-the-wal'")
        }
        #expect(value == "\"present\"")
    }

    @Test("The scratch directory never survives a backup")
    func noScratchLeftBehind() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }
        let paths = StoragePaths(root: fixture.directory)
        try paths.createIfNeeded()

        let backups = BackupService(database: fixture.database, paths: paths, clock: TestClock())
        _ = try await backups.createBackup(kind: .manual)

        // A leftover `.in-progress-*` directory means the destination connection outlived
        // the call — which is how the WAL bug above hid in the first place.
        let leftovers = try FileManager.default
            .contentsOfDirectory(atPath: paths.backups.path)
            .filter { $0.hasPrefix(".in-progress") || $0.hasPrefix(".restore") }
        #expect(leftovers.isEmpty)
    }
}
