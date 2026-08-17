import Foundation

/// Groups mistakes into recurring patterns (`FR-MIS-04`).
///
/// **Embedding similarity *plus* taxonomy agreement**, and the conjunction is the point.
/// Similarity alone happily merges "misread the question about binary search" with
/// "misunderstood binary search", because they share almost every word — and those are
/// opposite problems with opposite fixes. Requiring the category to match as well costs
/// some recall and buys the thing the patterns are *for*: a pattern you can act on.
///
/// Pure: embeddings arrive as vectors the caller computed. Nothing here calls a model, so
/// clustering is deterministic and testable without one.
public struct PatternClusterer: Sendable {

    /// A mistake reduced to what clustering needs.
    public struct Point: Sendable, Equatable, Identifiable {
        public let id: Int64
        public let category: MistakeCategory
        public let embedding: [Double]
        /// Used to label a new cluster, and to make failures legible in tests.
        public let summary: String

        public init(id: Int64, category: MistakeCategory, embedding: [Double],
                    summary: String) {
            self.id = id; self.category = category
            self.embedding = embedding; self.summary = summary
        }
    }

    public struct Cluster: Sendable, Equatable, Identifiable {
        public var id: Int { members.first?.id.hashValue ?? 0 }
        public var category: MistakeCategory
        public var members: [Point]
        public var centroid: [Double]
        /// Taken from the earliest member: the first time you made this mistake is the most
        /// honest description of it, before later ones blur it.
        public var label: String

        public var occurrences: Int { members.count }
    }

    /// How alike two mistakes must be to share a pattern.
    ///
    /// High on purpose. A pattern that merges two unrelated errors is worse than two patterns
    /// that should have merged: the first tells you something false about yourself, the
    /// second just tells you less than it could.
    public var threshold: Double
    /// Below this many members, it is a mistake, not a pattern.
    public var minimumMembers: Int

    public init(threshold: Double = 0.82, minimumMembers: Int = 2) {
        self.threshold = threshold
        self.minimumMembers = minimumMembers
    }

    /// Single-link agglomerative clustering within each category.
    ///
    /// Deliberately not k-means: the number of patterns is exactly what is unknown, and
    /// asking for k of them guarantees k whether or not they exist.
    public func cluster(_ points: [Point]) -> [Cluster] {
        var clusters: [Cluster] = []

        // Grouped by category first, so the taxonomy agreement is structural rather than a
        // check that can be forgotten.
        for category in MistakeCategory.allCases {
            let inCategory = points.filter { $0.category == category }
            guard !inCategory.isEmpty else { continue }

            var assigned: [[Point]] = []
            for point in inCategory {
                // Joins the first cluster it is close enough to *any* member of. Single-link
                // because these are chains of the same misunderstanding restated, not
                // spheres.
                if let index = assigned.firstIndex(where: { group in
                    group.contains { Self.cosine($0.embedding, point.embedding) >= threshold }
                }) {
                    assigned[index].append(point)
                } else {
                    assigned.append([point])
                }
            }

            for group in assigned where group.count >= minimumMembers {
                let ordered = group.sorted { $0.id < $1.id }
                clusters.append(Cluster(
                    category: category,
                    members: ordered,
                    centroid: Self.centroid(ordered.map(\.embedding)),
                    label: ordered.first?.summary ?? "recurring \(category.rawValue)"))
            }
        }

        // Most frequent first: the pattern you make most often is the one worth reading.
        return clusters.sorted {
            ($0.occurrences, $1.label) > ($1.occurrences, $0.label)
        }
    }

    /// Which existing cluster a new mistake belongs to, if any.
    ///
    /// Used when one mistake arrives rather than re-clustering everything — which would
    /// renumber every pattern the user has been reading about.
    public func assign(_ point: Point, to clusters: [Cluster]) -> Int? {
        clusters.indices
            .filter { clusters[$0].category == point.category }
            .filter { Self.cosine(clusters[$0].centroid, point.embedding) >= threshold }
            .max { Self.cosine(clusters[$0].centroid, point.embedding)
                 < Self.cosine(clusters[$1].centroid, point.embedding) }
    }

    // MARK: - Vector arithmetic

    static func cosine(_ a: [Double], _ b: [Double]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot = 0.0, normA = 0.0, normB = 0.0
        for index in a.indices {
            dot += a[index] * b[index]
            normA += a[index] * a[index]
            normB += b[index] * b[index]
        }
        guard normA > 0, normB > 0 else { return 0 }
        return dot / (normA.squareRoot() * normB.squareRoot())
    }

    static func centroid(_ vectors: [[Double]]) -> [Double] {
        guard let width = vectors.first?.count, width > 0 else { return [] }
        var sum = [Double](repeating: 0, count: width)
        for vector in vectors where vector.count == width {
            for index in 0..<width { sum[index] += vector[index] }
        }
        return sum.map { $0 / Double(vectors.count) }
    }
}
