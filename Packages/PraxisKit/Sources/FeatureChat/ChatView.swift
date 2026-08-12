import SwiftUI
import LearningCore
import DesignSystem

/// S14 — Chat.
public struct ChatView: View {
    private let model: ChatScreenModel
    private let onSend: (String) -> Void
    private let onClearContext: () -> Void

    @State private var draft = ""

    public init(model: ChatScreenModel, onSend: @escaping (String) -> Void,
                onClearContext: @escaping () -> Void) {
        self.model = model
        self.onSend = onSend
        self.onClearContext = onClearContext
    }

    public var body: some View {
        VStack(spacing: 0) {
            if let context = model.context { contextChip(context) }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Token.Space.md) {
                        if model.isEmpty { emptyState }
                        ForEach(model.messages) { message in
                            bubble(message).id(message.id)
                        }
                        if model.isAwaitingReply {
                            HStack(spacing: Token.Space.sm) {
                                ProgressView().controlSize(.small)
                                Text("Thinking…").foregroundStyle(Token.Color_.secondaryLabel)
                            }
                            .id("pending")
                        }
                    }
                    .padding(Token.Space.lg)
                    .frame(maxWidth: 820, alignment: .leading)
                }
                .onChange(of: model.messages.count) { _, _ in
                    guard let last = model.messages.last else { return }
                    withAnimation(Token.Motion.standard) { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }

            Divider()
            composer
        }
        .navigationTitle("Chat")
    }

    private func contextChip(_ context: ChatScreenModel.Context) -> some View {
        HStack(spacing: Token.Space.sm) {
            Image(systemName: "link")
            VStack(alignment: .leading, spacing: 0) {
                Text(context.label).font(.callout.weight(.medium))
                Text(context.detail)
                    .font(.caption)
                    .foregroundStyle(Token.Color_.secondaryLabel)
            }
            Spacer()
            Button("Remove context", systemImage: "xmark", action: onClearContext)
                .buttonStyle(.plain)
                .labelStyle(.iconOnly)
                .foregroundStyle(Token.Color_.secondaryLabel)
        }
        .padding(Token.Space.sm)
        .background(Token.Color_.controlBackground)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: Token.Space.sm) {
            Text(model.context == nil
                 ? "Ask anything."
                 : "Anchored to \(model.context!.conceptName).")
                .foregroundStyle(Token.Color_.secondaryLabel)
            ForEach(model.suggestions, id: \.self) { suggestion in
                Button(suggestion) { onSend(suggestion) }
                    .buttonStyle(.link)
                    .disabled(!model.canSend)
            }
        }
    }

    private func bubble(_ message: ChatScreenModel.Message) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.xs) {
            switch message.role {
            case .failure:
                Label(message.text, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .padding(Token.Space.sm)
                    .background(Token.Color_.warningBackground,
                                in: .rect(cornerRadius: Token.Radius.control))
            case .user, .assistant:
                Text(message.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(Token.Space.md)
                    .background(message.isFromUser
                                ? Token.Color_.selection : Token.Color_.controlBackground,
                                in: .rect(cornerRadius: Token.Radius.card))

                if let modelID = message.modelID {
                    // Which model answered is never hidden. A degraded answer that looks
                    // like a frontier one is the failure mode that costs trust.
                    Label(message.isDegraded ? "\(modelID) · reduced quality" : modelID,
                          systemImage: message.isDegraded ? "arrow.down.circle" : "cpu")
                        .font(.caption2)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                }
            }
        }
        .frame(maxWidth: .infinity,
               alignment: message.isFromUser ? .trailing : .leading)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: Token.Space.xs) {
            if let reason = model.unavailableReason {
                Label(reason, systemImage: "wifi.slash")
                    .font(.caption)
                    .foregroundStyle(Token.Color_.secondaryLabel)
            }
            HStack(spacing: Token.Space.sm) {
                TextField(model.placeholder, text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...6)
                    .onSubmit(send)
                Button("Send", systemImage: "arrow.up.circle.fill", action: send)
                    .buttonStyle(.plain)
                    .labelStyle(.iconOnly)
                    .imageScale(.large)
                    .disabled(!model.canSend || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(Token.Space.md)
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, model.canSend else { return }
        draft = ""
        onSend(text)
    }
}
