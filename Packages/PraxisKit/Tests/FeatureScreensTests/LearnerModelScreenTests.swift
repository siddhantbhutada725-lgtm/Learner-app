import Testing
import Foundation
import LearningCore
@testable import FeatureLearnerModel

/// S11's model. `docs/05` calls this screen the trust contract of the app, so every test
/// here is a form of the same question: **does the screen claim more than is true?**
@Suite("Learner model screen")
struct LearnerModelScreenTests {

    private func trait(_ id: Int64, confidence: Double, n: Int = 20,
                       source: LearnerTrait.Source = .observed,
                       pinned: Bool = false, was: Double? = nil,
                       use: LearnerTrait.Use = .none) -> LearnerModelScreenModel.Trait {
        .init(id: id, name: "Prefers analogies", value: "yes", confidence: confidence,
              confidenceBeforeDecay: was, evidenceCount: n, source: source,
              isPinned: pinned, latestEvidence: "asked for one three times",
              updatedLabel: "3 Jun", use: use)
    }

    /// The contract is "nothing about you exists in a prompt that isn't visible here". It
    /// must not be read backwards as "everything here shapes how I teach" — which is what
    /// the wireframe's banner says, and which is true of only some rows.
    @Test("The banner promises what is true of every row, not of some")
    func promiseMatchesWhatTheRowsDo() {
        let acting = LearnerModelScreenModel(
            inUse: [trait(1, confidence: 0.8, use: .prompt)])
        #expect(acting.promiseLabel.contains("what it changes is written beside it"))

        // Nothing here acts, so the banner promises only what it can deliver.
        let inert = LearnerModelScreenModel(inUse: [trait(1, confidence: 0.8, use: .none)])
        #expect(inert.promiseLabel == "Everything here is editable and deletable.")
    }

    /// Each row says what it does, because the answer differs per belief — a single banner
    /// would be true of some rows and false of others.
    @Test("A belief says where it acts, and one that acts nowhere says nothing")
    func useLabels() {
        #expect(trait(1, confidence: 0.8, use: .prompt).useLabel
                == "shapes how questions are written")
        #expect(trait(2, confidence: 0.8, use: .schedule).useLabel
                == "shapes what Today offers you")
        #expect(trait(3, confidence: 0.8, use: .none).useLabel == nil)
    }

    @Test("A belief held on very little evidence is marked as such")
    func thinEvidenceIsFlagged() {
        #expect(trait(1, confidence: 0.4, n: 3).isThinlyEvidenced)
        #expect(!trait(2, confidence: 0.4, n: 40).isThinlyEvidenced)
    }

    /// Something the learner told you is not thin evidence however few times they said it —
    /// they are the authority on themselves.
    @Test("A belief the learner stated is never called thinly evidenced")
    func userStatedIsNeverThin() {
        #expect(!trait(1, confidence: 0.9, n: 1, source: .userStated).isThinlyEvidenced)
        #expect(!trait(2, confidence: 0.9, n: 1, source: .userEdited).isThinlyEvidenced)
    }

    @Test("A faded belief shows what it was, so the drop is visible rather than silent")
    func fadedShowsPriorValue() {
        let faded = trait(1, confidence: 0.31, was: 0.58)
        #expect(faded.hasFaded)
        #expect(faded.confidenceBeforeDecay == 0.58)
        #expect(!trait(2, confidence: 0.58).hasFaded)
    }

    @Test("The header counts beliefs and says what it is counting")
    func summaryCounts() {
        let model = LearnerModelScreenModel(
            inUse: [trait(1, confidence: 0.8, pinned: true), trait(2, confidence: 0.7)],
            belowThreshold: [trait(3, confidence: 0.3)],
            fading: [trait(4, confidence: 0.2)])
        #expect(model.all.count == 4)
        #expect(model.pinnedCount == 1)
        #expect(model.summaryLabel == "4 beliefs · 1 pinned")
    }

    @Test("One belief reads as one, and no pins are not mentioned")
    func summaryGrammar() {
        #expect(LearnerModelScreenModel(inUse: [trait(1, confidence: 0.8)]).summaryLabel
                == "1 belief")
    }

    @Test("The threshold is stated in words rather than left as a bare number")
    func thresholdIsExplained() {
        #expect(LearnerModelScreenModel().thresholdLabel == "confidence 0.50 or higher")
        #expect(LearnerModelScreenModel().injectionThreshold
                == LearnerModelPolicy().injectionThreshold)
    }

    /// An app that has concluded nothing about you is in a good state, and the screen has to
    /// be able to tell that apart from a broken one.
    @Test("Nothing concluded is empty, and one belief is not")
    func emptiness() {
        #expect(LearnerModelScreenModel().isEmpty)
        #expect(!LearnerModelScreenModel(fading: [trait(1, confidence: 0.1)]).isEmpty)
    }
}
