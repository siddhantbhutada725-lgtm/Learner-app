import Foundation
import LearningCore
import Persistence
import AIKit
import OSLog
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

    public let events: SQLiteEventJournal
    public let undo: UndoCoordinator
    public let backups: BackupService
    public let launch: LaunchSequence
    public let repository: KnowledgeRepository
    public let knowledge: KnowledgeStore
    public let ai: AIStore
    public let diagnostics: DiagnosticRepository
    public let roadmaps: RoadmapRepository
    public let planning: PlanningStore
    public let chat: ChatStore
    public let sessionRepository: SessionRepository
    public let itemRepository: ItemRepository
    public let cardRepository: CardRepository
    public let session: SessionStore
    public let review: ReviewStore
    public let verification: VerificationCoordinator
    public let mistakeRepository: MistakeRepository
    public let classification: MistakeCoordinator
    public let mistakes: MistakeStore
    public let learnerModel: LearnerModelStore
    public let knowledgeBase: KnowledgeBaseRepository
    public let analyticsRepository: AnalyticsRepository

    /// Populated by `runLaunchChecks()`. Drives the recovery screen (S20).
    public private(set) var launchReport: LaunchReport?
    private var launchChecksStarted = false

    /// Why the last scheduled backup failed, if it did. Shown in Diagnostics.
    public private(set) var lastBackupError: String?

    public init(database: AppDatabase, paths: StoragePaths, clock: any Clock = SystemClock(),
                factory: (any ProviderFactory)? = nil) {
        self.database = database
        self.paths = paths
        self.clock = clock
        self.router = AppRouter()
        let events = SQLiteEventJournal(database: database)
        let undo = UndoCoordinator(database: database, clock: clock)
        self.events = events
        self.undo = undo
        self.backups = BackupService(database: database, paths: paths, clock: clock)
        self.launch = LaunchSequence(database: database, clock: clock)

        let repository = KnowledgeRepository(database: database, undo: undo,
                                             events: events, clock: clock)
        self.repository = repository
        self.knowledge = KnowledgeStore(repository: repository)

        let ai = AIStore(database: database, paths: paths, clock: clock,
                         factory: factory)
        let diagnostics = DiagnosticRepository(database: database, undo: undo,
                                               events: events, clock: clock)
        let roadmaps = RoadmapRepository(database: database, undo: undo,
                                         events: events, clock: clock)
        self.ai = ai
        self.diagnostics = diagnostics
        self.roadmaps = roadmaps
        self.planning = PlanningStore(knowledge: repository, diagnostics: diagnostics,
                                      roadmaps: roadmaps, ai: ai, clock: clock)
        self.chat = ChatStore(ai: ai, knowledge: repository, clock: clock)

        let sessionRepository = SessionRepository(database: database, undo: undo,
                                                  events: events, clock: clock)
        let itemRepository = ItemRepository(database: database, undo: undo, clock: clock)
        let cardRepository = CardRepository(database: database, undo: undo, events: events,
                                            clock: clock)
        self.sessionRepository = sessionRepository
        self.itemRepository = itemRepository
        self.cardRepository = cardRepository
        let mistakeRepository = MistakeRepository(database: database, undo: undo,
                                                  events: events, clock: clock)
        self.mistakeRepository = mistakeRepository
        self.session = SessionStore(sessions: sessionRepository, items: itemRepository,
                                    knowledge: repository, cards: cardRepository,
                                    mistakes: mistakeRepository, ai: ai, clock: clock)
        let verification = VerificationCoordinator(items: itemRepository, ai: ai)
        self.verification = verification
        // The one production caller of item verification. `docs/08 § 7` wants it queued
        // after generation and worked in the background — never blocking a session.
        self.session.onItemsGenerated = { [weak verification] skillID in
            await verification?.enqueue(skillID: skillID)
            verification?.drainInBackground()
        }

        let classification = MistakeCoordinator(
            sessions: sessionRepository, items: itemRepository, mistakes: mistakeRepository,
            knowledge: repository, ai: ai, clock: clock)
        self.classification = classification
        self.mistakes = MistakeStore(mistakes: mistakeRepository,
                                     knowledge: repository, clock: clock)
        let learnerModel = LearnerModelStore(mistakes: mistakeRepository,
                                             sessions: sessionRepository,
                                             clock: clock)
        self.learnerModel = learnerModel
        self.knowledgeBase = KnowledgeBaseRepository(
            database: database, undo: undo, clock: clock)
        self.analyticsRepository = AnalyticsRepository(database: database, clock: clock)
        // The one production caller of mistake classification (`FR-MIS-01`). Queued after a
        // wrong answer is durable and worked in the background — never in the answer path,
        // where a 6.6 s p50 would sit between the answer and its explanation.
        self.session.onWrongAnswer = { [weak classification] attemptID, itemID, conceptID, skillID in
            await classification?.enqueue(attemptID: attemptID, itemID: itemID,
                                          conceptID: conceptID, skillID: skillID)
            classification?.drainInBackground()
        }

        let review = ReviewStore(cards: cardRepository, knowledge: repository, ai: ai,
                                 clock: clock)
        self.review = review
        // The one production caller of card generation. Without this the whole `FR-SRS-06`
        // path is code nothing runs, which is how M4 shipped a generator twice.
        self.session.onSessionCompleted = { [weak review, weak learnerModel] concepts, skillName in
            await review?.generateCards(forConcepts: concepts, skillName: skillName)
            // The one production caller of trait extraction (`FR-LMD-01`). A session ending
            // is the only moment new behavioural evidence exists, and the extractor is three
            // aggregate queries and a pure function that usually concludes nothing.
            await learnerModel?.observe()
        }
    }

    /// Real implementations, wired against Application Support.
    ///
    /// Deliberately cheap: opening the database and running the (usually zero) pending
    /// migrations. Integrity checking, backups, and everything else happen after first frame
    /// — the launch budget is 400 ms (`NFR-PRF-01`).
    public static func live() throws -> AppEnvironment {
        let paths = try StoragePaths.applicationSupport()
        try paths.createIfNeeded()
        let database = try AppDatabase(url: paths.database)
        return AppEnvironment(database: database, paths: paths)
    }

    /// A throwaway environment on a temporary database, for previews and tests.
    public static func temporary(factory: (any ProviderFactory)? = nil) throws
        -> AppEnvironment {
        let (database, dir) = try AppDatabase.temporary()
        return AppEnvironment(
            database: database,
            paths: StoragePaths(root: dir),
            clock: TestClock(),
            factory: factory
        )
    }

    // MARK: - Lifecycle

    /// Runs after first frame. Reads the clean-shutdown flag and, only if the last run ended
    /// badly, checks integrity.
    public func runLaunchChecks() async {
        guard !launchChecksStarted else { return }
        launchChecksStarted = true

        launchReport = await launch.begin(backups: backups)
        await events.append(
            DomainEvent(at: Timestamp(clock.now), kind: .recoveryPerformed,
                        payload: ["clean": .bool(launchReport?.wasCleanShutdown ?? true)])
        )
        await backUpIfDue()
        await ai.start()
        // Registered before the first drain, or every queued job is marked dead for want of
        // a handler — which is what an unregistered queue does to work it is holding.
        await verification.register()
        // Same reasoning, and it has to happen at launch rather than on the first wrong
        // answer: jobs queued by a previous session are already sitting in the table, and
        // `drain` marks a job dead when no handler is registered for its capability.
        await classification.register()
        verification.drainInBackground()
    }

    /// Takes a daily backup if the newest one is over 24 hours old.
    ///
    /// Crude compared to the hourly/daily/weekly schedule in `FR-DAT-04`, and deliberately
    /// shipped now: a backup service nothing ever calls is not a backup strategy. The full
    /// scheduler needs background-activity policy that doesn't exist until M9; this covers
    /// the realistic disaster in the meantime.
    private func backUpIfDue() async {
        do {
            let daily = try await backups.list().filter { $0.kind == .daily }
            let newest = daily.first?.createdAt.date
            let isDue = newest.map { clock.now.timeIntervalSince($0) > 86_400 } ?? true
            guard isDue else { return }

            let record = try await backups.createBackup(kind: .daily)
            await events.append(
                DomainEvent(at: Timestamp(clock.now), kind: .backupCreated,
                            payload: ["bytes": .int(record.byteSize),
                                      "verified": .bool(record.isVerified)])
            )
        } catch {
            // A failed backup must never block a launch — but it must never be invisible
            // either. Recording it makes "why do I have no backups" answerable from the
            // database instead of from a log the user will never read.
            Logger(subsystem: "com.sidhant.praxis", category: "backup")
                .error("scheduled backup failed: \(String(describing: error))")
            lastBackupError = String(describing: error)
            try? await database.write { [message = String(describing: error)] db in
                try db.execute(
                    sql: """
                        INSERT INTO setting (key, value_json, updated_at) VALUES (?, ?, ?)
                        ON CONFLICT(key) DO UPDATE SET value_json = excluded.value_json,
                                                       updated_at = excluded.updated_at
                        """,
                    arguments: ["backup/last_error",
                                try RowJSONBridge.encode(message),
                                Timestamp(self.clock.now).millis]
                )
            }
        }
    }

    /// Called on orderly termination: sets the clean flag, checkpoints the WAL, compacts.
    public func shutDown() async {
        await launch.end()
    }

    /// Dismisses the recovery screen once the user has seen it.
    public func acknowledgeLaunchReport() {
        launchReport = nil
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
        case .today, .review, .mistakes, .library, .insights, .settings, .chat:
            selection = destination
            path.removeAll()
        case .newSkill:
            // A root, not a push: creating a skill starts a flow, and leaving a half-filled
            // form behind a back button is how you end up with two half-made skills.
            selection = destination
            path.removeAll()
        default:
            path.append(destination)
        }
    }
}
