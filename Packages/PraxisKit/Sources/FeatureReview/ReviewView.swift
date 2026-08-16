import SwiftUI
import LearningCore
import DesignSystem

/// S07 — Review (`docs/05 § S07`).
///
/// Space reveals, 1–4 rate. The keyboard path is the whole interaction: a review session is
/// forty repetitions of the same two beats, and anything that makes the user reach for the
/// mouse turns a four-minute habit into a chore they stop doing.
public struct ReviewView: View {
    private let model: ReviewScreenModel
    private let onReveal: () -> Void
    private let onRate: (FSRS.Rating) -> Void
    private let onExit: () -> Void

    public init(model: ReviewScreenModel,
                onReveal: @escaping () -> Void,
                onRate: @escaping (FSRS.Rating) -> Void,
                onExit: @escaping () -> Void) {
        self.model = model
        self.onReveal = onReveal
        self.onRate = onRate
        self.onExit = onExit
    }

    public var body: some View {
        VStack(spacing: 0) {
            rail
            Divider()
            content
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Token.Color_.background)
    }

    // MARK: - Rail

    private var rail: some View {
        HStack(spacing: Token.Space.md) {
            Button(action: onExit) { Image(systemName: "xmark") }
                .buttonStyle(.plain)
                .accessibilityLabel("Close review")

            Text("Review").font(Font.headline)

            ProgressView(value: model.progress.fraction)
                .frame(maxWidth: 220)
            Text(model.progress.label)
                .font(Font.caption.monospacedDigit())
                .foregroundStyle(Token.Color_.secondaryLabel)

            Spacer()

            Label(model.progress.elapsedLabel, systemImage: "clock")
                .font(Font.caption.monospacedDigit())
                .foregroundStyle(Token.Color_.secondaryLabel)
        }
        .padding(.horizontal, Token.Space.lg)
        .padding(.vertical, Token.Space.sm)
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch model.stage {
        case .loading:
            ProgressView().frame(maxHeight: .infinity)

        case .asking(let card):
            VStack(spacing: Token.Space.xl) {
                backlogNotice
                Spacer()
                Text(card.front)
                    .font(Token.Type_.title)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)

                Button("Show answer  ␣", action: onReveal)
                    .keyboardShortcut(.space, modifiers: [])
                    .controlSize(.large)
                Spacer()
                footer(card)
            }
            .padding(Token.Space.xl)

        case .rating(let card):
            VStack(spacing: Token.Space.xl) {
                backlogNotice
                Spacer()
                Text(card.front)
                    .font(Font.headline)
                    .foregroundStyle(Token.Color_.secondaryLabel)
                    .multilineTextAlignment(.center)
                Divider().frame(maxWidth: 360)
                Text(card.back)
                    .font(Token.Type_.title)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                Spacer()

                // The intervals are on the buttons because seeing the consequence before
                // choosing is what makes honest self-rating possible.
                HStack(spacing: Token.Space.md) {
                    ForEach(card.ratings) { choice in
                        Button {
                            onRate(choice.rating)
                        } label: {
                            VStack(spacing: 2) {
                                Text(choice.label).font(Font.body)
                                Text(choice.interval)
                                    .font(Font.caption.monospacedDigit())
                                    .foregroundStyle(Token.Color_.secondaryLabel)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .controlSize(.large)
                        .keyboardShortcut(
                            KeyEquivalent(Character("\(choice.shortcut)")), modifiers: [])
                        .accessibilityLabel("\(choice.label), next in \(choice.interval)")
                    }
                }
                footer(card)
            }
            .padding(Token.Space.xl)

        case .done(let summary):
            VStack(spacing: Token.Space.md) {
                Text(summary.headline).font(Token.Type_.title)
                Text(summary.nextAction)
                    .font(Font.body)
                    .foregroundStyle(Token.Color_.secondaryLabel)
                    .multilineTextAlignment(.center)
                Button("Done", action: onExit)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(Token.Space.xl)

        case .allCaught(let nextDue):
            VStack(spacing: Token.Space.md) {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 40))
                    .foregroundStyle(Token.Color_.secondaryLabel)
                Text("Nothing due right now.").font(Token.Type_.title)
                if let nextDue {
                    Text("Next card is due \(nextDue).")
                        .font(Font.body)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                }
            }
            .padding(Token.Space.xl)
        }
    }

    /// The sentence that decides whether someone comes back tomorrow.
    @ViewBuilder
    private var backlogNotice: some View {
        if let backlog = model.backlog {
            Text(backlog.message)
                .font(Font.caption)
                .foregroundStyle(Token.Color_.secondaryLabel)
                .multilineTextAlignment(.center)
                .padding(Token.Space.sm)
                .frame(maxWidth: .infinity)
                .background(Token.Color_.controlBackground, in: .rect(cornerRadius: 8))
        }
    }

    private func footer(_ card: ReviewScreenModel.Card) -> some View {
        HStack(spacing: Token.Space.md) {
            Text(card.breadcrumb)
            Spacer()
            Text(card.seenLabel)
            if let last = card.lastSeenLabel { Text(last) }
        }
        .font(Font.caption)
        .foregroundStyle(Token.Color_.secondaryLabel)
    }
}
