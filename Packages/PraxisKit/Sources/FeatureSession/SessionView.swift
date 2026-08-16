import SwiftUI
import LearningCore
import DesignSystem

/// S02 — the session. A full-window takeover with the chrome reduced to a progress rail and
/// an exit affordance (`docs/05 § S02`).
public struct SessionView: View {
    private let model: SessionScreenModel
    private let onAnswer: (Int?, String?) -> Void        // option index, or free text
    private let onRunCode: (String) -> Void
    private let onSubmitCode: (String) -> Void
    private let onAdvance: () -> Void
    private let onHint: () -> Void
    private let onAdapt: (SessionScreenModel.Learn.Adaptation) -> Void
    private let onDispute: () -> Void
    /// `docs/08 § 7`: the learner's verdict on whether the *item* is sound, as opposed to
    /// `onDispute`, which contests the grade of one answer.
    private let onVerify: (Bool) -> Void
    /// Card id, and whether to keep it. `FR-SRS-06`.
    private let onApproveCard: (Int64, Bool) -> Void
    private let onExit: () -> Void

    @State private var selectedOption: Int?
    @State private var freeText = ""

    public init(model: SessionScreenModel,
                onAnswer: @escaping (Int?, String?) -> Void,
                onRunCode: @escaping (String) -> Void = { _ in },
                onSubmitCode: @escaping (String) -> Void = { _ in },
                onAdvance: @escaping () -> Void,
                onHint: @escaping () -> Void,
                onAdapt: @escaping (SessionScreenModel.Learn.Adaptation) -> Void,
                onDispute: @escaping () -> Void,
                onVerify: @escaping (Bool) -> Void = { _ in },
                onApproveCard: @escaping (Int64, Bool) -> Void = { _, _ in },
                onExit: @escaping () -> Void) {
        self.model = model
        self.onAnswer = onAnswer
        self.onRunCode = onRunCode
        self.onSubmitCode = onSubmitCode
        self.onAdvance = onAdvance
        self.onHint = onHint
        self.onAdapt = onAdapt
        self.onDispute = onDispute
        self.onVerify = onVerify
        self.onApproveCard = onApproveCard
        self.onExit = onExit
    }

    public var body: some View {
        VStack(spacing: 0) {
            rail
            Divider()
            ScrollView {
                content
                    .padding(Token.Space.xl)
                    .frame(maxWidth: 760, alignment: .leading)
                    .frame(maxWidth: .infinity)
            }
        }
        .background(Token.Color_.background)
    }

    // MARK: - Rail

    private var rail: some View {
        HStack(spacing: Token.Space.md) {
            Button(model.exitLabel, systemImage: "xmark", action: onExit)
                .buttonStyle(.plain)
                .labelStyle(.iconOnly)
                .help(model.exitLabel)

            Text(model.skillName).font(.callout.weight(.medium))

            ProgressView(value: model.progress.fraction)
                .frame(maxWidth: 240)

            Text(model.progress.label)
                .font(.caption).monospacedDigit()
                .foregroundStyle(Token.Color_.secondaryLabel)

            Spacer()

            Label(model.progress.elapsedLabel, systemImage: "timer")
                .font(.caption).monospacedDigit()
                .foregroundStyle(model.progress.isOverrunning
                                 ? Token.Color_.label : Token.Color_.secondaryLabel)
                .help(model.progress.isOverrunning
                      ? "Past the time you planned — stop whenever you like"
                      : "Time in this session")
        }
        .padding(.horizontal, Token.Space.lg)
        .padding(.vertical, Token.Space.sm)
    }

    @ViewBuilder
    private var content: some View {
        switch model.stage {
        case .preparing(let note):
            VStack(spacing: Token.Space.md) {
                ProgressView()
                Text(note.isEmpty ? "Putting the session together…" : note)
                    .foregroundStyle(Token.Color_.secondaryLabel)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 300)

        case .learn(let learn):
            learnSegment(learn)

        case .question(let question):
            questionSegment(question)

        case .code(let code):
            CodeSegmentView(model: code, onRun: onRunCode, onSubmit: onSubmitCode,
                            onHint: onHint)

        case .feedback(let feedback):
            feedbackSegment(feedback)

        case .recap(let recap):
            recapSegment(recap)

        case .unavailable(let reason):
            ContentUnavailableView("Can't continue", systemImage: "tray",
                                   description: Text(reason))
        }
    }

    // MARK: - S02a

    private func learnSegment(_ learn: SessionScreenModel.Learn) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.lg) {
            Text(learn.conceptName).font(Token.Type_.title)

            Text(learn.body)
                .font(Token.Type_.reading)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            // Always visible, never AI-initiated: detecting confusion is unreliable, and
            // making the fix free is not.
            VStack(alignment: .leading, spacing: Token.Space.sm) {
                Text("Confusing?").font(Token.Type_.sectionHeader)
                HStack {
                    ForEach(learn.adaptations, id: \.self) { adaptation in
                        Button(adaptation.rawValue) { onAdapt(adaptation) }
                    }
                }
            }
            .padding(Token.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Token.Color_.controlBackground,
                        in: .rect(cornerRadius: Token.Radius.card))

            HStack {
                Spacer()
                Button("I've got it →", action: onAdvance)
                    .keyboardShortcut(.return, modifiers: [])
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    // MARK: - S02b

    private func questionSegment(_ question: SessionScreenModel.Question) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.lg) {
            HStack {
                Text(question.conceptName)
                    .font(.caption)
                    .foregroundStyle(Token.Color_.secondaryLabel)
                Spacer()
                if let badge = question.verificationBadge {
                    Label(badge, systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                }
            }

            Text(question.prompt)
                .font(.title3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            if question.isFreeText {
                TextEditor(text: $freeText)
                    .font(Token.Type_.reading)
                    .frame(minHeight: 160)
                    .overlay(RoundedRectangle(cornerRadius: Token.Radius.control)
                        .stroke(Token.Color_.separator))
            } else {
                VStack(alignment: .leading, spacing: Token.Space.sm) {
                    ForEach(question.options) { option in
                        choice(option.body, isSelected: selectedOption == option.id) {
                            selectedOption = option.id
                        }
                    }
                }
            }

            HStack(spacing: Token.Space.md) {
                if question.canTakeHint {
                    Button("Hint", systemImage: "lightbulb", action: onHint)
                        .help(question.nextHintCost)
                }
                if question.hintsUsed > 0 {
                    Text("\(question.hintsUsed) hint\(question.hintsUsed == 1 ? "" : "s") used")
                        .font(.caption)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                }
                Spacer()
                Button("Submit") {
                    onAnswer(selectedOption, question.isFreeText ? freeText : nil)
                    selectedOption = nil
                    freeText = ""
                }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(question.isFreeText
                          ? freeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          : selectedOption == nil)
            }
        }
        .id(question.itemID)
    }

    private func choice(_ text: String, isSelected: Bool,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Token.Space.sm) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                Text(text)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(Token.Space.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? Token.Color_.selection : .clear,
                        in: .rect(cornerRadius: Token.Radius.control))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Feedback

    private func feedbackSegment(_ feedback: SessionScreenModel.Feedback) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.lg) {
            if feedback.isAwaitingGrade {
                HStack(spacing: Token.Space.sm) {
                    ProgressView().controlSize(.small)
                    Text("Grading…").foregroundStyle(Token.Color_.secondaryLabel)
                }
            } else {
                Label(feedback.isCorrect ? "Correct" : "Not quite",
                      systemImage: feedback.isCorrect ? "checkmark.circle.fill" : "xmark.circle")
                    .font(.title3.weight(.semibold))
            }

            if let answer = feedback.correctAnswer, !feedback.isCorrect {
                VStack(alignment: .leading, spacing: Token.Space.xs) {
                    Text("The answer").font(Token.Type_.sectionHeader)
                    Text(answer).fixedSize(horizontal: false, vertical: true)
                }
            }

            // Why the option they picked was tempting — the teaching part of an MCQ.
            if let rationale = feedback.chosenRationale {
                Label(rationale, systemImage: "arrow.turn.down.right")
                    .font(.callout)
                    .padding(Token.Space.sm)
                    .background(Token.Color_.warningBackground,
                                in: .rect(cornerRadius: Token.Radius.control))
            }

            if !feedback.rubric.isEmpty {
                VStack(alignment: .leading, spacing: Token.Space.xs) {
                    Text("Against the rubric").font(Token.Type_.sectionHeader)
                    ForEach(feedback.rubric) { line in
                        HStack(alignment: .firstTextBaseline, spacing: Token.Space.sm) {
                            Image(systemName: line.met ? "checkmark" : "xmark")
                                .foregroundStyle(Token.Color_.secondaryLabel)
                            VStack(alignment: .leading) {
                                Text(line.name)
                                if let note = line.note {
                                    Text(note).font(.caption)
                                        .foregroundStyle(Token.Color_.secondaryLabel)
                                }
                            }
                        }
                    }
                }
            }

            if let explanation = feedback.explanation {
                Text(explanation)
                    .font(Token.Type_.reading)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // The only route to a mastery-eligible item without a cloud model
            // (`docs/08 § 7`). Placed after the explanation on purpose: the judgement is
            // only worth anything once they have seen what the item claims is correct.
            if let verification = feedback.verification {
                HStack(spacing: Token.Space.md) {
                    Text(verification.question)
                        .font(.caption)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                    Button(verification.confirmLabel) { onVerify(true) }
                        .controlSize(.small)
                    Button(verification.rejectLabel) { onVerify(false) }
                        .controlSize(.small)
                    Spacer()
                }
                .padding(Token.Space.sm)
                .background(Token.Color_.controlBackground,
                            in: .rect(cornerRadius: Token.Radius.control))
            }

            HStack(spacing: Token.Space.md) {
                if feedback.canDispute {
                    // One action, always available (FR-ITM-08).
                    Button("Dispute this grade", action: onDispute)
                        .buttonStyle(.link)
                }
                if let model = feedback.modelID {
                    Text("graded by \(model)")
                        .font(.caption2)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                }
                Spacer()
                Button("Next →", action: onAdvance)
                    .keyboardShortcut(.return, modifiers: [])
                    .buttonStyle(.borderedProminent)
                    .disabled(feedback.isAwaitingGrade)
            }
        }
    }

    // MARK: - S02d

    private func recapSegment(_ recap: SessionScreenModel.Recap) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.xl) {
            VStack(alignment: .leading, spacing: Token.Space.xs) {
                Text("Session complete").font(Token.Type_.title)
                Text("\(recap.focusedMinutes) min focused · \(model.skillName)")
                    .foregroundStyle(Token.Color_.secondaryLabel)
            }

            HStack(spacing: Token.Space.xl) {
                stat("\(recap.itemsAttempted)", "items")
                stat("\(recap.itemsCorrect) (\(Int(recap.accuracy * 100))%)", recap.bandLabel)
                stat(String(format: "%+.0f", recap.thetaDelta), "θ change")
            }

            if !recap.moved.isEmpty {
                VStack(alignment: .leading, spacing: Token.Space.sm) {
                    Text("What moved").font(Token.Type_.sectionHeader)
                    ForEach(recap.moved) { delta in
                        HStack(spacing: Token.Space.md) {
                            Text(delta.name).frame(width: 180, alignment: .leading)
                            ProgressView(value: delta.after / 100)
                                .frame(width: 120)
                            Text("\(Int(delta.before)) → \(Int(delta.after))")
                                .font(.caption).monospacedDigit()
                                .foregroundStyle(Token.Color_.secondaryLabel)
                            if delta.isStillWeak {
                                Text("← still weak")
                                    .font(.caption)
                                    .foregroundStyle(Token.Color_.secondaryLabel)
                            }
                        }
                    }
                }
            }

            // `FR-SRS-06`. The approval queue is here rather than on its own screen: this
            // is the one moment the material is fresh enough to judge a card in a second,
            // and a card never approved never enters the schedule.
            if recap.isGeneratingCards || !recap.cards.isEmpty {
                VStack(alignment: .leading, spacing: Token.Space.sm) {
                    HStack(spacing: Token.Space.sm) {
                        Text("Cards from this session").font(Token.Type_.sectionHeader)
                        if recap.isGeneratingCards {
                            ProgressView().controlSize(.small)
                            Text("writing them now…")
                                .font(.caption)
                                .foregroundStyle(Token.Color_.secondaryLabel)
                        }
                    }
                    if !recap.cards.isEmpty {
                        Text("Keep the ones worth remembering. Nothing is scheduled until "
                             + "you say so.")
                            .font(.caption)
                            .foregroundStyle(Token.Color_.secondaryLabel)
                    }
                    ForEach(recap.cards) { card in
                        HStack(alignment: .top, spacing: Token.Space.md) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(card.front).fixedSize(horizontal: false, vertical: true)
                                Text(card.back)
                                    .font(.caption)
                                    .foregroundStyle(Token.Color_.secondaryLabel)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            Button("Keep") { onApproveCard(card.id, true) }
                                .controlSize(.small)
                            Button("Discard") { onApproveCard(card.id, false) }
                                .controlSize(.small)
                        }
                        .padding(.vertical, Token.Space.xs)
                        Divider()
                    }
                }
                .padding(Token.Space.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Token.Color_.controlBackground,
                            in: .rect(cornerRadius: Token.Radius.card))
            }

            // Exactly one. A recap listing eight failures is a recap nobody reads.
            if let mistake = recap.mistakeWorthRemembering {
                VStack(alignment: .leading, spacing: Token.Space.xs) {
                    Text("One mistake worth remembering").font(Token.Type_.sectionHeader)
                    Text(mistake).fixedSize(horizontal: false, vertical: true)
                }
                .padding(Token.Space.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Token.Color_.controlBackground,
                            in: .rect(cornerRadius: Token.Radius.card))
            }

            VStack(alignment: .leading, spacing: Token.Space.xs) {
                Text("Next").font(Token.Type_.sectionHeader)
                Text(recap.nextAction)
            }

            HStack {
                Spacer()
                Button("Done", action: onExit)
                    .keyboardShortcut(.return, modifiers: [])
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.title3.weight(.semibold)).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(Token.Color_.secondaryLabel)
        }
    }
}
