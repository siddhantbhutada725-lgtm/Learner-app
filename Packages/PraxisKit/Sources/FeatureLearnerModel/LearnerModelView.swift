import SwiftUI
import LearningCore
import DesignSystem

/// S11 — Learner Model (`docs/05 § S11`).
///
/// The screen where the app shows everything it believes about the person using it. The
/// spec calls it the trust contract of the app, which sets the bar for every decision here:
/// nothing may be shown more confidently than it is held, every belief carries its evidence
/// (`FR-LMD-02`), and every belief can be pinned, edited or deleted from this screen.
public struct LearnerModelView: View {
    private let model: LearnerModelScreenModel?
    private let onPin: (Int64, Bool) -> Void
    private let onForget: (Int64) -> Void
    private let onShowEvidence: (Int64) -> Void

    public init(model: LearnerModelScreenModel? = nil,
                onPin: @escaping (Int64, Bool) -> Void = { _, _ in },
                onForget: @escaping (Int64) -> Void = { _ in },
                onShowEvidence: @escaping (Int64) -> Void = { _ in }) {
        self.model = model
        self.onPin = onPin
        self.onForget = onForget
        self.onShowEvidence = onShowEvidence
    }

    public var body: some View {
        Group {
            if let model {
                if model.isEmpty { empty(model) } else { loaded(model) }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Token.Color_.background)
        .navigationTitle("What I've learned about you")
    }

    /// An empty trust contract is a good state, not a broken one — the app has not decided
    /// anything about you yet. It should read that way rather than as a missing feature.
    private func empty(_ model: LearnerModelScreenModel) -> some View {
        VStack(spacing: Token.Space.sm) {
            Text("I haven't concluded anything about you yet")
                .font(Token.Type_.title)
            Text("Beliefs appear here as they are earned, each with the evidence behind it. "
                 + "You can correct or delete any of them.")
                .font(.callout).foregroundStyle(Token.Color_.secondaryLabel)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func loaded(_ model: LearnerModelScreenModel) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Token.Space.xl) {
                VStack(alignment: .leading, spacing: Token.Space.sm) {
                    Text(model.summaryLabel).font(.callout)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                    Label(model.promiseLabel, systemImage: "hand.raised")
                        .font(.callout)
                        .padding(Token.Space.sm)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Token.Color_.controlBackground,
                                    in: .rect(cornerRadius: Token.Radius.control))
                }

                if let notice = model.injectionUnavailable {
                    // The contract says nothing about you reaches a prompt without appearing
                    // here. It must not be read backwards as a promise that everything here
                    // reaches one.
                    Label(notice, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .padding(Token.Space.sm)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Token.Color_.warningBackground,
                                    in: .rect(cornerRadius: Token.Radius.control))
                }

                section("STRONG ENOUGH TO ACT ON — \(model.thresholdLabel)", model.inUse,
                        emptyNote: "Nothing is confident enough to act on yet.")
                section("HELD, BUT NOT ACTED ON", model.belowThreshold, emptyNote: nil)
                section("FADING — NO RECENT EVIDENCE", model.fading, emptyNote: nil)
            }
            .padding(Token.Space.xl)
        }
    }

    @ViewBuilder
    private func section(_ title: String, _ traits: [LearnerModelScreenModel.Trait],
                         emptyNote: String?) -> some View {
        if !traits.isEmpty || emptyNote != nil {
            VStack(alignment: .leading, spacing: Token.Space.md) {
                Text(title).font(Token.Type_.sectionHeader)
                    .foregroundStyle(Token.Color_.secondaryLabel)

                if traits.isEmpty, let emptyNote {
                    Text(emptyNote).font(.callout)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                } else {
                    ForEach(traits) { trait in row(trait) }
                }
            }
        }
    }

    private func row(_ trait: LearnerModelScreenModel.Trait) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Token.Space.sm) {
                Text(trait.name).font(.body.weight(.medium))
                Text(trait.value).font(.callout)
                    .foregroundStyle(Token.Color_.secondaryLabel)
                if trait.isPinned {
                    Image(systemName: "pin.fill").font(.caption)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                }
                Spacer()
                confidence(trait)
            }

            // `FR-LMD-02`: no unsourced beliefs, so the reason is part of the row rather
            // than hidden behind a disclosure the learner has to think to open.
            if let evidence = trait.latestEvidence {
                Text(evidence).font(.caption)
                    .foregroundStyle(Token.Color_.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: Token.Space.md) {
                Text("n=\(trait.evidenceCount)").font(.caption).monospacedDigit()
                    .foregroundStyle(Token.Color_.secondaryLabel)
                Text(trait.source.isFromUser ? "you told me" : trait.source.rawValue)
                    .font(.caption).foregroundStyle(Token.Color_.secondaryLabel)
                if let scope = trait.scopeLabel {
                    Text(scope).font(.caption)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                }
                // What this belief actually does, per row. A belief that acts nowhere says
                // nothing here rather than borrowing the credibility of one that does.
                if let use = trait.useLabel {
                    Text(use).font(.caption)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                }
                if trait.isThinlyEvidenced {
                    Label("thin evidence", systemImage: "info.circle").font(.caption)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                }
                if let before = trait.confidenceBeforeDecay {
                    Text("was \(String(format: "%.2f", before)) · \(trait.updatedLabel)")
                        .font(.caption).foregroundStyle(Token.Color_.secondaryLabel)
                }
                Spacer()
                Button("Evidence") { onShowEvidence(trait.id) }.buttonStyle(.link)
                Button(trait.isPinned ? "Unpin" : "Pin") { onPin(trait.id, !trait.isPinned) }
                    .buttonStyle(.link)
                Button("Delete") { onForget(trait.id) }.buttonStyle(.link)
            }
            Divider()
        }
    }

    /// The bar carries the number too — a length alone is not readable and colour is never
    /// the sole carrier of information (`NFR-USA-06`).
    private func confidence(_ trait: LearnerModelScreenModel.Trait) -> some View {
        HStack(spacing: Token.Space.sm) {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Token.Color_.secondaryLabel.opacity(0.18))
                    .frame(width: 90, height: 8)
                RoundedRectangle(cornerRadius: 2)
                    .fill(Token.Color_.mastery(trait.confidence * 100))
                    .frame(width: max(2, 90 * trait.confidence), height: 8)
            }
            Text(String(format: "%.2f", trait.confidence))
                .font(.callout).monospacedDigit()
                .frame(width: 40, alignment: .trailing)
        }
    }
}
