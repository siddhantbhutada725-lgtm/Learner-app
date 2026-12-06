import Foundation

/// Core ML embeddings, the memory-mapped fp16 vector store, FTS5 integration, and hybrid
/// search with reciprocal-rank fusion.
///
/// Landing in **M7**. No vector database — brute-force cosine over an mmap'd matrix is
/// faster at this corpus size and carries no dependency (ADR-008).
public enum Retrieval {
    public static let plannedMilestone = "M7"
}

public struct LexicalHit: Sendable, Equatable {
    public let chunkID: Int64
    public let score: Double
    public let snippet: String
    public init(chunkID: Int64, score: Double, snippet: String) {
        self.chunkID = chunkID
        self.score = score
        self.snippet = snippet
    }
}

public struct LexicalRanker: Sendable {
    public init() {}
    public func rank(query: String, chunks: [(Int64, String)]) -> [LexicalHit] {
        let terms = Set(query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init))
        guard !terms.isEmpty else { return [] }
        return chunks.map { id, text in
            let words = Set(text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init))
            let overlap = Double(terms.intersection(words).count)
            let score = overlap / Double(max(terms.count, 1))
            let snippet = text.count > 240 ? String(text.prefix(240)) + "..." : text
            return LexicalHit(chunkID: id, score: score, snippet: snippet)
        }
        .filter { $0.score > 0 }
        .sorted { $0.score > $1.score }
    }
}
