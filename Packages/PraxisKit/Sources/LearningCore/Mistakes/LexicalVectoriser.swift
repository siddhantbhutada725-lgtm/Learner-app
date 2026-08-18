import Foundation

/// Turns a mistake summary into a vector `PatternClusterer` can compare (ADR-024).
///
/// **Not an embedding, and not pretending to be one.** The decision log records why: the two
/// on-device embedding routes both fail today — `NLEmbedding` separates the same
/// misunderstanding at 0.559 against 0.441 for an unrelated one, far below any usable
/// threshold, and Ollama's endpoint needs a model that is not pulled. What is left is the
/// thing that actually works on the text these summaries are: short, concrete, and written
/// by the same generator, so two instances of one misunderstanding share most of their
/// words.
///
/// Lexical similarity is worse than a good sentence embedding at recognising paraphrase. It
/// is **not** worse at avoiding a *wrong* merge, and the clusterer's taxonomy conjunction
/// catches the failure that would matter most — "misread the question about binary search"
/// and "misunderstood binary search" share almost every word and are opposite problems, and
/// they are kept apart by their categories rather than by the vector being clever.
///
/// Pure and deterministic, like everything else in this module. That matters more here than
/// it looks: clustering runs repeatedly over a growing set, and a vectoriser whose output
/// varied between runs would silently reshuffle a learner's patterns.
public struct LexicalVectoriser: Sendable {

    /// The similarity two summaries need to share a pattern **in this vector space**.
    ///
    /// **Measured, not inherited.** `PatternClusterer` defaults to 0.82, which was chosen for
    /// sentence embeddings; ADR-024 requires re-measuring against whatever distribution
    /// actually arrives, and inheriting it here would have produced zero clusters and no
    /// error. Over realistic summaries, n=6 per arm:
    ///
    /// | pair | min | p50 | max |
    /// |---|---|---|---|
    /// | two phrasings of one misunderstanding | 0.196 | 0.529 | 0.654 |
    /// | different misunderstandings, same category | 0.030 | 0.100 | 0.270 |
    ///
    /// **The two ranges overlap**, so no threshold separates them and the only question is
    /// which way to fail. Sorted, the same-idea scores are 0.196, 0.435, 0.529, 0.534, 0.654
    /// — the 0.196 pair cannot be caught without dropping under the different-idea maximum
    /// of 0.270, so it is correctly given up. That leaves one clear gap in the data, from
    /// **0.270 to 0.435**, and this sits at its midpoint: the furthest point from being
    /// wrong in either direction.
    ///
    /// A first attempt put it at 0.45 by eye, which quietly discarded the genuine 0.435 pair
    /// while looking deliberate. Deriving it from the gap is the difference between a chosen
    /// number and a plausible one.
    ///
    /// **Re-measured against real model output, and it held — but only with `weights`.**
    /// Running the M6 flow produced eight summaries and every one of them opened "treated";
    /// across their 28 pairs, all unrelated, the unweighted similarity ran to a median of
    /// 0.303 with **11 pairs at or above this threshold**. Five of them clustered into one
    /// confident, meaningless pattern.
    ///
    /// With IDF fitted to the corpus, the same 28 pairs run to a median of 0.027 and a
    /// maximum of 0.152 — none above the threshold — while a genuine same-idea pair still
    /// scores 0.865. The separation is far wider than the hand-written calibration suggested,
    /// which is why the number did not move; what moved is that the comparison is now made
    /// against the right distribution.
    ///
    /// **Callers that cluster must pass fitted `weights`.** Without them this threshold is
    /// calibrated against text nobody writes.
    public static let clusteringThreshold = 0.35

    /// Whether a summary carries anything worth clustering.
    ///
    /// **Heuristic summaries do not, by construction.** When no model read the answer, the
    /// summary is a description of *how* it was answered — "Answered in 6s, faster than your
    /// 45s median, marked 5/5 confident" — which says nothing about what was misunderstood.
    /// Measured, two such summaries for entirely unrelated mistakes score **0.785–1.000**
    /// against each other, and a pair differing only in the confidence digit scores exactly
    /// 1.000. Clustering them would collapse every heuristic-categorised mistake into one
    /// confident, fabricated pattern — and on this machine that is most of them.
    ///
    /// So they are excluded. This is not a workaround for a weak vectoriser: there is no
    /// text here describing the mistake, so there is nothing to group. The category already
    /// says everything these summaries contain.
    public static func isClusterable(classifiedBy: String?) -> Bool {
        classifiedBy != "heuristic"
    }

    /// Buckets in the hashed feature space. Larger costs memory per mistake and reduces
    /// collisions; 512 is comfortable for summaries of a dozen words.
    public var dimensions: Int
    /// Length of the character n-grams mixed in alongside whole words, or 0 for none.
    ///
    /// They exist to survive the endings English puts on the same idea — *misread* and
    /// *misreading*, *confuses* and *confused* — without a stemmer, which is a table of
    /// irregular cases that would have to live in this module and be maintained.
    public var characterNGram: Int
    /// Weight on character n-grams relative to whole words. Below 1 on purpose: whole words
    /// carry the meaning, and n-grams are there to stop a suffix breaking a match.
    public var nGramWeight: Double

    public init(dimensions: Int = 512, characterNGram: Int = 4, nGramWeight: Double = 0.5) {
        self.dimensions = dimensions
        self.characterNGram = characterNGram
        self.nGramWeight = nGramWeight
    }

    /// Per-bucket weights that discount whatever every summary happens to share.
    ///
    /// **The prompt makes the model write one sentence shape**, and that shape was quietly
    /// dominating similarity. `classify_mistake` asks for the false belief as *"treated X as
    /// if it were Y"*, and the model complies literally — so five entirely unrelated
    /// mistakes came back sharing `treated`, `if` and `were`, and clustered into one
    /// confident pattern. Found by running the flow against the real model; the threshold
    /// had been calibrated on hand-written summaries whose phrasing varied.
    ///
    /// Inverse document frequency fixes it without hardcoding this prompt's wording: a term
    /// in every summary carries almost no weight, whatever it is. That matters because the
    /// prompt will change and the next template would otherwise reintroduce the same bug.
    public struct Weights: Sendable, Equatable {
        let perBucket: [Double]
        public init(perBucket: [Double]) { self.perBucket = perBucket }
    }

    /// Corpus size at which document frequency is trusted completely.
    ///
    /// **Below it the discount is scaled down, and that is not caution — it is the only
    /// honest reading.** IDF says "this term is everywhere, so it carries no meaning", and
    /// with two summaries in the corpus *every* shared term is everywhere, including the
    /// ones that are the whole reason the two belong together. Full IDF on a corpus of two
    /// crushed exactly the words that make a genuine pair a pair, and two integration tests
    /// caught it.
    public static let corpusForFullDiscount = 8.0

    /// Fits weights to the summaries actually being compared.
    ///
    /// Smoothed — `log((N + 1) / (df + 0.5))` rather than plain `log(N / df)` — and then
    /// interpolated toward 1 by how much corpus there is to learn from. At eight summaries
    /// or more the discount is applied in full; at two it barely moves, because at two there
    /// is nothing to distinguish boilerplate from meaning.
    public func weights(over corpus: [String]) -> Weights {
        guard !corpus.isEmpty else {
            return Weights(perBucket: [Double](repeating: 1, count: dimensions))
        }
        var documentFrequency = [Double](repeating: 0, count: dimensions)
        for text in corpus {
            var seen = Set<Int>()
            for (feature, _) in Self.features(in: text, characterNGram: characterNGram) {
                seen.insert(Self.bucket(feature, dimensions))
            }
            for bucket in seen { documentFrequency[bucket] += 1 }
        }
        let count = Double(corpus.count)
        let strength = min(count / Self.corpusForFullDiscount, 1)
        return Weights(perBucket: documentFrequency.map {
            let idf = max(log((count + 1) / ($0 + 0.5)), 0)
            return max(1 + strength * (idf - 1), 0)
        })
    }

    /// An L2-normalised term-frequency vector, so `PatternClusterer`'s cosine is a plain dot
    /// product and length carries no signal — a long summary and a short one about the same
    /// thing must not be pushed apart for being different lengths.
    public func vector(for text: String, weights: Weights? = nil) -> [Double] {
        var counts = [Double](repeating: 0, count: dimensions)
        for (feature, weight) in Self.features(in: text, characterNGram: characterNGram,
                                                nGramWeight: nGramWeight) {
            counts[Self.bucket(feature, dimensions)] += weight
        }
        if let weights {
            for bucket in counts.indices { counts[bucket] *= weights.perBucket[bucket] }
        }

        let norm = sqrt(counts.reduce(0) { $0 + $1 * $1 })
        guard norm > 0 else { return counts }
        return counts.map { $0 / norm }
    }

    /// Words and their character n-grams, with the weight each contributes.
    static func features(in text: String, characterNGram: Int,
                         nGramWeight: Double = 1) -> [(String, Double)] {
        let words = tokens(in: text)
        var features = words.map { ($0, 1.0) }
        guard characterNGram > 1 else { return features }

        for word in words {
            // Padded so a short word still yields the n-grams that identify it.
            let padded = "^\(word)$"
            guard padded.count >= characterNGram else {
                features.append((padded, nGramWeight)); continue
            }
            let characters = Array(padded)
            for start in 0...(characters.count - characterNGram) {
                features.append((String(characters[start..<(start + characterNGram)]),
                                 nGramWeight))
            }
        }
        return features
    }

    /// Lowercased words, punctuation dropped, stopwords removed.
    ///
    /// The stopword list is deliberately tiny and closed. A large one starts deleting the
    /// words these summaries turn on — *not*, *before*, *after*, *than* are the difference
    /// between "checked the bound before the loop" and "checked the bound after the loop".
    static func tokens(in text: String) -> [String] {
        text.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { $0.count > 1 && !stopwords.contains($0) }
    }

    static let stopwords: Set<String> = [
        "the", "a", "an", "of", "to", "in", "on", "for", "it", "is", "was", "as", "at",
        "by", "that", "this", "with", "and", "or", "you", "your", "they", "their",
    ]

    /// FNV-1a, written out rather than taken from `Hasher`.
    ///
    /// **`String.hashValue` is seeded per process**, so the same summary would land in a
    /// different bucket on every launch — clustering would be irreproducible, patterns would
    /// silently reshuffle between sessions, and nothing would fail loudly enough to notice.
    /// `LearningCore` forbids randomness for exactly this class of bug; this is what that
    /// rule looks like when the randomness is hiding inside the standard library.
    static func bucket(_ token: String, _ dimensions: Int) -> Int {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in token.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01b3
        }
        return Int(hash % UInt64(dimensions))
    }
}
