# 12 — File Handling & Knowledge Base Architecture

## 1. Pipeline

```
 ┌────────┐   ┌──────────┐   ┌─────────┐   ┌───────────┐   ┌───────┐
 │ INTAKE │──▶│ QUARANTINE│──▶│ EXTRACT │──▶│ NORMALISE │──▶│ CHUNK │──┐
 └────────┘   └──────────┘   └─────────┘   └───────────┘   └───────┘  │
   drag&drop    validate       parser        Markdown +      structure │
   ⌘O           type, size     per UTType    block model     aware     │
   Services     limits                                                 │
                                                                       ▼
 ┌────────┐   ┌────────┐   ┌────────┐   ┌───────────┐   ┌──────────────┐
 │ SEARCH │◀──│ INDEX  │◀──│ EMBED  │◀──│ DEDUPE    │◀──│ (chunks)     │
 └────────┘   └────────┘   └────────┘   └───────────┘   └──────────────┘
               FTS5 +       Core ML      content hash
               vec file     ANE, b=32
                    │
                    ▼
              ┌──────────┐   ┌───────────┐
              │ TAG      │──▶│ SUMMARISE │   (deferrable AI jobs, T1)
              └──────────┘   └───────────┘
```

Every stage is **persisted** (`document.import_state`), so import is resumable across quit
and crash. A 340-page PDF interrupted at page 200 resumes at page 200.

---

## 2. Supported types

| Type | UTType | Extractor | Notes |
|---|---|---|---|
| PDF (text) | `com.adobe.pdf` | PDFKit page-by-page | Layout-aware; column detection via text-block geometry |
| PDF (scanned) | same | Vision `VNRecognizeTextRequest` | Auto-detected: < 50 chars/page → OCR |
| Markdown | `net.daringfireball.markdown` | Native parse | Heading structure preserved as-is |
| Plain text / RTF | `public.plain-text`, `public.rtf` | Foundation | |
| DOCX | `org.openxmlformats…` | Unzip + `XMLParser` over `word/document.xml` | **No dependency.** Styles → heading levels |
| Images | `public.image` | Vision OCR + optional VLM caption | HEIC, PNG, JPEG, TIFF |
| CSV | `public.comma-separated-values` | Streaming RFC 4180 parser | Header sniffing, type inference, statistical summary |
| JSON | `public.json` | `JSONSerialization` streaming | Schema inference; large arrays sampled |
| Source code | `public.source-code` | Language detect + structural split | Split on top-level declarations, never mid-function |
| ZIP | `public.zip-archive` | `ArchiveExtractor` with hard limits | See §5 |
| EPUB | `org.idpf.epub-container` | Unzip + XHTML parse | P2 |

**DOCX without a dependency** is a deliberate choice: it's a ZIP containing XML, and
`Foundation`'s `XMLParser` handles it in ~150 lines. Adding a 15k-line Office library to
read paragraph text is a bad trade for a personal app.

---

## 3. Extraction details

### PDF

```swift
for pageIndex in 0..<document.pageCount {
    try Task.checkCancellation()
    autoreleasepool {                          // PDFKit accumulates aggressively
        let page = document.page(at: pageIndex)
        let text = page?.string ?? ""
        if text.count < 50 && page != nil {
            blocks += ocr(page!)               // scanned page fallback
        } else {
            blocks += parseLayout(page!)       // heading detection from font size + weight
        }
        progress(.page(pageIndex + 1, of: document.pageCount))
    }
}
```

- **One page at a time.** Never `document.string` — that materialises the whole document and
  blows the memory budget on a 2,000-page reference.
- `autoreleasepool` per page is required, not optional: PDFKit's autoreleased objects will
  otherwise accumulate for the whole loop.
- Heading detection uses relative font size (> 1.2× the page's modal size) plus weight.
  Imperfect, and good enough — heading paths are a retrieval aid, not a contract.

### OCR

`VNRecognizeTextRequest` with `.accurate`, language correction on, running on the ANE.
Roughly 0.3 s/page on Apple Silicon. Confidence is recorded per block; blocks below 0.4 are
kept but marked low-confidence and down-weighted in retrieval.

### Source code

Split on top-level declarations by language-specific regex — functions, types, classes.
Never split mid-declaration; a chunk containing half a function is worse than useless for
retrieval. Each chunk carries `language` and the enclosing declaration name as its heading
path.

**Not using tree-sitter**, despite it being the "right" answer: it's a C dependency with
per-language grammars for a feature (code chunking) that regex handles adequately for
retrieval purposes. Revisit only if code search proves poor in practice.

---

## 4. Chunking

```swift
public struct ChunkConfig: Sendable {
    var targetTokens = 640
    var maxTokens    = 1024
    var minTokens    = 96
    var overlapRatio = 0.15
    var respectStructure = true
}
```

Rules, in priority order:

1. **Never split a fenced code block.** If it exceeds `maxTokens`, it becomes its own
   oversized chunk. A truncated code block is noise in an embedding.
2. **Never split a table row.** Tables under `maxTokens` stay whole; larger ones split on row
   boundaries with the header repeated.
3. **Prefer heading boundaries**, then paragraph, then sentence. Never mid-sentence.
4. **Carry the heading path** onto every chunk (`"Ch 3 › Trees › Traversal"`). This is
   cheap, hugely improves both retrieval and the readability of citations, and is what makes
   "CLRS §22.2 p.594" possible in the UI.
5. **Overlap 15%** at the sentence boundary nearest the target.
6. Chunks below `minTokens` merge forward, unless they are a heading-only chunk (dropped).

**Why 640 tokens:** small enough that an embedding represents one idea rather than averaging
three; large enough to carry context. Empirically the sweet spot for a 384-dim model on
technical prose. Configurable, and the knowledge base can be re-chunked in the background if
it needs tuning.

---

## 5. Archive safety

ZIP is an attack surface even when the archive is your own — a mis-crafted archive can fill
the disk or write outside the destination.

```swift
public struct Limits {
    var maxEntries = 10_000
    var maxCompressionRatio = 100.0     // per entry, catches zip bombs
    var maxDepth = 8
    var maxTotalBytes = 2_000_000_000
    var maxSingleEntryBytes = 500_000_000
}
```

Rejected outright: absolute paths, any `..` component, symlinks, entries whose resolved
destination escapes the extraction root, and nested archives beyond depth 8. Each rejection
reports the specific offending entry rather than a generic failure — an import that fails
without saying why is an import you can't fix.

Extraction goes to a quarantine directory first; files move into the blob store only after
the whole archive validates.

---

## 6. Blob store

Content-addressed:

```
blobs/a3/f2/a3f2c8e1…9b4f          # sha256, 2-level sharding
```

- **Dedup is free.** Importing the same PDF twice creates one blob and two `document` rows
  pointing at it (or offers to link rather than duplicate).
- **Verification is free.** The filename *is* the checksum.
- Sharding at two levels keeps directory entry counts reasonable for a 10k-document library.
- Originals are **never modified**. Export reproduces them byte-identically (`FR-KBS-12`).
- Writes are atomic: temp file → `fsync` → `rename()`.

---

## 7. Embedding

```swift
actor EmbeddingEngine {
    // bge-small-en-v1.5 class: 384 dims, ~33M params, ~65 MB fp16
    // MLComputeUnits.cpuAndNeuralEngine — ANE is ~4× faster and far more power-efficient
    func embed(_ texts: [String]) async throws -> [[Float]]   // batches of 32
}
```

| | |
|---|---|
| Throughput | ~500 chunks/s on M-series ANE |
| 200k-chunk corpus | ~7 minutes, one time |
| Storage | fp16 in a memory-mapped matrix: 200k × 384 × 2 B = **153 MB** |
| Query | Accelerate `vDSP` cosine over the mmap'd matrix: **~12 ms for 200k vectors** |

**No vector database.** At this scale a brute-force scan over a contiguous fp16 matrix is
faster than an ANN index would be after its own overhead, needs no C dependency, has no index
build step, no recall loss, and no staleness. Revisit only past ~500k chunks
([ADR-008](19-decision-log.md#adr-008-brute-force-vector-search-before-an-index)).

Vectors are keyed by `chunk.id`. Deletion tombstones the row; compaction happens on rebuild.
The whole file is regenerable from the database, so it is excluded from backups.

---

## 8. Hybrid search

```
query
 ├─▶ FTS5 BM25                    top 30
 ├─▶ embed query (T0) → cosine    top 30
 ├─▶ reciprocal-rank fusion       score = Σ 1/(60 + rank_i)
 ├─▶ concept boost ×1.3           if chunk is tagged with the active concept
 ├─▶ rerank top-12 → top-5        (T1, skipped when offline-cheap or latency-bound)
 └─▶ dedupe: max 2 chunks/document
```

Every hit reports **why it matched** — keyword, semantic, or both — and the UI shows it
(S12). Hybrid retrieval that can't explain itself is indistinguishable from randomness, and
when a search feels wrong you need to know which half failed.

**Concept boosting is the app's structural advantage over generic RAG.** We know exactly what
the user is studying right now, so relevance isn't purely a similarity guess.

---

## 9. Concept linking

After indexing, chunks are tagged against the concept graph:

```
For each chunk (batched 20 per call, T1 local, deferrable):
    candidate concepts = top-10 by embedding similarity to concept name + summary
    model picks 0–3 with a confidence each
    persist to chunk_concept where confidence >= 0.6
```

Candidates are pre-filtered by embedding similarity so the model sees 10 options rather than
600 — that's what makes an 8B local model adequate for this, and free.

Result: opening "Shortest paths" shows every passage in your library that covers it, across
every document, automatically. This is the feature that makes importing your own material
worth doing.

---

## 10. Memory discipline

`NFR-PRF-05` caps peak memory at 600 MB while importing a 500 MB corpus. Achieved by:

| Rule | Mechanism |
|---|---|
| Never load a whole file | Streaming parsers; `AsyncThrowingStream<DocumentBlock>` |
| Bounded parallelism | 3 concurrent files, 1 concurrent extraction per file |
| Autorelease discipline | `autoreleasepool` per page/entry in every loop touching PDFKit or Vision |
| Backpressure | Chunk buffer capped at 500; embedding waits rather than accumulating |
| Flush regularly | Chunks written to SQLite every 200, not at the end |
| mmap, don't read | Vector file is mapped; the OS manages residency |
| Blob streaming | Files copied to the blob store with a 1 MB buffer, never read into memory |

Verified by an XCTest performance test with a `XCTMemoryMetric` baseline over a fixture
corpus (`NFR-PRF-05`).

---

## 11. Failure handling

| Failure | Behaviour |
|---|---|
| Unsupported type | Stored as a blob, listed, not indexed. Not an error — it's still your file |
| Corrupt PDF | Extract what's readable; mark `partial` with the page range that failed |
| OCR yields nothing | Mark `failed(no_text)`, keep the blob, offer manual notes |
| Encrypted PDF | Prompt for the password once, don't store it, extract, discard it |
| Disk full mid-import | Abort cleanly, roll back that document's rows, keep the batch's completed files |
| Embedding model missing | Index FTS5 only; queue embedding; search works in keyword-only mode with a notice |
| Archive limit exceeded | Reject that archive, name the specific violating entry, continue the batch |
| Duplicate content hash | Link to the existing document; offer "import as separate copy" |

**One file's failure never aborts a batch** (`FR-KBS-02`). Each file's state is independent
and individually retryable.

---

## 12. Privacy classification

Documents can be marked **Private** (`document.privacy = 'private'`).

Private documents:

- are excluded from every non-local model call — enforced in the transport layer via
  `RoutingContext.dataClasses`, not by remembering to check (`NFR-SEC-04`)
- are still fully embedded, indexed, and searchable locally
- can still ground tutoring, but only when a local model is routed; if only cloud models are
  available the app says *"This answer can't use your private documents because it's running
  on a cloud model"* rather than silently omitting them

Silent omission is the failure mode to avoid: an answer that quietly ignores half your
library is worse than one that tells you it did.
