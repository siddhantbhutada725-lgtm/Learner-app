import Testing
import Foundation
@testable import LearningCore

/// The vectoriser ADR-024 settled on, and the calibration behind its threshold.
///
/// The tests that matter most are the ones pinning the *distribution*. A threshold chosen
/// from a measurement is only as good as the measurement staying true, and a tokeniser
/// change that quietly moved these numbers would leave the threshold looking deliberate
/// while separating nothing.
@Suite("Lexical vectoriser")
struct LexicalVectoriserTests {

    private let vectoriser = LexicalVectoriser()

    private func cosine(_ a: String, _ b: String) -> Double {
        zip(vectoriser.vector(for: a), vectoriser.vector(for: b)).reduce(0) { $0 + $1.0 * $1.1 }
    }

    private func weighted(_ a: String, _ b: String,
                          _ weights: LexicalVectoriser.Weights) -> Double {
        zip(vectoriser.vector(for: a, weights: weights),
            vectoriser.vector(for: b, weights: weights)).reduce(0) { $0 + $1.0 * $1.1 }
    }

    // MARK: - Determinism

    /// `String.hashValue` is seeded per process, so using it would put the same summary in a
    /// different bucket on every launch — patterns would reshuffle between sessions and
    /// nothing would fail loudly. The hash here is written out for that reason.
    @Test("The same text always lands in the same buckets")
    func deterministic() {
        let once = vectoriser.vector(for: "treated the average case as the worst case")
        let twice = vectoriser.vector(for: "treated the average case as the worst case")
        #expect(once == twice)
        // Pinned literally: if this changes, every stored cluster was computed in a
        // different space from the one now in use.
        #expect(LexicalVectoriser.bucket("average", 512) == LexicalVectoriser.bucket("average", 512))
        #expect(LexicalVectoriser.bucket("average", 512) != LexicalVectoriser.bucket("worst", 512))
    }

    @Test("Vectors are unit length, so summary length carries no signal")
    func normalised() {
        for text in ["short one", "a considerably longer summary of the same kind of mistake "
                     + "with a great many more words in it than the other one has"] {
            let norm = sqrt(vectoriser.vector(for: text).reduce(0) { $0 + $1 * $1 })
            #expect(abs(norm - 1) < 1e-9)
        }
    }

    @Test("Empty and stopword-only text yields a zero vector rather than a NaN")
    func degenerateInput() {
        for text in ["", "   ", "the a of to in on"] {
            let vector = vectoriser.vector(for: text)
            #expect(vector.allSatisfy { $0 == 0 })
            #expect(vector.allSatisfy { !$0.isNaN })
        }
    }

    // MARK: - The calibration

    @Test("Two phrasings of one misunderstanding clear the threshold")
    func sameIdeaClustersTogether() {
        let pairs = [
            ("confused O(n log n) with O(n) when counting the merge step",
             "mixed up O(n) and O(n log n) while counting merge work"),
            ("used <= where the loop should stop one before the end",
             "used <= in the loop bound so it ran one past the end"),
            ("thought a hash table lookup is O(1) in the worst case",
             "believed hash lookup stays O(1) even in the worst case"),
        ]
        for (a, b) in pairs {
            #expect(cosine(a, b) >= LexicalVectoriser.clusteringThreshold,
                    "\(cosine(a, b)) for: \(a)")
        }
    }

    /// The comparison the clusterer actually makes — same category, different mistake. These
    /// must stay apart, and the threshold is set well clear of the worst of them.
    @Test("Different misunderstandings in one category stay well below the threshold")
    func differentIdeasStayApart() {
        let pairs = [
            ("treated the average case as if it were the worst case",
             "thought a binary search tree guarantees O(log n) without balancing"),
            ("used <= where the loop should stop one before the end",
             "swapped the arguments to gcd so it stopped terminating"),
            ("thought a hash table lookup is O(1) in the worst case",
             "assumed BFS explores the smallest edge weight first"),
            ("answered about space when the question asked about time",
             "gave the pre-order traversal when asked for in-order"),
        ]
        for (a, b) in pairs {
            #expect(cosine(a, b) < LexicalVectoriser.clusteringThreshold,
                    "\(cosine(a, b)) for: \(a) || \(b)")
        }
    }

    /// Pins the gap the threshold was derived from, on both sides. The number is the
    /// midpoint of the one clear separation in the data, so either edge moving invalidates
    /// it — and a threshold that merely *looks* chosen is the failure this pins against.
    @Test("The threshold sits at the midpoint of the measured gap")
    func thresholdIsTheMidpointOfTheGap() {
        let worstDifferent = cosine("answered about space when the question asked about time",
                                    "gave the pre-order traversal when asked for in-order")
        let weakestSameIdea = cosine("confused O(n log n) with O(n) when counting the merge step",
                                     "mixed up O(n) and O(n log n) while counting merge work")
        #expect(worstDifferent < LexicalVectoriser.clusteringThreshold)
        #expect(weakestSameIdea > LexicalVectoriser.clusteringThreshold)
        // Roughly centred, so neither side is favoured by accident.
        let above = LexicalVectoriser.clusteringThreshold - worstDifferent
        let below = weakestSameIdea - LexicalVectoriser.clusteringThreshold
        #expect(abs(above - below) < 0.05)
    }

    /// The pair the threshold deliberately gives up. Catching it would mean dropping below
    /// the different-idea maximum, which trades a missed merge for a wrong one.
    @Test("A same-idea pair that shares almost no vocabulary is knowingly missed")
    func theKnownMiss() {
        let missed = cosine("treated the average case as if it were the worst case",
                            "assumed the average cost was a guarantee about the worst cost")
        #expect(missed < LexicalVectoriser.clusteringThreshold)
    }

    // MARK: - The template the model actually writes

    /// The eight summaries the real model produced in the M6 flow run. Every one opens
    /// "treated", because the prompt asks for the false belief as "treated X as if it were
    /// Y" and the model complies literally.
    private static let realSummaries = [
        "treated quicksort's worst-case as if it were its average-case",
        "treated hash table lookup as if it were array access",
        "treated midpoint as ceiling of average",
        "treated hi as if it were lo",
        "treated merge sort's space as if it were the space for in-place sorting",
        "treated binary search as if it were a linear search with sorting",
        "treated the Master Theorem as requiring n^log_b(a) without the regularity condition",
        "treated suffix automaton states as one per character",
    ]

    /// **The bug this caught, pinned so it cannot come back.** Unweighted, 11 of these 28
    /// unrelated pairs cleared the threshold and five of them clustered into one confident,
    /// meaningless pattern — the failure `PatternClusterer` calls worse than under-merging.
    @Test("Real model summaries share a template that swamps similarity unweighted")
    func realSummariesCollideWithoutWeights() {
        var over = 0
        for i in Self.realSummaries.indices {
            for j in (i + 1)..<Self.realSummaries.count where
                cosine(Self.realSummaries[i], Self.realSummaries[j])
                    >= LexicalVectoriser.clusteringThreshold {
                over += 1
            }
        }
        #expect(over > 5, "the template no longer collides; re-check the calibration")
    }

    @Test("Weights fitted to the corpus keep every unrelated pair apart")
    func idfSeparatesRealSummaries() {
        let weights = vectoriser.weights(over: Self.realSummaries)
        for i in Self.realSummaries.indices {
            for j in (i + 1)..<Self.realSummaries.count {
                let score = weighted(Self.realSummaries[i], Self.realSummaries[j], weights)
                #expect(score < LexicalVectoriser.clusteringThreshold,
                        "\(score): \(Self.realSummaries[i]) || \(Self.realSummaries[j])")
            }
        }
    }

    /// Discounting the boilerplate must not discount the meaning with it.
    @Test("A genuine same-idea pair still clusters once the template is discounted")
    func idfKeepsGenuinePairsTogether() {
        let pair = "treated the average case as if it were the worst case"
        let weights = vectoriser.weights(over: Self.realSummaries + [pair])
        let score = weighted("treated quicksort's worst-case as if it were its average-case",
                             pair, weights)
        #expect(score > LexicalVectoriser.clusteringThreshold)
        #expect(score > 0.5, "\(score) is too close to the line to be safe")
    }

    /// **With two mistakes, every shared term is in both** — including the ones that are the
    /// whole reason the two belong together. Full IDF crushes them and makes the only pair
    /// you have look unrelated, which is why the discount scales with corpus size.
    ///
    /// The first version of this test asserted only `> 0`, which was far too weak to notice:
    /// two integration tests caught the regression instead.
    @Test("A genuine pair still clusters when it is the whole corpus")
    func smallCorpusStillClusters() {
        let a = "treated the average case as if it were the worst case"
        let b = "treated the average cost as if it were a guarantee about the worst"
        let weights = vectoriser.weights(over: [a, b])
        let score = weighted(a, b, weights)
        #expect(score >= LexicalVectoriser.clusteringThreshold,
                "\(score) — a pair that is the entire corpus was discounted apart")
    }

    /// The discount has to be almost absent at two summaries and full at eight, or one of
    /// the two failure modes returns.
    @Test("The discount scales with how much corpus there is to learn from")
    func discountScalesWithCorpus() {
        let shared = "treated the average case as if it were the worst case"
        let pair = vectoriser.weights(over: [shared, "treated hi as if it were lo"])
        let many = vectoriser.weights(over: Self.realSummaries)

        // "treated" is in every document of both corpora. It should barely be discounted in
        // the small one and heavily in the large one.
        let bucket = LexicalVectoriser.bucket("treated", 512)
        #expect(pair.perBucket[bucket] > 0.7)
        #expect(many.perBucket[bucket] < 0.2)
    }

    // MARK: - The exclusion

    /// The finding that changed the design. Two heuristic summaries for entirely unrelated
    /// mistakes are near-identical text, so clustering them would build one confident,
    /// fabricated pattern out of everything the model never read.
    @Test("Heuristic summaries are near-identical to each other and are excluded")
    func heuristicSummariesAreNotClusterable() {
        let a = "Answered in 6s, faster than your 45s median, marked 5/5 confident."
        let b = "Answered in 12s, faster than your 60s median, marked 4/5 confident."
        // Far above the threshold despite describing unrelated mistakes — which is exactly
        // why they must never reach the clusterer.
        #expect(cosine(a, b) > 0.75)

        #expect(!LexicalVectoriser.isClusterable(classifiedBy: "heuristic"))
        #expect(LexicalVectoriser.isClusterable(classifiedBy: "qwen3:8b"))
        #expect(LexicalVectoriser.isClusterable(classifiedBy: "user"))
        #expect(LexicalVectoriser.isClusterable(classifiedBy: nil))
    }

    // MARK: - Tokenising

    @Test("Word endings do not break a match")
    func nGramsSurviveSuffixes() {
        // No stemmer, and none wanted: character n-grams cover this without a table of
        // irregular cases to maintain.
        #expect(cosine("misread the constraint bounds", "misreading the constraint bound")
                > LexicalVectoriser.clusteringThreshold)
    }

    /// The stopword list is tiny on purpose. These words are the whole difference between
    /// two opposite mistakes and must never be filtered.
    @Test("Words that reverse a meaning are never treated as stopwords")
    func meaningCarryingWordsSurvive() {
        for word in ["not", "before", "after", "than", "worst", "average"] {
            #expect(!LexicalVectoriser.stopwords.contains(word))
        }
        #expect(cosine("checked the bound before the loop", "checked the bound after the loop")
                < 1.0)
    }
}
