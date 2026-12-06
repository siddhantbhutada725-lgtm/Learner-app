// swift-tools-version: 6.2
// 6.2 is the minimum that knows about `.macOS(.v26)`. ADR-002.
import PackageDescription

// One package, ten targets — a refinement of ADR-005, not a departure from it.
// The decision log specified ten separate packages for compile-time enforcement of the
// dependency rule. Target-level dependencies give byte-for-byte the same enforcement (a
// target cannot import what it does not declare) with one manifest instead of ten, faster
// resolution, and a single local-package reference from the Xcode project. See ADR-005.
//
// The dependency rule below is the architecture. Tools/check-deps.swift verifies that this
// manifest matches docs/07-module-api.md §8, and that no Feature target depends on another.

let package = Package(
    name: "PraxisKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "AppShell", targets: ["AppShell"]),
    ],
    dependencies: [
        // The one runtime dependency. ADR-003.
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.0.0"),
    ],
    targets: [

        // ── Domain ───────────────────────────────────────────────────────────────────
        // Foundation only. No I/O, no UI, no Date(), no randomness. ADR-015.
        .target(name: "LearningCore"),

        // ── Infrastructure ───────────────────────────────────────────────────────────
        .target(
            name: "Persistence",
            dependencies: ["LearningCore", .product(name: "GRDB", package: "GRDB.swift")]
        ),
        .target(name: "AIKit",     dependencies: ["LearningCore", "Persistence"]),
        .target(name: "Retrieval", dependencies: ["LearningCore", "Persistence"]),
        .target(name: "Ingestion", dependencies: ["LearningCore", "Retrieval", "Persistence"]),
        .target(name: "Analytics", dependencies: ["LearningCore", "Persistence"]),
        // Runs generated code in a confined subprocess. Depends on LearningCore only:
        // nothing here should be able to reach the database. docs/14 §7.
        .target(name: "Execution", dependencies: ["LearningCore"]),

        // ── Presentation ─────────────────────────────────────────────────────────────
        // DesignSystem depends on nothing — it must stay usable from any feature.
        .target(name: "DesignSystem"),

        // Feature targets depend on LearningCore + DesignSystem and NEVER on each other.
        // Cross-feature navigation goes through LearningCore's Router protocol.
        .target(name: "FeatureToday", dependencies: ["LearningCore", "DesignSystem"]),
        .target(name: "FeatureSkills", dependencies: ["LearningCore", "DesignSystem"]),
        .target(name: "FeatureSettings", dependencies: ["LearningCore", "DesignSystem"]),
        .target(name: "FeatureDiagnostic", dependencies: ["LearningCore", "DesignSystem"]),
        .target(name: "FeaturePlan", dependencies: ["LearningCore", "DesignSystem"]),
        .target(name: "FeatureChat", dependencies: ["LearningCore", "DesignSystem"]),
        .target(name: "FeatureSession", dependencies: ["LearningCore", "DesignSystem"]),
        .target(name: "FeatureReview",  dependencies: ["LearningCore", "DesignSystem"]),
        .target(name: "FeatureMistakes", dependencies: ["LearningCore", "DesignSystem"]),
        .target(name: "FeatureLearnerModel", dependencies: ["LearningCore", "DesignSystem"]),

        // ── Composition root ─────────────────────────────────────────────────────────
        .target(
            name: "AppShell",
            dependencies: [
                "LearningCore", "Persistence", "AIKit", "Retrieval",
                "Ingestion", "Analytics", "DesignSystem", "FeatureToday", "FeatureSkills",
                "FeatureSettings", "FeatureDiagnostic", "FeaturePlan", "FeatureChat",
                "FeatureSession", "FeatureReview", "FeatureMistakes",
                "FeatureLearnerModel", "Execution",
            ]
        ),

        // ── Test support ─────────────────────────────────────────────────────────────
        .target(name: "TestSupport", dependencies: ["LearningCore", "Persistence"]),

        // Driven by Tools/crash-harness.sh. A GUI app cannot be killed mid-write on a
        // schedule; this can, and it exercises the same durability layer that matters.
        .executableTarget(name: "HarnessCLI",
                          dependencies: ["LearningCore", "Persistence", "AIKit"]),

        // Driven by Tools/run-evals. A model cannot be unit-tested; it is measured against
        // a fixed set of cases and gated on regression (docs/15 § 5).
        .executableTarget(name: "EvalRunner",
                          dependencies: ["LearningCore", "Persistence", "AIKit"]),

        // ── Tests ────────────────────────────────────────────────────────────────────
        .testTarget(name: "LearningCoreTests", dependencies: ["LearningCore", "TestSupport"]),
        .testTarget(name: "FeatureSkillsTests", dependencies: ["FeatureSkills", "TestSupport"]),
        .testTarget(name: "FeatureScreensTests",
                    dependencies: ["FeatureDiagnostic", "FeaturePlan", "FeatureChat",
                                   "FeatureSkills", "FeatureSession", "FeatureToday",
                                   "FeatureReview", "FeatureMistakes",
                                   "FeatureLearnerModel", "TestSupport"]),
        .testTarget(name: "PersistenceTests",  dependencies: ["Persistence", "TestSupport"]),
        .testTarget(name: "AIKitTests",        dependencies: ["AIKit", "TestSupport"],
                    exclude: ["Fixtures/malformed-items-qwen3-8b.json"]),
        .testTarget(name: "ExecutionTests",    dependencies: ["Execution"]),
        .testTarget(name: "PerformanceTests",
                    dependencies: ["AppShell", .product(name: "GRDB", package: "GRDB.swift"),
                                   "TestSupport"]),
        // The composition root. Integration bugs live in the wiring, not in the parts.
        // `AIKit` is here for the live test's provider registration only — the deterministic
        // suite reaches the AI layer through `AppEnvironment`, as the app does.
        .testTarget(name: "AppShellTests",
                    dependencies: ["AppShell", "AIKit", "TestSupport"]),
    ],
    swiftLanguageModes: [.v6]
)
