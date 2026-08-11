import Foundation

/// Core ML embeddings, the memory-mapped fp16 vector store, FTS5 integration, and hybrid
/// search with reciprocal-rank fusion.
///
/// Landing in **M7**. No vector database — brute-force cosine over an mmap'd matrix is
/// faster at this corpus size and carries no dependency (ADR-008).
public enum Retrieval {
    public static let plannedMilestone = "M7"
}
