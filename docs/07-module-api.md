# 07 — Module & API Definitions

This document defines every module's public surface. These signatures are the contract that
lets each package be built and tested independently.

Two kinds of "API" exist in this app:

- **Internal APIs** — Swift protocols between packages. Enforced by the compiler.
- **External APIs** — HTTP contracts with model providers and open content sources.

There is no REST API of our own. There is no server.

---

## 1. `LearningCore` — the domain

Pure Swift. No `import` beyond `Foundation`. Everything is `Sendable`, synchronous, and
deterministic. This package is where the actual pedagogy lives, and it is the part of the
codebase that should still be correct in ten years.

### 1.1 Entities (abridged)

```swift
public struct Concept: Identifiable, Hashable, Sendable, Codable {
    public let id: Int64
    public let uuid: UUID
    public let skillID: Int64
    public var name: String
    public var summary: String?
    public var difficulty: DifficultyBand
    public var estimatedMinutes: Int
    public var depth: Int
    public var origin: Origin
    public var userState: ConceptUserState
}

public enum DifficultyBand: String, CaseIterable, Sendable, Codable {
    case easy, medium, hard, expert
    /// Elo seed rating used when an item of this band is first created.
    public var eloSeed: Double { [.easy: 900, .medium: 1200, .hard: 1500, .expert: 1800][self]! }
}

public struct Mastery: Sendable, Equatable {
    public let theta: Double
    public let thetaSE: Double
    public let retention: Double
    public let coverage: Double
    public let recency: Double
    public let evidenceCount: Int

    /// Composite 0–100. See 04-data-model.md §7.
    public var score: Double
    /// The four weighted components, for UI decomposition. Never show `score` alone.
    public var components: [(label: String, raw: Double, weight: Double)]
    /// False when `evidenceCount` is below the display threshold (8).
    public var isReliable: Bool { evidenceCount >= 8 }
}
```

### 1.2 Algorithms — the heart of the package

```swift
// ─── Spaced repetition ───────────────────────────────────────────────────────
public struct FSRS: Sendable {
    public init(parameters: FSRSParameters = .default, desiredRetention: Double = 0.90)

    /// The four possible outcomes of rating a card now. Drives the interval labels on
    /// the review buttons — the user sees the consequence before choosing.
    public func preview(card: CardState, at now: Date) -> [Rating: SchedulingOutcome]

    public func apply(rating: Rating, to card: CardState, at now: Date) -> SchedulingOutcome

    /// Probability of recall at `now`, given the card's stability.
    public func retrievability(of card: CardState, at now: Date) -> Double

    /// Fit parameters from a personal review log. Requires >= 1000 reviews (FR-SRS-08).
    public static func optimise(reviews: [ReviewLogEntry]) throws -> FSRSParameters
}

// ─── Adaptive difficulty ─────────────────────────────────────────────────────
public struct EloRater: Sendable {
    public struct Outcome: Sendable {
        public let learnerTheta: Double
        public let learnerSE: Double
        public let itemRating: Double
    }
    /// - Parameter score: 1.0 correct, 0.0 incorrect, or partial credit.
    ///   Hint usage should be pre-applied by the caller as `score * pow(0.6, hints)`.
    public func update(theta: Double, thetaN: Int,
                       itemRating: Double, itemN: Int,
                       score: Double) -> Outcome

    public func expectedScore(theta: Double, itemRating: Double) -> Double

    /// Item rating that yields the target success probability for this learner.
    public func targetRating(theta: Double, targetSuccess: Double = 0.85) -> Double
}

// ─── Session planning ────────────────────────────────────────────────────────
public struct SessionPlanner: Sendable {
    public struct Input: Sendable {
        public let skill: Skill
        public let availableMinutes: Int
        public let dueCards: [CardState]
        public let masteries: [Int64: Mastery]
        public let graph: ConceptGraph
        public let recentConcepts: [Int64]       // for interleaving and avoiding repeats
        public let traits: LearnerTraitSet
        public let now: Date
    }
    public func plan(_ input: Input) -> SessionPlan
}

/// Ranks concepts by how much progress they unblock per unit of effort.
/// unlockValue = Σ over downstream concepts of (1 / distance) × (1 − their mastery)
/// priority    = unlockValue × (1 − mastery) / estimatedHours
public struct BottleneckAnalyzer: Sendable {
    public func rank(graph: ConceptGraph, masteries: [Int64: Mastery]) -> [BottleneckScore]
}

/// Interleaving with a minimum spacing constraint between same-concept items.
public struct Interleaver: Sendable {
    public func arrange(_ items: [PlannedItem], minGapSameConcept: Int = 2) -> [PlannedItem]
}

// ─── Graph ───────────────────────────────────────────────────────────────────
public struct ConceptGraph: Sendable {
    public init(concepts: [Concept], edges: [ConceptEdge])
    public func topologicalOrder() throws -> [Int64]
    public func prerequisites(of id: Int64, transitive: Bool) -> [Int64]
    public func downstream(of id: Int64, maxDepth: Int) -> [(id: Int64, distance: Int)]
    public func isUnlocked(_ id: Int64, masteries: [Int64: Mastery], threshold: Double) -> Bool
    /// Returns edges that must be removed to make the graph acyclic (lowest weight first).
    public func detectCycles() -> [ConceptEdge]
}

// ─── Mastery, mistakes, remediation ──────────────────────────────────────────
public struct MasteryCalculator: Sendable {
    public func compute(theta: Double, thetaN: Int, cards: [CardState],
                        subtopicsProbed: Int, subtopicsTotal: Int,
                        lastPractised: Date?, now: Date) -> Mastery
    /// Propagates estimates to unprobed concepts through the prerequisite DAG.
    /// Result is always flagged low-confidence (FR-DIA-05).
    public func propagate(from known: [Int64: Mastery], graph: ConceptGraph) -> [Int64: Mastery]
}

public struct RemediationPolicy: Sendable {
    public enum Action: Sendable { case drill(count: Int), reteach, rest, none }
    /// Encodes the escalation rule: drilling a *conceptual* error twice without
    /// improvement means re-teach, not drill again. See UF-06.
    public func next(for pattern: MistakePattern, history: [DrillOutcome]) -> Action
}

// ─── Statistical honesty ─────────────────────────────────────────────────────
/// Gate every displayed trend and metric through this. FR-ANL-06, FR-MIS-06.
public struct SampleGuard: Sendable {
    public static func trend(_ series: [Double], minimumN: Int = 5) -> Trend  // .insufficient if n < min
    public static func confidenceInterval(_ values: [Double], level: Double) -> ClosedRange<Double>?
}
```

### 1.3 Protocols implemented by infrastructure

```swift
public protocol ConceptRepository: Sendable {
    func concepts(forSkill: Int64) async throws -> [Concept]
    func graph(forSkill: Int64) async throws -> ConceptGraph
    func upsert(_ concepts: [Concept], edges: [ConceptEdge], preservingUserEdits: Bool) async throws
    func mastery(forSkill: Int64) async throws -> [Int64: Mastery]
    func observeConcepts(skillID: Int64) -> AsyncStream<[Concept]>
}

public protocol ItemRepository: Sendable {
    func pool(concept: Int64, band: DifficultyBand, excludingSeenSince: Date) async throws -> [Item]
    func poolDepth(skill: Int64) async throws -> [PoolKey: Int]
    func insert(_ items: [Item]) async throws -> [Int64]            // dedupes by content_hash
    func setVerification(_ status: VerificationStatus, itemID: Int64, notes: String?) async throws
    func recordShown(itemID: Int64, at: Date) async throws
}

public protocol AttemptRepository: Sendable {
    /// MUST be durable before returning (synchronous=FULL). The user's work is sacred.
    func record(_ attempt: Attempt) async throws -> Int64
    func recent(concept: Int64, limit: Int) async throws -> [Attempt]
}

public protocol CardRepository: Sendable {
    func due(before: Date, limit: Int) async throws -> [Card]
    func dueCount(before: Date) async throws -> Int
    func forecast(days: Int, from: Date) async throws -> [Date: Int]
    func apply(_ outcome: SchedulingOutcome, cardID: Int64, review: ReviewLogEntry) async throws
}

public protocol EventJournal: Sendable {
    func append(_ event: DomainEvent) async
    func append(_ events: [DomainEvent]) async
    func query(kinds: [String], from: Date, to: Date) async throws -> [DomainEvent]
}

public protocol Clock: Sendable {
    var now: Date { get }
    var calendar: Calendar { get }
    func sleep(for: Duration) async throws
}

public protocol Router: Sendable {                     // cross-feature navigation
    @MainActor func show(_ destination: Destination)
}
```

**Note on `EventJournal.append`:** it is `async` but not `throws`. Event logging must never
fail a user operation. Failures are logged to `OSLog` and dropped. A lost analytics event is
acceptable; a failed session because analytics broke is not.

---

## 2. `Persistence`

```swift
public actor Database {
    public static func open(at url: URL, migrator: DatabaseMigrator) throws -> Database
    public func read<T: Sendable>(_ body: @Sendable (GRDB.Database) throws -> T) async throws -> T
    public func write<T: Sendable>(_ body: @Sendable (GRDB.Database) throws -> T) async throws -> T
    /// Wraps the block with synchronous=FULL. Use for attempts, reviews, checkpoints only.
    public func writeDurable<T: Sendable>(_ body: @Sendable (GRDB.Database) throws -> T) async throws -> T
    public func observe<T: Sendable>(_ request: some ValueObservationRequest<T>) -> AsyncStream<T>
    public func integrityCheck() async throws -> IntegrityResult
    public func checkpoint(_ mode: CheckpointMode) async throws
}

public actor UndoCoordinator {
    /// Everything mutated inside `body` is journalled under one undoable group.
    public func perform<T>(label: String, _ body: (UndoScope) async throws -> T) async throws -> T
    public func undo() async throws -> String?          // returns the label undone
    public func redo() async throws -> String?
    public var canUndo: Bool { get async }
    public func history(limit: Int) async throws -> [UndoEntry]
}

public actor BackupService {
    public func createBackup(kind: BackupKind) async throws -> BackupRecord   // creates + verifies
    public func list() async throws -> [BackupRecord]
    public func restore(_ record: BackupRecord) async throws                  // atomic; keeps current
    public func export(to directory: URL, progress: @Sendable (Double) -> Void) async throws
    public func pruneExpired() async throws
}
```

---

## 3. `AIKit`

The most important boundary in the app. Everything above it is model-agnostic; everything
below it is swappable.

### 3.1 Capabilities

```swift
/// A named unit of AI work with a typed input and a schema-validated output.
/// Adding a capability = one conformance + one routing entry + one prompt file + one eval set.
public protocol AICapability: Sendable {
    associatedtype Input: Encodable & Sendable
    associatedtype Output: Decodable & Sendable

    static var id: CapabilityID { get }
    static var minimumTier: ModelTier { get }
    static var outputSchema: JSONSchema { get }
    static var promptTemplate: PromptTemplateID { get }
    static var cachePolicy: CachePolicy { get }
    static var dataClasses: Set<DataClass> { get }   // gates egress — NFR-SEC-04
}
```

The closed set of capabilities (deliberately closed — see
[Architecture § 12](03-architecture.md#12-what-this-architecture-deliberately-does-not-do)):

| Capability | Default tier | Cache |
|---|---|---|
| `Embed` | T0 | permanent (content-addressed) |
| `ClassifyMistake` | T1 | 30 d |
| `TagConcepts` | T1 | 30 d |
| `SummarizeDocument` | T1 | permanent per content hash |
| `GenerateCards` | T1 | none |
| `GenerateItems` | T2 | none (variety is the point) |
| `VerifyItem` | T2 | 90 d per item hash |
| `GradeFreeText` | T1 (T2 confirms on dispute) | none |
| `TutorTurn` | T2 | none |
| `ExplainDifferently` | T2 | none |
| `InterviewTurn` | T2 | none |
| `GenerateConceptGraph` | T2 (best free available) | 7 d per skill spec |
| `GenerateRoadmap` | T2 (T0 ordering fallback) | 7 d |
| `WeeklyNarrative` | T1 | permanent per week |
| `DiagnoseBottleneck` | T0 ranking + T1 prose | 1 d |

### 3.2 Gateway and router

```swift
public protocol AIGateway: Sendable {
    /// One-shot, schema-validated. Throws on budget block, no route, or repeated schema failure.
    func run<C: AICapability>(_ capability: C.Type, input: C.Input,
                              options: RunOptions) async throws -> AIResult<C.Output>

    /// Token stream for user-facing generation. Cancellation stops billing.
    func stream<C: AICapability>(_ capability: C.Type, input: C.Input,
                                 options: RunOptions) -> AsyncThrowingStream<StreamChunk, Error>

    /// Durable, survives relaunch. For anything the user isn't waiting on.
    @discardableResult
    func enqueue<C: AICapability>(_ capability: C.Type, input: C.Input,
                                  priority: JobPriority,
                                  idempotencyKey: String?) async throws -> JobID
}

public struct AIResult<T: Sendable>: Sendable {
    public let value: T
    public let modelID: String
    public let tier: ModelTier
    public let promptVersion: String
    public let tokensIn: Int, tokensOut: Int
    public let costUSD: Double
    public let latencyMS: Int
    public let wasCached: Bool
    public let repaired: Bool          // needed a schema-repair pass
}

public protocol ModelRouter: Sendable {
    func route(capability: CapabilityID, context: RoutingContext) async throws -> Route
    func fallback(after: Route, error: ProviderError) async -> Route?
}

public struct RoutingContext: Sendable {
    public let isOnline: Bool
    public let localServerAvailable: Bool
    public let remainingBudgetUSD: Double
    public let latencyBudgetMS: Int?
    public let dataClasses: Set<DataClass>      // .private forbids all remote routes
    public let estimatedInputTokens: Int
    public let userOverride: String?
    public let priorFailures: [String]
}
```

### 3.3 Provider adapter — the swap point

**One protocol. Adding a provider is one file.** (`FR-AIO-04`)

```swift
public protocol ModelProvider: Sendable {
    var kind: ProviderKind { get }
    var isLocal: Bool { get }

    func availableModels() async throws -> [ModelDescriptor]
    func health() async -> ProviderHealth

    func complete(_ request: CompletionRequest) async throws -> CompletionResponse
    func stream(_ request: CompletionRequest) -> AsyncThrowingStream<StreamChunk, Error>
    func embed(_ texts: [String], model: String) async throws -> [[Float]]
}

public struct CompletionRequest: Sendable {
    public let model: String
    public let system: String?
    public let messages: [ChatMessage]
    public let jsonSchema: JSONSchema?      // provider uses native structured output if it can
    public let maxOutputTokens: Int
    public let temperature: Double
    public let stopSequences: [String]
    public let timeoutSeconds: TimeInterval
}

public struct CompletionResponse: Sendable {
    public let text: String
    public let tokensIn: Int, tokensOut: Int, cachedTokens: Int
    public let finishReason: FinishReason
    public let modelID: String
}
```

Concrete adapters: `OllamaProvider`, `OpenAICompatibleProvider` (covers LM Studio, DeepSeek,
Groq, OpenRouter, Mistral, Together, and OpenAI itself), `GeminiProvider`,
`AnthropicProvider`, `CoreMLEmbeddingProvider`.

### 3.4 Supporting actors

```swift
public actor QuotaLedger {
    public func record(_ call: AICallRecord) async

    /// The zero-spend gate. Throws `.paidModelBlocked` for any model with non-zero cost,
    /// and `.quotaExhausted(resetAt:)` when the provider's window is spent. Called before
    /// every dispatch — see 10-model-routing.md §5.
    public func authorize(_ route: Route, estimatedTokens: Int) async throws

    /// Sliding windows per provider: requests/min, requests/day, tokens/day. Persisted.
    public func headroomFraction(_ route: Route) async -> Double        // 0…1
    public func filterAvailable(_ routes: [Route], estimatedTokens: Int) async -> [Route]
    public func nextResetTime(for provider: ProviderKind) async -> Date?

    /// A 429 is a routing signal, not an error: mark the window spent until reset.
    public func recordRateLimit(_ route: Route, retryAfter: TimeInterval?) async

    /// Retained so raising the ceiling above $0.00 re-enables paid routing with one setting.
    public func spent(in: DateInterval) async -> Double
}

public actor AIJobQueue {
    public func start() async                       // resets orphaned `running` → `queued`
    public func enqueue(_ job: AIJob) async throws -> JobID
    public func cancel(_ id: JobID) async
    public func state(of id: JobID) async -> JobState
    public func observe() -> AsyncStream<QueueSnapshot>
}

public struct OutputValidator: Sendable {
    /// Validate → one repair pass (feed the error back to the same model) → escalate tier.
    public func validate<T: Decodable>(_ raw: String, as: T.Type, schema: JSONSchema)
        throws -> ValidationResult<T>
}

public struct PromptRegistry: Sendable {
    public func template(_ id: PromptTemplateID, version: String?) throws -> PromptTemplate
    public func render(_ id: PromptTemplateID, context: PromptContext) throws -> RenderedPrompt
    public var loadedVersions: [PromptTemplateID: String] { get }
}
```

---

## 4. `Retrieval`

```swift
public actor EmbeddingEngine {
    public init(modelURL: URL, computeUnits: MLComputeUnits = .cpuAndNeuralEngine)
    public func embed(_ texts: [String]) async throws -> [[Float]]      // batches of 32
    public nonisolated var dimensions: Int { get }
}

public actor VectorStore {
    /// Memory-mapped fp16 matrix. See ADR-008.
    public func append(_ vectors: [[Float]], ids: [Int64]) async throws
    public func search(_ query: [Float], k: Int, filter: Set<Int64>?) async throws -> [VectorHit]
    public func remove(ids: [Int64]) async throws       // tombstone; compact on rebuild
    public func rebuild(from: any ChunkRepository) async throws
    public var count: Int { get async }
}

public protocol SearchService: Sendable {
    /// Reciprocal-rank fusion of BM25 (FTS5) and cosine, with optional rerank.
    /// Every hit reports why it matched — see S12.
    func search(_ query: String, options: SearchOptions) async throws -> [SearchHit]
    func similar(toChunk: Int64, k: Int) async throws -> [SearchHit]
}

public struct SearchHit: Sendable {
    public let chunkID: Int64
    public let documentTitle: String
    public let headingPath: String?
    public let snippet: AttributedString      // with match highlighting
    public let score: Double
    public let matchKind: MatchKind           // .keyword | .semantic | .both
}
```

---

## 5. `Ingestion`

```swift
public protocol DocumentParser: Sendable {
    var supportedTypes: [UTType] { get }
    /// Streams blocks rather than returning a whole document — bounded memory (NFR-PRF-05).
    func parse(url: URL, progress: @Sendable (ParseProgress) -> Void)
        -> AsyncThrowingStream<DocumentBlock, Error>
}

public actor IngestPipeline {
    public func `import`(urls: [URL], options: ImportOptions) async throws -> [ImportTicket]
    public func observe(_ ticket: ImportTicket) -> AsyncStream<ImportState>
    public func retry(_ ticket: ImportTicket) async throws
    public func cancel(_ ticket: ImportTicket) async
}

public struct Chunker: Sendable {
    /// Structure-aware: never splits a fenced code block, keeps table rows together,
    /// carries the heading path onto every chunk.
    public func chunk(_ blocks: [DocumentBlock], config: ChunkConfig) -> [Chunk]
}

public struct ArchiveExtractor: Sendable {
    public struct Limits: Sendable {
        public var maxEntries = 10_000
        public var maxCompressionRatio = 100.0
        public var maxDepth = 8
        public var maxTotalBytes = 2_000_000_000
    }
    /// Throws on traversal (`..`, absolute paths) or any limit breach. FR-KBS-10.
    public func extract(_ url: URL, to: URL, limits: Limits) throws -> [URL]
}
```

Parsers: `PDFParser` (PDFKit + Vision OCR fallback), `MarkdownParser`, `DOCXParser`
(unzip + `XMLParser` over `word/document.xml` — no dependency), `PlainTextParser`,
`ImageParser` (Vision OCR), `CSVParser`, `JSONParser`, `SourceCodeParser`, `ArchiveParser`.

---

## 6. `Analytics`

```swift
public protocol MetricProvider: Sendable {
    func daily(range: DateInterval, skill: Int64?) async throws -> [DailyMetrics]
    func summary(period: Period, skill: Int64?) async throws -> PeriodSummary
    func retentionCurve(skill: Int64?) async throws -> RetentionCurve      // actual vs predicted
    func accuracyByDifficulty(skill: Int64?) async throws -> [DifficultyBand: BinStats]
    func reviewForecast(days: Int) async throws -> [Date: Int]
    func heatmap(year: Int) async throws -> [Date: Int]
}

public actor RollupProjector {
    public func project(events: [DomainEvent]) async throws         // incremental
    public func rebuildAll(progress: @Sendable (Double) -> Void) async throws  // from `event`
    /// Recomputes projections independently and diffs against stored values.
    /// Run weekly; surfaced in Diagnostics. Guards data-model weakness #1.
    public func verify() async throws -> [ProjectionDiscrepancy]
}

public struct ChartDataPreparer: Sendable {
    /// Largest-Triangle-Three-Buckets downsampling. Enforces the 2k-point cap (FR-ANL-07).
    public func downsample(_ points: [DataPoint], to maxPoints: Int) -> [DataPoint]
}
```

---

## 7. External API contracts

### 7.1 Model providers

| Provider | Endpoint | Auth | Structured output | Notes |
|---|---|---|---|---|
| Ollama | `POST http://localhost:11434/api/chat` | none | `format` = JSON schema | Also `/api/tags` for model discovery, `/api/embed` |
| LM Studio | `POST http://localhost:1234/v1/chat/completions` | none | `response_format` | OpenAI-compatible |
| Gemini | `POST .../v1beta/models/{m}:generateContent` | `x-goog-api-key` | `responseSchema` | Generous free tier; primary T2 |
| OpenAI-compatible | `POST {base}/v1/chat/completions` | `Authorization: Bearer` | `response_format: json_schema` | One adapter covers DeepSeek, Groq, OpenRouter, Mistral, Together |
| Anthropic | `POST https://api.anthropic.com/v1/messages` | `x-api-key` + `anthropic-version` | tool-use forcing | Adapter exists; no free tier, so unroutable under ADR-021 |

**Uniform handling across all providers:**

- Timeouts: 20 s connect / 120 s total (600 s for reasoning models).
- Retry: 429 and 5xx only, exponential backoff (1/2/4/8 s) with full jitter, max 4 attempts,
  honouring `Retry-After` when present.
- Never retry: 400, 401, 403, 422 — these are our bugs or the user's config, and retrying
  burns money without changing the outcome.
- Streaming: SSE parsed incrementally; a partial stream that is later cancelled is still
  billed for tokens received and is recorded as such.
- Token counting: provider-reported when available; otherwise estimated at 3.6 chars/token
  and flagged `estimated` in `ai_call`.

### 7.2 Open content sources

Only sources whose licence or official API permits it (see
[PRD § 7](01-prd.md#7-external-question-sources--the-honest-position)).

| Source | Endpoint | Rate limit | Licence |
|---|---|---|---|
| Codeforces | `GET https://codeforces.com/api/problemset.problems` | 1 req / 2 s | Public API, ToS-permitted |
| Exercism | GitHub raw, per-track repos | GitHub limits | MIT / AGPL per track — recorded per item |
| freeCodeCamp | GitHub raw | GitHub limits | BSD-3 |
| Project Euler | Static archive | polite | Free with attribution |
| MDN | GitHub `mdn/content` | GitHub limits | CC-BY-SA 2.5 |

Every imported row records `source_name`, `source_url`, and `source_license`. Attribution is
displayed wherever imported content is shown. **No HTML scraping of any site.**

---

## 8. Module dependency rules (enforced)

```
LearningCore   → Foundation only
Persistence    → LearningCore, GRDB
AIKit          → LearningCore, Persistence
Retrieval      → LearningCore, Persistence, CoreML, Accelerate
Ingestion      → LearningCore, Persistence, Retrieval, PDFKit, Vision
Analytics      → LearningCore, Persistence
DesignSystem   → SwiftUI, Charts
Feature_*      → LearningCore, DesignSystem     (+ infra protocols, never concrete types)
AppShell       → everything
```

`Tools/check-deps.swift` reads the manifest via `swift package dump-package` and fails if any
target violates the table, including any `Feature_A → Feature_B` edge. It also enforces
`LearningCore`'s purity directly against its sources: only `Foundation` may be imported, and
`Date()`, `.random(`, and `UUID()` are rejected outright — those are what make the domain
non-deterministic and untestable.

It runs at the **git pre-commit hook** and in `Tools/preflight.sh`, not as an Xcode build
phase (see [ADR-005](19-decision-log.md#adr-005-local-swiftpm-packages)). Architecture that
isn't enforced by tooling erodes; this one cannot be skipped by accident.
