import SwiftUI
import LearningCore
import DesignSystem

/// S04 — Concept Detail.
///
/// The screen where the honesty rule is most visible: the mastery number is never shown
/// without its four components, their weights, and what each one rests on. A score you can
/// argue with is recoverable; an opaque one is not.
public struct ConceptDetailView: View {
    private let model: ConceptDetailModel
    private let onSelect: (Int64) -> Void

    public init(model: ConceptDetailModel, onSelect: @escaping (Int64) -> Void) {
        self.model = model
        self.onSelect = onSelect
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Token.Space.xl) {
                header
                masteryBreakdown
                relationships
            }
            .padding(Token.Space.xl)
        }
        .background(Token.Color_.background)
        .navigationTitle(model.concept.name)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Token.Space.sm) {
            if let summary = model.concept.summary {
                Text(summary)
                    .font(.callout)
                    .foregroundStyle(Token.Color_.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: Token.Space.md) {
                Label(model.concept.difficulty.rawValue.capitalized, systemImage: "gauge.medium")
                Label("\(model.concept.estimatedMinutes) min", systemImage: "clock")
                if model.isLocked {
                    Label("Locked", systemImage: "lock").foregroundStyle(.orange)
                }
                if model.concept.userState == .known {
                    Label("Known", systemImage: "checkmark.circle").foregroundStyle(.green)
                }
            }
            .font(.caption)
            .foregroundStyle(Token.Color_.secondaryLabel)
        }
    }

    // MARK: - Mastery

    private var masteryBreakdown: some View {
        VStack(alignment: .leading, spacing: Token.Space.md) {
            HStack(alignment: .firstTextBaseline, spacing: Token.Space.sm) {
                Text("MASTERY")
                    .font(Token.Type_.sectionHeader)
                    .foregroundStyle(Token.Color_.secondaryLabel)
                Spacer()
                Text("\(Int(model.mastery.score)) / 100")
                    .font(.system(.title3, design: .rounded, weight: .semibold))
                    .monospacedDigit()
            }

            if let caveat = model.caveat {
                Label(caveat, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(Token.Color_.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 0) {
                ForEach(model.components) { component in
                    ComponentRow(component: component)
                    if component.id != model.components.last?.id { Divider() }
                }
            }
            .background(Token.Color_.controlBackground)
            .clipShape(RoundedRectangle(cornerRadius: Token.Radius.card))

            Text("Components with no data are excluded and the remaining weights rescaled, "
                 + "so these add up to the score above.")
                .font(.caption2)
                .foregroundStyle(Token.Color_.secondaryLabel)
        }
    }

    // MARK: - Relationships

    @ViewBuilder
    private var relationships: some View {
        if !model.prerequisites.isEmpty || !model.unlocks.isEmpty {
            HStack(alignment: .top, spacing: Token.Space.xl) {
                conceptList("Prerequisites", concepts: model.prerequisites,
                            unmet: Set(model.blockedBy.map(\.id)))
                conceptList("Unlocks", concepts: model.unlocks, unmet: [])
            }
        }
    }

    private func conceptList(_ title: String, concepts: [Concept],
                             unmet: Set<Int64>) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.sm) {
            Text(title.uppercased())
                .font(Token.Type_.sectionHeader)
                .foregroundStyle(Token.Color_.secondaryLabel)

            if concepts.isEmpty {
                Text("None").foregroundStyle(Token.Color_.secondaryLabel).font(.callout)
            } else {
                ForEach(concepts) { concept in
                    Button { onSelect(concept.id) } label: {
                        HStack(spacing: Token.Space.sm) {
                            Image(systemName: unmet.contains(concept.id)
                                  ? "exclamationmark.circle" : "checkmark.circle")
                                .font(.caption)
                                .foregroundStyle(unmet.contains(concept.id)
                                                 ? .orange : Token.Color_.secondaryLabel)
                            Text(concept.name).lineLimit(1)
                            Spacer()
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ComponentRow: View {
    let component: Mastery.Component

    var body: some View {
        HStack(spacing: Token.Space.md) {
            Text(component.label)
                .frame(width: 84, alignment: .leading)

            RoundedRectangle(cornerRadius: 2)
                .fill(Token.Color_.separator)
                .frame(width: 72, height: 4)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(component.isAvailable
                              ? Token.Color_.mastery(component.raw * 100)
                              : Color.clear)
                        .frame(width: 72 * (component.isAvailable ? component.raw : 0), height: 4)
                }

            Text(component.isAvailable ? String(format: "%.2f", component.raw) : "—")
                .font(.caption)
                .monospacedDigit()
                .frame(width: 34, alignment: .trailing)

            Text(component.isAvailable
                 ? "×\(String(format: "%.2f", component.weight))"
                 : "excluded")
                .font(.caption)
                .foregroundStyle(Token.Color_.secondaryLabel)
                .frame(width: 58, alignment: .trailing)

            Text(component.detail)
                .font(.caption)
                .foregroundStyle(Token.Color_.secondaryLabel)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Token.Space.lg)
        .padding(.vertical, Token.Space.md)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(component.isAvailable
            ? "\(component.label): \(String(format: "%.2f", component.raw)), weight \(String(format: "%.2f", component.weight)). \(component.detail)"
            : "\(component.label): excluded, \(component.detail)")
    }
}
