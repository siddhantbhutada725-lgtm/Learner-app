import Testing
import Foundation
import GRDB
import LearningCore
import TestSupport
@testable import Persistence

@Suite("Backup", .serialized)   // shares one Keychain item for the encryption key
struct BackupTests {

    private func make() throws -> (Fixtures.TestDatabase, BackupService, StoragePaths) {
        let fixture = try Fixtures.TestDatabase.make()
        let paths = StoragePaths(root: fixture.directory)
        try paths.createIfNeeded()
        let service = BackupService(database: fixture.database, paths: paths, clock: TestClock())
        return (fixture, service, paths)
    }

    @Test("A backup is created, verified, and recorded")
    func createAndRecord() async throws {
        let (fixture, backups, _) = try make()
        defer { fixture.cleanUp() }

        let record = try await backups.createBackup(kind: .manual)

        #expect(record.isVerified)
        #expect(record.byteSize > 0)
        #expect(record.sha256.count == 64)
        #expect(FileManager.default.fileExists(atPath: record.url.path))
        #expect(try await backups.list().count == 1)
    }

    @Test("Backups are encrypted at rest")
    func encrypted() async throws {
        let (fixture, backups, _) = try make()
        defer { fixture.cleanUp() }

        try await fixture.database.write { db in
            try db.execute(sql: """
                INSERT INTO setting (key, value_json, updated_at)
                VALUES ('secret-marker', '"findme-plaintext-canary"', 0)
                """)
        }

        let record = try await backups.createBackup(kind: .manual)
        let raw = try Data(contentsOf: record.url)

        // The canary must not be readable in the file on disk. Backups are the thing most
        // likely to leave the machine (iCloud, a USB stick), which is why they are the one
        // thing that is always encrypted.
        #expect(!raw.contains(Data("findme-plaintext-canary".utf8)))
        #expect(!raw.starts(with: Data("SQLite format 3".utf8)))
    }

    @Test("Restore brings the data back and preserves the displaced database")
    func restore() async throws {
        let (fixture, backups, paths) = try make()
        defer { fixture.cleanUp() }

        try await fixture.database.write { db in
            try db.execute(sql: """
                INSERT INTO setting (key, value_json, updated_at) VALUES ('kept', '"yes"', 0)
                """)
        }
        let record = try await backups.createBackup(kind: .manual)

        // Simulate loss: the live database is replaced with something unusable.
        try await fixture.database.checkpoint()
        try Data("not a database".utf8).write(to: paths.database)

        let displaced = try await backups.restore(record)

        // A bad restore is unrecoverable, so the thing being replaced is never destroyed.
        #expect(FileManager.default.fileExists(atPath: displaced.path))

        let restored = try AppDatabase(url: paths.database)
        let value = try await restored.read { db in
            try String.fetchOne(db, sql: "SELECT value_json FROM setting WHERE key = 'kept'")
        }
        #expect(value == "\"yes\"")
    }

    @Test("A tampered backup fails to decrypt rather than restoring corruption")
    func tamperDetection() async throws {
        let (fixture, backups, _) = try make()
        defer { fixture.cleanUp() }

        let record = try await backups.createBackup(kind: .manual)
        var bytes = try Data(contentsOf: record.url)
        bytes[bytes.count / 2] ^= 0xFF          // flip one bit in the middle
        try bytes.write(to: record.url)

        // ChaCha20-Poly1305 is authenticated: this is the difference between "restore
        // failed" and "restored silently corrupted data".
        await #expect(throws: BackupService.Failure.decryptionFailed) {
            _ = try await backups.restore(record)
        }
    }

    @Test("Retention prunes the oldest of a kind")
    func retention() async throws {
        let (fixture, backups, _) = try make()
        defer { fixture.cleanUp() }

        // hourly keeps 24; make 26 and expect the two oldest gone.
        for _ in 0..<26 {
            _ = try await backups.createBackup(kind: .hourly)
        }

        let remaining = try await backups.list().filter { $0.kind == .hourly }
        #expect(remaining.count == 24)
    }

    @Test("Manual backups are never pruned")
    func manualKept() async throws {
        let (fixture, backups, _) = try make()
        defer { fixture.cleanUp() }

        for _ in 0..<30 { _ = try await backups.createBackup(kind: .manual) }
        #expect(try await backups.list().filter { $0.kind == .manual }.count == 30)
    }
}

@Suite("Launch sequence")
struct LaunchSequenceTests {

    @Test("A clean shutdown skips the integrity check")
    func cleanShutdownSkipsCheck() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }
        let clock = TestClock()

        let first = LaunchSequence(database: fixture.database, clock: clock)
        _ = await first.begin()
        await first.end()

        let second = LaunchSequence(database: fixture.database, clock: clock)
        let report = await second.begin()

        #expect(report.wasCleanShutdown)
        // Not checking integrity on a clean launch is what keeps launch inside its 400 ms
        // budget — a check costs ~200 ms to catch something that cannot have happened.
        #expect(report.integrity == nil)
        #expect(report.isHealthy)
    }

    @Test("An unclean shutdown triggers the integrity check")
    func uncleanShutdownChecks() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }
        let clock = TestClock()

        // begin() without end() is exactly what a crash looks like.
        _ = await LaunchSequence(database: fixture.database, clock: clock).begin()

        let report = await LaunchSequence(database: fixture.database, clock: clock).begin()
        #expect(report.wasCleanShutdown == false)
        #expect(report.integrity?.isOK == true)
        #expect(report.isHealthy == false)      // surfaces S20, which reports the good news
    }

    @Test("The very first launch is not treated as an interrupted shutdown")
    func firstLaunch() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }

        let report = await LaunchSequence(database: fixture.database, clock: TestClock()).begin()
        #expect(report.wasCleanShutdown)
        #expect(report.integrity == nil)
    }
}

@Suite("Event journal")
struct EventJournalTests {

    @Test("Events round-trip with their payload intact")
    func roundTrip() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }
        let journal = SQLiteEventJournal(database: fixture.database)

        let event = DomainEvent(
            at: Timestamp(millis: 1_767_225_600_000),
            kind: .itemAttempted,
            skillID: 7,
            payload: ["correct": .bool(true), "latency_ms": .int(1420), "score": .double(0.75)]
        )
        await journal.append(event)

        let fetched = try await journal.query(
            kinds: [.itemAttempted],
            from: Timestamp(millis: 0),
            to: Timestamp(millis: 2_000_000_000_000)
        )

        #expect(fetched.count == 1)
        #expect(fetched[0] == event)
    }

    @Test("Querying with no kinds returns everything in time order")
    func ordering() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }
        let journal = SQLiteEventJournal(database: fixture.database)

        await journal.append([
            DomainEvent(at: Timestamp(millis: 300), kind: .sessionEnded),
            DomainEvent(at: Timestamp(millis: 100), kind: .sessionStarted),
            DomainEvent(at: Timestamp(millis: 200), kind: .itemAttempted),
        ])

        let all = try await journal.query(kinds: [],
                                          from: Timestamp(millis: 0),
                                          to: Timestamp(millis: 1000))
        #expect(all.map(\.at.millis) == [100, 200, 300])
    }

    @Test("An unrecognised kind survives a round trip")
    func unknownKindSurvives() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }
        let journal = SQLiteEventJournal(database: fixture.database)

        // A row written by a newer build must still be readable. This is why EventKind is a
        // string wrapper and not an enum — a closed enum would fail to decode and the
        // journal would rot exactly where it is supposed to be durable (ADR-009).
        let future = EventKind(rawValue: "some_future_event_from_2029")
        await journal.append(DomainEvent(at: Timestamp(millis: 500), kind: future))

        let all = try await journal.query(kinds: [],
                                          from: Timestamp(millis: 0),
                                          to: Timestamp(millis: 1000))
        #expect(all.first?.kind == future)
    }
}
