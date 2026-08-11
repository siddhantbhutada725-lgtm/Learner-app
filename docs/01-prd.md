# 01 — Product Requirements Document

## 1. User

Single user. You. Technically expert (builds software), self-directed, time-constrained,
learning multiple domains in parallel. This is important because it removes an enormous
amount of usual product work: no onboarding funnel, no permission model, no
internationalization, no accessibility-as-compliance (accessibility is still done — for
quality — but not certified), no analytics-on-users, no support surface, no billing.

It also *adds* one requirement most apps don't have: **the user will read the code and the
data**. The schema should be legible. The app should be inspectable. `sqlite3` on the
database file should be a supported debugging path.

## 2. Product pillars

Five pillars. Every feature belongs to exactly one. Features that belong to none are cut.

| Pillar | Question it answers | Core surfaces |
|---|---|---|
| **P1 — Know** | What do I know and not know? | Diagnostic, mastery map, concept graph |
| **P2 — Practice** | What should I do right now? | Today, session engine, item generation |
| **P3 — Remember** | What am I about to forget? | FSRS scheduler, review queue, flashcards |
| **P4 — Improve** | What keeps going wrong? | Mistake ledger, patterns, coaching |
| **P5 — Understand** | Am I actually getting better? | Analytics, insights, learner model |

Supporting (not pillars, but required): **Library** (knowledge base), **Chat** (freeform AI),
**Settings**.

## 3. Feature inventory

Priority: **P0** = MVP, must exist for the app to be worth using. **P1** = high value,
early post-MVP. **P2** = valuable, deferred. **P3** = speculative, see
[Future Enhancements](18-future-enhancements.md).

### P1 — Know

| ID | Feature | Pri | Notes |
|---|---|---|---|
| K1 | Create domains and skills (built-in + fully custom) | P0 | User-authored domains are first class, not an afterthought |
| K2 | AI-generated concept graph per skill (DAG with prerequisites) | P0 | Editable by hand; AI proposes, user disposes |
| K3 | Adaptive diagnostic interview on skill creation | P0 | Never asks "are you a beginner"; infers level from performance |
| K4 | Per-concept mastery estimate with visible components | P0 | θ (ability) + retention + recency + coverage, each inspectable |
| K5 | Mastery map / skill graph visualisation | P1 | Interactive DAG, colour-coded by mastery |
| K6 | Manual concept override ("I already know this") | P0 | Trust requires an escape hatch |
| K7 | Re-diagnosis on demand or after long absence | P1 | Auto-suggested after 45 days idle on a skill |

### P2 — Practice

| ID | Feature | Pri | Notes |
|---|---|---|---|
| PR1 | **Today** screen — the single default entry point | P0 | One screen answers "what now"; everything else is optional |
| PR2 | Session engine: learn → example → practice → quiz → recap | P0 | Segmented, resumable, interruptible |
| PR3 | AI item generation (8 types, 5 difficulty bands) | P0 | MCQ, short, long, coding, debugging, system design, practical, interview |
| PR4 | Item verification pipeline before an item can be graded | P0 | See [AI Architecture § Verification](08-ai-architecture.md#7-item-verification) |
| PR5 | Adaptive difficulty via Elo (item rating vs learner θ) | P0 | Targets the 85% success band |
| PR6 | Interleaving across concepts within a session | P1 | Blocked practice is the default failure mode; interleave deliberately |
| PR7 | Code editor with syntax highlighting + run | **P0** | Promoted by the DSA-first decision — it is the core loop, and `executed` verification depends on it. Sandboxed; see [Security](14-security.md#7-executing-generated-code) |
| PR8 | Interview simulation mode (timed, spoken or typed) | P1 | Distinct session type with its own rubric |
| PR9 | 30-day adaptive plan generation | P1 | Plan is a *suggestion surface*, re-planned weekly from actuals |
| PR10 | External resource curation (links, not scraped content) | P2 | See [§7 External sources](#7-external-question-sources--the-honest-position) |
| PR11 | Offline pre-provisioning of upcoming items | P1 | Generate 3 days ahead while online + on power |

### P3 — Remember

| ID | Feature | Pri | Notes |
|---|---|---|---|
| R1 | FSRS scheduler with per-card state | P0 | Not SM-2. See [ADR-011](19-decision-log.md#adr-011-fsrs-over-sm-2) |
| R2 | Review queue with due counts and load smoothing | P0 | Cap daily reviews; spread overdue backlog rather than dumping it |
| R3 | Auto-generated cards from session content | P0 | Cloze + Q/A, from material actually studied |
| R4 | Manual card authoring and editing | P1 | |
| R5 | FSRS parameter optimisation from personal review log | P2 | Requires ≥1,000 reviews before it beats defaults |
| R6 | Leech detection and remediation | P1 | Cards failed ≥8 times get re-taught, not re-drilled |

### P4 — Improve

| ID | Feature | Pri | Notes |
|---|---|---|---|
| M1 | Every incorrect attempt recorded as a structured mistake | P0 | Attempt → classified mistake, always |
| M2 | Mistake taxonomy (conceptual / procedural / careless / recall / time / confidence) | P0 | Fixed top-level taxonomy, AI assigns subtype |
| M3 | Pattern clustering across mistakes (embedding + rules) | P1 | "You confuse pass-by-value with pass-by-reference" — 14 times |
| M4 | Per-pattern trend: improving / flat / worsening | P1 | With sample size shown, because n is small |
| M5 | Targeted remediation session for a pattern | P1 | One-click "drill this weakness" |
| M6 | Confidence calibration tracking | P1 | Pre-answer confidence vs actual → over/under-confidence score |

### P5 — Understand

| ID | Feature | Pri | Notes |
|---|---|---|---|
| A1 | Daily / weekly / monthly / yearly analytics | P1 | Rollups precomputed; see [Data Model](04-data-model.md) |
| A2 | Charts: heatmap, timeline, radar, mastery map, streak, retention curve | P1 | All fed by rollup tables, never live aggregation |
| A3 | Learning velocity, retention rate, focus time, consistency | P1 | Each with a plain-English definition available in-place |
| A4 | Burnout / overload signals | P2 | Presented as questions. See [AI Architecture § Affect](08-ai-architecture.md#8-affect-and-state-inference) |
| A5 | Learner model viewer — everything the AI believes about you | P1 | **Editable and deletable.** Non-negotiable for trust |
| A6 | Weekly AI-written review with concrete next actions | P1 | Grounded strictly in the week's actual data |
| A7 | Statistical honesty guards (hide trends below n threshold) | P1 | Small-n is the default state for one user |

### Supporting

| ID | Feature | Pri | Notes |
|---|---|---|---|
| L1 | Import PDF, MD, DOCX, TXT, images, CSV, JSON, code, ZIP | P1 | See [File Handling](12-file-handling.md) |
| L2 | Extraction → chunking → embedding → hybrid index | P1 | |
| L3 | Document summarisation and concept linking | P1 | Chunks link into the same concept graph as everything else |
| L4 | Cross-document search (semantic + keyword) | P1 | |
| L5 | Citations from KB inside tutoring answers | P1 | Grounding is what makes this worth building |
| C1 | Freeform chat with full learner context | P0 | |
| C2 | Chat → action (create card, log mistake, add concept) | P1 | |
| S1 | Provider/model configuration + key management | P0 | |
| S2 | Cost dashboard with hard ceiling | P0 | |
| S3 | Backup / restore / export | P0 | |
| S4 | Command palette (⌘K) | P1 | |
| S5 | Menu bar extra + notifications | P2 | |
| S6 | Undo/redo everywhere destructive | P0 | |

## 4. The MVP cut

**Blunt recommendation: the MVP is P0 only, and it is still ~12 weeks of solo work.**

MVP = K1, K2, K3, K4, K6 · PR1, PR2, PR3, PR4, PR5 · R1, R2, R3 · M1, M2 · C1 · S1, S2, S3, S6.

That is: create a skill, get diagnosed, get a concept graph, run real sessions with
verified adaptive items, have reviews scheduled by FSRS, have mistakes recorded, chat with
full context, and never lose data. **No analytics dashboard, no knowledge base, no plans,
no pattern clustering** in MVP.

Cutting analytics from MVP is deliberate and will feel wrong. It is correct: analytics over
two weeks of data for one user is noise, and building charts before there is data to chart
is the classic way this kind of project stalls before it's ever usable.

## 5. Acceptance criteria (MVP)

The MVP is done when all of these pass, on real usage, not fixtures:

1. I can add a custom skill, be diagnosed in < 10 minutes, and get a concept DAG I agree with.
2. Pressing **Start** on Today launches a session in < 1 second with items already available.
3. In a 25-minute session I answer ≥ 15 items, of which 75–90% are correct.
4. Every wrong answer produces a mistake record with a classification I don't disagree with.
5. Tomorrow's Today screen shows reviews scheduled by FSRS, and the counts are sane.
6. Quitting mid-session (⌘Q or `kill -9`) and relaunching restores the session exactly.
7. Airplane mode: I can still run a session from pre-provisioned items and review everything.
8. Total AI spend for a week of daily use is $0, and free-tier quota is never exhausted
   before the day's session is done.
9. `⌘Z` undoes every destructive action I can find.
10. `sqlite3 praxis.db "PRAGMA integrity_check"` returns `ok` after the crash harness.

## 6. Non-goals for v1

Explicitly out of scope, to be revisited only after MVP ships and is used for a month:

- Multi-device sync (see [Offline & Sync § Multi-device](11-offline-and-sync.md#8-multi-device-sync-deferred))
- iOS/iPadOS companion
- Voice input/output
- Video content generation or playback beyond linking out
- Any form of social, sharing, or leaderboard
- Plugin/extension system
- Handwriting or Apple Pencil input
- Automatic web research during a session (latency + injection risk)

## 7. External question sources — the honest position

The brief lists LeetCode, GeeksForGeeks, HackerRank, Codeforces, AtCoder, NeetCode, Project
Euler, Exercism, FreeCodeCamp, MDN, and official docs.

**What is actually legally and technically available:**

| Source | Reality |
|---|---|
| LeetCode | No public API. ToS prohibits scraping. **Links + your own notes only.** |
| GeeksForGeeks | ToS prohibits scraping. **Links only.** |
| HackerRank | No public content API for problems. **Links only.** |
| Codeforces | ✅ **Official public API** (`codeforces.com/api/`) — problemset, tags, difficulty ratings. Fully usable. |
| AtCoder | Community API (`kenkoooo` problems API), widely tolerated, no official ToS grant. Usable with care. |
| NeetCode | Curated list is public; it's a *list*, not content. **Links + ordering only.** |
| Project Euler | ✅ Problems are freely published and archived; attribution required. Usable. |
| Exercism | ✅ **Open source** (MIT/AGPL per track) — exercises available from GitHub. Fully usable. |
| freeCodeCamp | ✅ **Open source** (BSD-3) — curriculum available from GitHub. Fully usable. |
| MDN | ✅ **CC-BY-SA 2.5+** — content usable with attribution. |
| Official docs | Varies per project; most permissive licences. Check per source. |

**Therefore the design is:**

- A `resource` table storing **links with metadata** (title, source, difficulty, tags,
  concept mapping) for everything. Links are always legal.
- An **importer** for the genuinely open sources (Codeforces API, Exercism, freeCodeCamp,
  Project Euler, MDN) that stores content locally with licence + attribution recorded on
  every row.
- **No scraper.** Ever. Not for legal risk alone — scrapers break constantly and become the
  most expensive part of the app to maintain.
- The bulk of practice volume comes from **AI generation with verification**, with curated
  external problems as the "real-world calibration" layer.

This is a genuine reduction from the brief's implication. It is the correct one.

## 8. Content quality position

AI-generated questions are the volume engine and they *will* be wrong sometimes. The product
answer is not "use a bigger model" — it's an explicit verification state on every item, and
a rule that unverified items can be *practised* but never *graded* into your mastery
estimate. See [AI Architecture § 7](08-ai-architecture.md#7-item-verification).

Every item carries a **⚠︎ unverified** badge in the UI until it passes. You can confirm or
reject any item in one keystroke; your judgement is the highest-authority verification
signal and feeds back into generation prompts.
