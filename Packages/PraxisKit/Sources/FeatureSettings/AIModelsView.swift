import SwiftUI
import LearningCore
import DesignSystem

/// S17 → AI Models.
public struct AIModelsView: View {
    private let screen: AIModelsScreen
    private let onToggleLocalOnly: @Sendable (Bool) -> Void

    public init(screen: AIModelsScreen, onToggleLocalOnly: @escaping @Sendable (Bool) -> Void) {
        self.screen = screen
        self.onToggleLocalOnly = onToggleLocalOnly
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Token.Space.xl) {
                spend
                providers
                quota
                egress
            }
            .padding(Token.Space.xl)
        }
        .background(Token.Color_.background)
        .navigationTitle("AI Models")
    }

    // MARK: - Spend

    private var spend: some View {
        section("SPEND") {
            HStack(spacing: Token.Space.sm) {
                Image(systemName: "lock.fill").foregroundStyle(.green)
                Text("Ceiling $0.00")
                Text("— paid models are unreachable, not just discouraged")
                    .foregroundStyle(Token.Color_.secondaryLabel)
            }
            .font(.callout)

            HStack {
                Text("Spent this month")
                Spacer()
                Text(screen.spentThisMonth, format: .currency(code: "USD"))
                    .monospacedDigit()
                    .foregroundStyle(screen.isZeroSpend ? .green : .red)
            }

            Toggle("Local-only mode — never use cloud models, even free ones",
                   isOn: Binding(get: { screen.localOnlyMode }, set: onToggleLocalOnly))
                .toggleStyle(.switch)
                .font(.callout)
        }
    }

    // MARK: - Providers

    private var providers: some View {
        section("PROVIDERS") {
            if screen.providers.isEmpty {
                Text("None configured. The app still runs reviews, practice from the existing pool, search and analytics without one.")
                    .font(.callout)
                    .foregroundStyle(Token.Color_.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(screen.providers) { provider in
                    HStack(spacing: Token.Space.md) {
                        Image(systemName: provider.isReachable ? "circle.fill" : "circle")
                            .font(.system(size: 7))
                            .foregroundStyle(provider.isReachable ? .green : .secondary)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(provider.name)
                            Text(provider.modelNames.joined(separator: ", "))
                                .font(.caption)
                                .foregroundStyle(Token.Color_.secondaryLabel)
                                .lineLimit(1)
                        }

                        Spacer()

                        // A column, not a footnote: this is the actual cost of a free tier.
                        if provider.trainsOnData {
                            Label("trains on data", systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        } else {
                            Label("private", systemImage: "checkmark.shield")
                                .font(.caption)
                                .foregroundStyle(.green)
                        }
                    }
                    .padding(.vertical, Token.Space.xs)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(provider.name), \(provider.isReachable ? "reachable" : "unreachable"), \(provider.trainsOnData ? "trains on data" : "does not train on data")")
                }
            }
        }
    }

    // MARK: - Quota

    private var quota: some View {
        section("QUOTA TODAY") {
            ForEach(screen.quotas) { row in
                HStack(spacing: Token.Space.md) {
                    Text(row.modelName)
                        .frame(width: 140, alignment: .leading)
                        .lineLimit(1)

                    RoundedRectangle(cornerRadius: 2)
                        .fill(Token.Color_.separator)
                        .frame(height: 4)
                        .overlay(alignment: .leading) {
                            GeometryReader { proxy in
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(row.isExhausted ? Color.orange : Color.green)
                                    .frame(width: proxy.size.width * (row.fraction ?? 1))
                            }
                            .frame(height: 4)
                        }

                    Text(row.label)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(Token.Color_.secondaryLabel)
                        .frame(width: 190, alignment: .trailing)
                }
                .padding(.vertical, 2)
            }
        }
    }

    // MARK: - Egress

    private var egress: some View {
        section("WHAT LEFT THIS MAC") {
            Text(screen.privacySummary)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)

            ForEach(screen.egress) { row in
                HStack(alignment: .top, spacing: Token.Space.md) {
                    Text(row.modelName)
                        .frame(width: 140, alignment: .leading)
                        .lineLimit(1)
                    Text("\(row.callCount) call\(row.callCount == 1 ? "" : "s")")
                        .foregroundStyle(Token.Color_.secondaryLabel)
                        .frame(width: 70, alignment: .leading)
                    Text(row.summary)
                        .foregroundStyle(row.dataClasses.isEmpty
                                         ? .green : Token.Color_.secondaryLabel)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.caption)
                .padding(.vertical, 1)
            }

            Divider().padding(.vertical, Token.Space.xs)

            // The line that makes the whole pane worth having: a claim you can check
            // against the ai_call table with sqlite3, not a promise.
            Label(screen.privateDataStatement, systemImage: "checkmark.shield.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(.green)
        }
    }

    // MARK: - Layout

    @ViewBuilder
    private func section(_ title: String,
                         @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.sm) {
            Text(title)
                .font(Token.Type_.sectionHeader)
                .foregroundStyle(Token.Color_.secondaryLabel)
            VStack(alignment: .leading, spacing: Token.Space.sm) { content() }
                .padding(Token.Space.lg)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Token.Color_.controlBackground)
                .clipShape(RoundedRectangle(cornerRadius: Token.Radius.card))
        }
    }
}
