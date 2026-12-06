import Testing
import Foundation
import GRDB
import LearningCore
@testable import AppShell

@Suite("App launch lifecycle")
@MainActor
struct LaunchLifecycleTests {

    @Test("Repeated root tasks run launch checks only once")
    func launchChecksRunOnce() async throws {
        let environment = try AppEnvironment.temporary()
        defer { try? FileManager.default.removeItem(at: environment.paths.root) }

        await environment.launch.end()
        await environment.runLaunchChecks()
        await environment.runLaunchChecks()

        #expect(environment.launchReport?.wasCleanShutdown == true)
        let recoveryEvents = try await environment.database.read { db in
            try Int.fetchOne(
                db, sql: "SELECT count(*) FROM event WHERE kind = ?",
                arguments: [EventKind.recoveryPerformed.rawValue]
            ) ?? 0
        }
        #expect(recoveryEvents == 1)
    }
}
