# 10 — Model Routing Strategy

> **Constraint (decided 11 Aug 2026): local or free models only. Zero spend, permanently.**
> See [ADR-021](19-decision-log.md#adr-021-zero-spend-local-and-free-tier-only). This is a
> harder constraint than a low budget, and it changes the shape of this layer: the scarce
> resource is **request quota**, not money.

## 1. Objective

Use the smallest capable model, preferring **unlimited** sources (on-device, local) over
**quota-limited** ones (free-tier cloud). Never dispatch a billable request. Never let quota
exhaustion produce a broken experience — every capability degrades to something useful.

Target: ~90% of calls served by T0/T1 (unlimited), free-tier quota reserved for the work that
genuinely needs a bigger model.

---

## 2. Tiers

| Tier | What it is | Cost | Limit | Latency | Offline | Private |
|---|---|---|---|---|---|---|
| **T0** | On-device, non-LLM: Core ML embeddings, `NaturalLanguage`, deterministic Swift | $0 | **none** | 1–20 ms | ✅ | ✅ |
| **T1** | Local LLM, 3–8B via Ollama / LM Studio | $0 | **none** | 0.3–3 s | ✅ | ✅ |
| **T2** | Free-tier cloud APIs | $0 | **RPM / RPD / TPM** | 1–5 s | ❌ | ⚠️ see §8 |
| ~~T3~~ | ~~Frontier / reasoning~~ | — | — | — | — | **Removed — no free frontier tier exists** |

**T0 and T1 are unlimited and private. T2 is neither.** That asymmetry drives every routing
decision below: T2 is a scarce, non-private resource to be spent deliberately.

**T0 is a tier, not an afterthought.** A large share of what looks like AI work in this app —
similarity, deduplication, clustering, trend detection, scheduling, difficulty targeting,
bottleneck ranking — is arithmetic. In Swift it's faster, free, deterministic, testable,
private, and works on a plane.

---

## 3. Model shortlist

Verify current limits and terms at configuration time — free tiers change without notice.
The app reads these from the `model` and `provider` tables and surfaces staleness in
Diagnostics.

### T1 — local, unlimited (via Ollama)

| Model | Size | Why |
|---|---|---|
| **Qwen3 8B** | ~5 GB q4 | Best general small model; strong structured-output adherence — the deciding factor at T1 |
| Qwen3 14B | ~9 GB q4 | If RAM allows. Meaningfully better at item generation, which matters more now that T2 is rationed |
| Llama 3.1 8B | ~4.7 GB q4 | Fallback; weaker JSON adherence |
| Gemma 3 4B | ~3 GB q4 | 8 GB machines; tagging and classification only |
| **bge-small-en-v1.5** | 65 MB fp16 | Embeddings — **in-process Core ML**, not Ollama |

**Default: Qwen3 8B**, with 14B recommended if there's headroom. Under a zero-spend
constraint the local model is doing more work than it would otherwise, so it's worth the RAM.

### T2 — free-tier cloud

| Provider | Typical free allowance | Trains on data? | Notes |
|---|---|---|---|
| **Google Gemini** (Flash / Flash-Lite) | Generous RPM + daily cap | **Yes**, on the free tier | Primary T2. Native structured output, fast, the most usable free tier available |
| **Groq** | Modest RPM/RPD, per model | Check current terms | Extremely low latency — best for interactive tutoring |
| **OpenRouter** `:free` variants | Per-model daily caps | Varies by upstream | Useful breadth; quality varies. Good as overflow |
| **Cerebras / Mistral / Together** free tiers | Varies | Varies | Optional extra headroom |

**Configure two or three.** Not one (no headroom when a daily cap hits), not five (each is a
key, a health check, a quota window, and a source of behavioural drift).

---

## 4. Routing table

Authoritative defaults. Editable per capability in Settings (S17); overrides are shown
against the default so drift is visible.

`U` = unlimited tier · `Q` = consumes free-tier quota.

| Capability | Default | Fallbacks | Offline | Escalate when |
|---|---|---|---|---|
| `Embed` | T0 `U` | — | T0 | never |
| `ClassifyMistake` | T1 `U` | T2 `Q` → defer | T1 | schema fail ×2, or eval < 0.75 |
| `TagConcepts` | T1 `U` | defer | T1 | schema fail ×2 |
| `SummarizeDocument` | T1 `U` | T2 `Q` → defer | T1 | doc > 40k tokens |
| `GenerateCards` | T1 `U` | T2 `Q` | T1 | schema fail ×2 |
| `StudyPartnerTurn` | T1 `U` | — | T1 | never — this mode is deliberately local |
| `GradeFreeText` | T1 `U` provisional | T2 `Q` confirm | T1 | user disputes, or item is `expert` |
| `GenerateItems` | **T2 `Q`** | T1 → pool only | T1, badged | verification reject rate > 15% |
| `VerifyItem` | **T2 `Q`** (different model from the generator) | T1 → defer | defer | never |
| `TutorTurn` | **T2 `Q`** | T1 → T0 retrieval-only | T1 | 2 consecutive "explain differently" |
| `ExplainDifferently` | T2 `Q` | T1 | T1 | — |
| `InterviewTurn` | T2 `Q` | T1 (weaker, stated) | T1 | — |
| `GenerateConceptGraph` | T2 `Q` **best available** | T1 → seed graph → manual | seed graph | cycles > 3, or < 8 concepts |
| `GenerateRoadmap` | T2 `Q` | **T0 algorithmic ordering** | T0 | schema fail |
| `WeeklyNarrative` | T1 `U` | T2 `Q` | T1 | never |
| `DiagnoseBottleneck` | **T0** ranking + T1 prose | — | T0 | never |

Three rows moved *down* a tier versus the paid design, and one moved *up*:

- **`GradeFreeText` → T1 by default.** Grading is high-volume and quota is precious. Local
  grading is provisional; a T2 confirmation pass runs only on dispute or on expert items.
- **`WeeklyNarrative` → T1.** The numbers are computed in Swift anyway
  ([09 § 5](09-prompt-architecture.md#capabilitiesweekly_narrativev1md)); the model only
  writes prose from a JSON summary. An 8B model does that adequately.
- **`DiagnoseBottleneck` → T0 for the ranking.** It was always a pure graph computation; now
  only the explanation touches a model.
- **`VerifyItem` stays at T2 and stays quota-funded.** Verification is what protects the
  mastery model ([ADR-016](19-decision-log.md#adr-016-verification-before-mastery-contribution)).
  Cutting it to save quota would be a false economy — generate fewer items instead.

**Quota priority when contended:** `GenerateItems` > `VerifyItem` > `TutorTurn` > everything
else. If the daily cap is close, generation and verification win; tutoring falls back to
local. Practice material you can't produce is a broken session; a shorter explanation isn't.

---

## 5. Routing algorithm

```swift
func route(capability: CapabilityID, context: RoutingContext) async throws -> Route {
    let policy = table[capability]!

    // 1. Hard gate: private data never leaves the device.
    if context.dataClasses.contains(.private) {
        guard let local = localRoute(for: policy) else { throw .privateDataNoLocalModel }
        return local
    }

    // 2. Explicit user override.
    if let override = context.userOverride { return Route(modelID: override) }

    // 3. Candidates, unlimited-first, then quota-limited.
    var candidates = policy.chain
        .filter { context.isOnline || $0.isLocal }
        .filter { !context.priorFailures.contains($0.modelID) }
        .filter { healthCache.isHealthy($0) }
        .filter { context.estimatedInputTokens < $0.contextTokens * 0.8 }

    // 4. THE ZERO-SPEND GATE. Structural, not advisory. Sits beside the egress check.
    candidates = candidates.filter { $0.isFree }        // cost == 0 for input AND output

    // 5. Quota filter — drop anything whose window is exhausted or would be by this call.
    candidates = await quotaLedger.filterAvailable(candidates,
                                                   estimatedTokens: context.estimatedInputTokens)

    // 6. Order: unlimited tiers first; among quota-limited, most headroom first
    //    (NOT cheapest — they're all free; spread load to delay exhaustion).
    candidates.sort { a, b in
        if a.isUnlimited != b.isUnlimited { return a.isUnlimited }
        return await quotaLedger.headroomFraction(a) > quotaLedger.headroomFraction(b)
    }

    // 7. Latency gate for interactive work.
    if let ms = context.latencyBudgetMS {
        candidates = candidates.filter { healthCache.p50Latency($0) < ms }
    }

    guard let chosen = candidates.first else {
        return try degradedRoute(for: capability, context: context)   // never a silent failure
    }
    return chosen
}
```

**Two structural gates**, both at the transport layer where they cannot be bypassed by future
code: the private-data check ([14 § 4](14-security.md#4-egress-control)) and the
`isFree` check. A non-free model is unreachable by construction.

### `QuotaLedger`

```swift
actor QuotaLedger {
    // Sliding windows per provider: requests/min, requests/day, tokens/min, tokens/day.
    // Persisted, restored on launch, reset on the provider's own schedule.
    func authorize(_ route: Route, estimatedTokens: Int) async throws
    func record(_ call: AICallRecord) async
    func headroomFraction(_ route: Route) async -> Double     // 0…1
    func filterAvailable(_ routes: [Route], estimatedTokens: Int) async -> [Route]
    func nextResetTime(for provider: ProviderKind) async -> Date?
    /// A 429 is a routing signal, not an error: mark the window exhausted until reset.
    func recordRateLimit(_ route: Route, retryAfter: TimeInterval?) async
}
```

**429 handling is first-class.** A rate-limit response marks that provider's window exhausted
until its reset time, and routing moves on immediately — no retry loop against a wall.
Providers are probed again only after `nextResetTime`.

---

## 6. Degradation ladder

Every capability has a defined bottom rung. **Nothing simply fails.**

| Capability | T2 free | T1 local | T0 / none |
|---|---|---|---|
| Item generation | full quality, verified | simpler items, badged unverified | existing pool + review items only |
| Verification | cross-model check | self-consistency only, marked weaker | item stays `unverified`, never graded |
| Tutoring | good, cited | short, uncited, badged | *"Here are the 3 most relevant passages from your library"* |
| Grading | confirmation pass | provisional rubric grade | self-assessment against the reference answer |
| Mistake classification | high quality | good | heuristic from latency + confidence + correctness, flagged |
| Concept graph | acceptable, **expect to edit it** | rough draft | 12 built-in seed graphs, or manual authoring |
| Roadmap | acceptable | terse | **pure algorithmic ordering** — topological sort + bottleneck rank |
| Weekly review | narrative | narrative | the computed numbers, no prose |

**Two rungs are worth calling out under the zero-spend constraint:**

- **Roadmap at T0 is genuinely good.** Ordering concepts is a graph problem the app already
  solves ([07 § 1.2](07-module-api.md#12-algorithms--the-heart-of-the-package)). The model
  only adds prose and pacing. Losing it costs polish, not correctness.
- **Concept graph is the real casualty.** It's the one capability that genuinely wanted a
  frontier model, and there isn't a free one. Mitigations: it runs **once per skill**, the
  proposed graph is reviewed and edited before anything is persisted (`FR-KNW-06`), 12 seed
  graphs cover the common domains, and regeneration preserves all user edits (`FR-KNW-07`).
  **Expect to spend 10 minutes editing a generated graph.** That's the honest cost of $0.

---

## 7. Quota management

Five mechanisms replacing the four cost controls of a paid design:

1. **Unlimited-first routing.** The cheapest quota is the one you don't spend. Anything T1 can
   do adequately, T1 does.
2. **Batching.** Item generation batches **8 per call** (up from 5) — one request produces a
   day of practice. Classification and tagging coalesce up to 20 items per call.
3. **Caching, three layers.** Prefix caching where providers support it; exact-match
   `response_cache` keyed by `prompt_hash`; content-addressed embeddings that are never
   recomputed. A cache hit costs zero quota.
4. **Quota-aware provisioning.** The Provisioner
   ([11 § 4](11-offline-and-sync.md#4-pre-provisioning--the-provisioner)) runs against
   *remaining daily headroom*, not a dollar budget: it consumes at most 40% of the day's
   remaining requests, leaving room for interactive work.
5. **Curated free problems.** Codeforces, Exercism, freeCodeCamp, and Project Euler are free,
   legal, unlimited, and consume **no quota at all**. Under a zero-spend constraint these stop
   being a nice-to-have — they are the cheapest practice volume available, and the roadmap
   promotes them accordingly.

**The sidebar meter changes** from dollars to headroom:

```
▲ Gemini 71% · Groq 44% · local ∞
```

Clicking shows per-provider windows and reset times.

---

## 8. The privacy cost of free tiers

**This is the real price of $0, and it is not hidden.**

Paid API tiers typically exclude your data from model training by contract. **Free tiers
frequently do not.** Under this configuration, study content routed to T2 — your questions,
your answers, your mistakes, retrieved passages from non-private documents — may be readable
by the provider and used to improve their models.

The app's response:

| Mechanism | Effect |
|---|---|
| **`provider.trains_on_data` flag** | Set per provider, shown in Settings and on every row of the egress log |
| **Private documents never leave the device** | Unchanged gate ([14 § 4](14-security.md#4-egress-control)), now doing more work. Mark anything sensitive `Private` and it is T1/T0 only, permanently |
| **Default posture: free tier = public** | The app assumes anything sent to a training-enabled provider is readable by them, and says so in the egress log summary |
| **Local-only mode** | One switch in Settings routes *everything* to T1/T0. Quality drops; privacy becomes absolute. Available at any time, including per-skill |
| **Egress log** | Records exactly what data classes went to which provider, and whether that provider trains on data |

If a particular skill is sensitive — work material, anything under NDA — mark its documents
Private and set that skill to local-only. The mechanism already exists; this decision just
makes it matter more.

---

## 9. Evaluation-driven promotion

Routing defaults aren't guesses. Before a model becomes a capability's default:

```
Tools/run-evals --capability generate_items --models qwen3:8b,qwen3:14b,gemini-flash
```

```
generate_items.v3            gemini-flash    qwen3:14b    qwen3:8b
  schema valid                  40/40          37/40        31/40
  reference solution passes     38/40          29/40        19/40
  distractors traceable         36/40          25/40        14/40
  difficulty within 1 band      35/40          28/40        22/40
  ──────────────────────────────────────────────────────────────
  composite                     0.92           0.71         0.53
  quota cost                    8 req          0            0
  p50 latency                   3.1 s          14 s         8.2 s
```

Under zero spend this table answers a sharper question than before: **is T1 good enough to
save the quota?** For `generate_items` the gap (0.92 vs 0.71) says no — spend the quota. For
`classify_mistake` and `weekly_narrative`, T1 is expected to close it. The evals decide, not
intuition.

**Gates:** composite may not drop > 3 points to promote a prompt version; adversarial cases
are pass/fail. Full run now costs **$0** — so it runs weekly on a schedule rather than
sparingly.

---

## 10. Model migration

Free-tier model availability changes more often than paid, so this matters more here.

- **Prompts are model-agnostic.** No provider-specific formatting in capability prompts.
- **`ai_call` records model and prompt version**, so a quality regression after a forced swap
  is diagnosable rather than mysterious.
- **Dead model detection**: an id that stops resolving triggers automatic in-tier fallback
  plus a Diagnostics warning naming it.
- **Free-tier terms change**: a `terms_checked_at` date per provider; Diagnostics flags any
  provider unreviewed for 180 days, since limits and training policies drift silently.
- **Embeddings are the one hard migration.** Changing the embedding model invalidates the
  vector store. Handled as a background re-embedding job with progress UI, old vectors
  readable until complete, model id recorded per vector so a mixed state is detectable.
  ~8 minutes for 200k chunks on the ANE — and free, since embeddings are T0.
