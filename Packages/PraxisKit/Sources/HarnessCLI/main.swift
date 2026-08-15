import Foundation
import GRDB
import LearningCore
import Persistence

// Driven by Tools/crash-harness.sh — see NFR-REL-01.
//
//   harness write  --db PATH          write until killed
//   harness verify --db PATH          assert nothing was lost or corrupted
//
// The contract between the two modes is a monotonic counter written durably. `verify`
// asserts the database is intact AND that the highest counter present is exactly the number
// of rows present — so a torn write, a lost transaction, or a duplicated row all fail
// loudly rather than being invisible.

enum Mode: String { case write, verify, seed, plan }

let arguments = CommandLine.arguments
guard arguments.count >= 2, let mode = Mode(rawValue: arguments[1]) else {
    FileHandle.standardError.write(Data("usage: harness <write|verify|seed|plan> --db PATH\n".utf8))
    exit(2)
}

func option(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}

guard let dbPath = option("--db") else {
    FileHandle.standardError.write(Data("missing --db\n".utf8))
    exit(2)
}

let url = URL(filePath: dbPath)
let clock = SystemClock()

switch mode {
case .plan:
    // What the app would offer, and whether the pool can serve it. Read-only.
    try await PlanPreview.run(databaseURL: url,
                              minutes: option("--minutes").flatMap(Int.init) ?? 25)

case .seed:
    // Puts a studiable DSA skill into a database, through the same repositories and the
    // same generator the app uses. See `Seed` for why the graph is hand-written.
    let model = option("--model") ?? "qwen3:8b"
    let prompts = option("--prompts").map { URL(filePath: $0) }
        ?? URL(filePath: FileManager.default.currentDirectoryPath)
            .appending(path: "prompts/capabilities")
    let count = option("--count").flatMap(Int.init) ?? 6
    try await Seed.run(databaseURL: url, model: model, promptsDirectory: prompts,
                       itemsPerConcept: count)

case .write:
    let database = try AppDatabase(url: url)
    let journal = SQLiteEventJournal(database: database)
    let sequence = LaunchSequence(database: database, clock: clock)
    _ = await sequence.begin()

    // Ignore SIGTERM so the harness's only way to stop us is SIGKILL — a graceful shutdown
    // would test nothing.
    signal(SIGTERM, SIG_IGN)

    var counter = try await database.read { db in
        try Int64.fetchOne(db, sql: "SELECT coalesce(max(cast(value_json as INTEGER)), 0) FROM setting WHERE key LIKE 'harness/%'") ?? 0
    }

    while true {
        counter += 1
        let n = counter

        // The user's actual work: durable, must survive a kill at any instant.
        try await database.writeDurable { db in
            try db.execute(
                sql: "INSERT INTO setting (key, value_json, updated_at) VALUES (?, ?, ?)",
                arguments: ["harness/\(n)", "\(n)", Int64(Date().timeIntervalSince1970 * 1000)]
            )
        }

        // Regenerable work at NORMAL, interleaved so both paths are under the kill.
        await journal.append(
            DomainEvent(at: Timestamp(clock.now), kind: .itemAttempted,
                        payload: ["n": .int(n)])
        )
    }

case .verify:
    let database = try AppDatabase(url: url)

    let integrity = try await database.integrityCheck()
    guard integrity.isOK else {
        print("FAIL integrity: \(integrity.problems.joined(separator: "; ")) " +
              "fk=\(integrity.foreignKeyViolations)")
        exit(1)
    }

    let (count, maximum) = try await database.read { db -> (Int64, Int64) in
        let count = try Int64.fetchOne(
            db, sql: "SELECT count(*) FROM setting WHERE key LIKE 'harness/%'") ?? 0
        let maximum = try Int64.fetchOne(
            db, sql: "SELECT coalesce(max(cast(value_json as INTEGER)), 0) FROM setting WHERE key LIKE 'harness/%'") ?? 0
        return (count, maximum)
    }

    // Every counter from 1…max must be present exactly once. A gap means a committed
    // transaction was lost; a mismatch means one was applied twice.
    guard count == maximum else {
        print("FAIL continuity: \(count) rows but max counter is \(maximum) — \(maximum - count) lost")
        exit(1)
    }

    let events = try await database.read { db in
        try Int64.fetchOne(db, sql: "SELECT count(*) FROM event") ?? 0
    }

    // Events are written at synchronous=NORMAL and may legitimately lag the durable writes
    // after a hard kill. They must never *lead* them — that would mean a durable write was
    // reported complete before it was.
    guard events <= maximum else {
        print("FAIL ordering: \(events) events but only \(maximum) durable writes")
        exit(1)
    }

    print("OK durable=\(maximum) events=\(events)")
    exit(0)
}
