import Foundation
import LearningCore
import Persistence
import SwiftUI

/// The composition root.
///
/// Constructor injection through one container built here and passed down the view tree.
/// No service locator, no property-wrapper magic, no DI framework — ViewModels receive
/// exactly the protocols they need, so their tests need two or three fakes rather than a
/// whole world (`docs/03-architecture.md §7`).
@MainActor
@Observable
public final class AppEnvironment {
    public let database: AppDatabase
    public let paths: StoragePaths
    public let clock: any Clock
    public let router: AppRouter

    public init(database: AppDatabase, paths: StoragePaths, clock: any Clock = SystemClock()) {
        self.database = database
        self.paths = paths
        self.clock = clock
        self.router = AppRouter()
    }

    /// Real implementations, wired against Application Support.
    public static func live() throws -> AppEnvironment {
        let paths = try StoragePaths.applicationSupport()
        try paths.createIfNeeded()
        let database = try AppDatabase(url: paths.database)
        return AppEnvironment(database: database, paths: paths)
    }

    /// A throwaway environment on a temporary database, for previews and tests.
    public static func temporary() throws -> AppEnvironment {
        let (database, dir) = try AppDatabase.temporary()
        return AppEnvironment(
            database: database,
            paths: StoragePaths(root: dir),
            clock: TestClock()
        )
    }
}

/// The concrete `Router`. Features depend on the protocol in `LearningCore`; only the shell
/// knows what any of them are.
@MainActor
@Observable
public final class AppRouter: Router {
    public var selection: Destination = .today
    public var path: [Destination] = []

    public init() {}

    public func show(_ destination: Destination) {
        switch destination {
        case .today, .review, .mistakes, .library, .insights, .settings:
            selection = destination
            path.removeAll()
        default:
            path.append(destination)
        }
    }
}
