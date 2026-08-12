import SwiftUI
import LearningCore
import DesignSystem

/// S05 — the adaptive placement (`docs/05 § S05`).
///
/// Every number and every string on this screen comes from `DiagnosticScreenModel`; nothing
/// is computed in `body`.
public struct DiagnosticView: View {
    private let model: DiagnosticScreenModel
    private let onAnswer: (Int?, Int?) -> Void      // option index (nil = don't know), confidence
    private let onSkip: () -> Void
    private let onAccept: () -> Void
    private let onOverride: (Int64) -> Void

    @State private var selectedOption: Int?
    @State private var confidence: Int?

    public init(model: DiagnosticScreenModel,
                onAnswer: @escaping (Int?, Int?) -> Void,
                onSkip: @escaping () -> Void,
                onAccept: @escaping () -> Void,
                onOverride: @escaping (Int64) -> Void) {
        self.model = model
        self.onAnswer = onAnswer
        self.onSkip = onSkip
        self.onAccept = onAccept
        self.onOverride = onOverride
    }

    public var body: some View {
        switch model.phase {
        case .preparing:
            preparing
        case .asking(let question):
            asking(question)
        case .finished(let outcome):
            result(outcome)
        case .unavailable(let reason):
            ContentUnavailableView("Can't place you yet", systemImage: "questionmark.circle",
                                   description: Text(reason))
        }
    }

    private var preparing: some View {
        VStack(spacing: Token.Space.md) {
            ProgressView()
            Text("Putting together a few questions for \(model.skillName)…")
                .foregroundStyle(Token.Color_.secondaryLabel)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Asking

    private func asking(_ question: DiagnosticScreenModel.Question) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.lg) {
            header(question)
            Divider()

            Text(question.prompt)
                .font(.title3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: Token.Space.sm) {
                ForEach(question.options) { option in
                    choice(option.text, isSelected: selectedOption == option.id) {
                        selectedOption = option.id
                    }
                }
                // Always present, never penalised. It separates absent knowledge from
                // mistaken knowledge, which is the entire point of a diagnostic.
                choice(model.dontKnowLabel, isSelected: selectedOption == -1,
                       isMuted: true) { selectedOption = -1 }
            }

            Divider()
            footer(question)

            Label(model.helpText, systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(Token.Color_.secondaryLabel)
        }
        .padding(Token.Space.xl)
        .frame(maxWidth: 720, maxHeight: .infinity, alignment: .top)
    }

    private func header(_ question: DiagnosticScreenModel.Question) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.sm) {
            HStack {
                Text("Placing you in: \(model.skillName)").font(.headline)
                Spacer()
                Button("Skip", systemImage: "xmark", action: onSkip)
                    .buttonStyle(.plain)
                    .foregroundStyle(Token.Color_.secondaryLabel)
            }
            ProgressView(value: question.progress)
            Text("question \(question.number) · \(question.remainingLabel)")
                .font(.caption)
                .foregroundStyle(Token.Color_.secondaryLabel)
                .monospacedDigit()
        }
    }

    private func footer(_ question: DiagnosticScreenModel.Question) -> some View {
        HStack(spacing: Token.Space.md) {
            Text("Confidence").font(.callout)
            // Skippable by design, so it is never required to advance.
            ForEach(1...5, id: \.self) { level in
                Button {
                    confidence = confidence == level ? nil : level
                } label: {
                    Image(systemName: confidence == level
                          ? "\(level).circle.fill" : "\(level).circle")
                }
                .buttonStyle(.plain)
                .help("How sure are you, before you see the answer?")
            }

            Spacer()

            Button("Next") {
                onAnswer(selectedOption == -1 ? nil : selectedOption, confidence)
                selectedOption = nil
                confidence = nil
            }
            .keyboardShortcut(.return, modifiers: [])
            .disabled(selectedOption == nil)
            .buttonStyle(.borderedProminent)
        }
        .id(question.id)   // reset the row's focus state between questions
    }

    private func choice(_ text: String, isSelected: Bool, isMuted: Bool = false,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Token.Space.sm) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                Text(text)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .foregroundStyle(isMuted ? Token.Color_.secondaryLabel : Token.Color_.label)
            .padding(Token.Space.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? Token.Color_.selection : .clear,
                        in: .rect(cornerRadius: Token.Radius.control))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Result

    private func result(_ outcome: DiagnosticScreenModel.Outcome) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Token.Space.lg) {
                Text("Here's where I think you are").font(.title2.bold())
                Text(outcome.headline)
                    .font(.callout)
                    .foregroundStyle(Token.Color_.secondaryLabel)
                    .monospacedDigit()

                if let caveat = outcome.caveat {
                    Label(caveat, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .padding(Token.Space.sm)
                        .background(Token.Color_.warningBackground,
                                    in: .rect(cornerRadius: Token.Radius.control))
                }

                HStack(alignment: .top, spacing: Token.Space.lg) {
                    column("You clearly know", outcome.known)
                    column("You're shaky on", outcome.shaky)
                    column("You haven't met", outcome.notMet)
                }

                if !outcome.inferred.isEmpty {
                    VStack(alignment: .leading, spacing: Token.Space.sm) {
                        Text("What I inferred without testing (lower confidence)")
                            .font(.headline)
                        // Kept visually separate from the measured columns above. These are
                        // guesses and must read as guesses.
                        ForEach(outcome.inferred) { entry in
                            HStack(alignment: .firstTextBaseline, spacing: Token.Space.sm) {
                                Image(systemName: "circle.dashed")
                                VStack(alignment: .leading) {
                                    Text(entry.name)
                                    Text(entry.reasoning)
                                        .font(.caption)
                                        .foregroundStyle(Token.Color_.secondaryLabel)
                                }
                                Spacer()
                                Button("Test that too") { onOverride(entry.id) }
                                    .buttonStyle(.link)
                            }
                        }
                    }
                }

                if let start = outcome.startingPoint {
                    Text("Proposed starting point: **\(start.name)**").font(.headline)
                }

                HStack {
                    Spacer()
                    Button("Build my roadmap →", action: onAccept)
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(Token.Space.xl)
            .frame(maxWidth: 900, alignment: .leading)
        }
    }

    private func column(_ title: String,
                        _ entries: [DiagnosticScreenModel.Outcome.Entry]) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.xs) {
            Text(title).font(.headline)
            if entries.isEmpty {
                Text("—").foregroundStyle(Token.Color_.secondaryLabel)
            } else {
                ForEach(entries) { entry in
                    Text(entry.name)
                        .help(entry.reasoning)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
