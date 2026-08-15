import SwiftUI
import LearningCore
import DesignSystem

/// S02c — the code segment.
///
/// The editor is a plain monospaced `TextEditor`. `docs/16` calls for an `NSTextView` +
/// TextKit 2 bridge with syntax highlighting and no typing lag on long files
/// (`docs/13 § 10`); that is a substantial piece of AppKit work and it is **not done**. For
/// the exercise-sized snippets this screen actually handles, the difference is invisible —
/// but a five-hundred-line file would show it, and this comment is here so the gap is found
/// deliberately rather than discovered.
public struct CodeSegmentView: View {
    private let model: CodeSegmentModel
    private let onRun: (String) -> Void
    private let onSubmit: (String) -> Void
    private let onHint: () -> Void

    @State private var code: String
    @FocusState private var isEditorFocused: Bool

    public init(model: CodeSegmentModel,
                onRun: @escaping (String) -> Void,
                onSubmit: @escaping (String) -> Void,
                onHint: @escaping () -> Void) {
        self.model = model
        self.onRun = onRun
        self.onSubmit = onSubmit
        self.onHint = onHint
        self._code = State(initialValue: model.starterCode)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Token.Space.lg) {
            header
            editor
            controls
            results
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Token.Space.sm) {
            HStack {
                Text(model.language)
                    .font(.caption)
                    .foregroundStyle(Token.Color_.secondaryLabel)
                Spacer()
                if let badge = model.verificationBadge {
                    Label(badge, systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                }
            }
            Text(model.prompt)
                .font(.title3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var editor: some View {
        TextEditor(text: $code)
            .font(Token.Type_.code)
            .focused($isEditorFocused)
            .frame(minHeight: 220)
            .scrollContentBackground(.hidden)
            .background(Token.Color_.controlBackground)
            .overlay(RoundedRectangle(cornerRadius: Token.Radius.control)
                .stroke(Token.Color_.separator))
            .clipShape(.rect(cornerRadius: Token.Radius.control))
    }

    private var controls: some View {
        HStack(spacing: Token.Space.md) {
            Button("Run", systemImage: "play.fill") { onRun(code) }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!model.canRun)

            if let hint = model.nextHint {
                // The price is on the button, before it is pressed.
                Button("Hint · \(hint.costLabel)", systemImage: "lightbulb", action: onHint)
                    .help(hint.costLabel)
            }

            Spacer()

            Button("Submit") { onSubmit(code) }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(model.isRunning)
        }
    }

    @ViewBuilder
    private var results: some View {
        VStack(alignment: .leading, spacing: Token.Space.sm) {
            ForEach(model.hints.filter(\.isRevealed)) { hint in
                Label(hint.text, systemImage: "lightbulb.fill")
                    .font(.callout)
                    .padding(Token.Space.sm)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Token.Color_.warningBackground,
                                in: .rect(cornerRadius: Token.Radius.control))
            }

            if let summary = model.resultSummary {
                HStack(spacing: Token.Space.sm) {
                    if model.isRunning { ProgressView().controlSize(.small) }
                    Text(summary).font(.callout.weight(.medium))
                }
            }

            ForEach(model.visibleTests) { test in
                testRow(test)
            }

            if let notice = model.hiddenTestNotice {
                // The existence of hidden cases is stated; their content never is.
                Label(notice, systemImage: "eye.slash")
                    .font(.caption)
                    .foregroundStyle(Token.Color_.secondaryLabel)
            }

            if !model.stdout.isEmpty {
                output("Output", model.stdout)
            }
            if !model.stderr.isEmpty {
                output("Errors", model.stderr)
            }

            if !model.appliedLayers.isEmpty {
                Label("Ran sandboxed · \(model.appliedLayers.joined(separator: ", "))",
                      systemImage: "shield")
                    .font(.caption2)
                    .foregroundStyle(Token.Color_.secondaryLabel)
            }
        }
    }

    private func testRow(_ test: CodeSegmentModel.TestRow) -> some View {
        HStack(alignment: .top, spacing: Token.Space.sm) {
            Image(systemName: icon(for: test.state))
                .foregroundStyle(Token.Color_.secondaryLabel)
            VStack(alignment: .leading, spacing: 2) {
                Text(test.displayInput).font(Token.Type_.code).lineLimit(2)
                if case .failed(let actual, let message) = test.state {
                    Text("expected \(test.displayExpected) · got \(actual)")
                        .font(.caption)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                    if let message {
                        Text(message).font(.caption2)
                            .foregroundStyle(Token.Color_.secondaryLabel)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }

    private func icon(for state: CodeSegmentModel.TestRow.State) -> String {
        switch state {
        case .notRun: "circle"
        case .passed: "checkmark.circle.fill"
        case .failed: "xmark.circle"
        case .hiddenResult(let passed): passed ? "checkmark.circle.fill" : "xmark.circle"
        }
    }

    private func output(_ title: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.xs) {
            Text(title).font(Token.Type_.sectionHeader)
                .foregroundStyle(Token.Color_.secondaryLabel)
            ScrollView(.horizontal) {
                Text(body).font(Token.Type_.code).textSelection(.enabled)
            }
            .frame(maxHeight: 120)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Token.Space.sm)
        .background(Token.Color_.controlBackground,
                    in: .rect(cornerRadius: Token.Radius.control))
    }
}
