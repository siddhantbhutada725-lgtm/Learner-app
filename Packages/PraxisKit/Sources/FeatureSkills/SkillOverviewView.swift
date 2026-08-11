import SwiftUI
import LearningCore
import DesignSystem

/// S03 — Skill Overview.
public struct SkillOverviewView: View {
    private let model: SkillOverviewModel
    private let onSelect: (Int64) -> Void

    public init(model: SkillOverviewModel, onSelect: @escaping (Int64) -> Void) {
        self.model = model
        self.onSelect = onSelect
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Token.Space.xl) {
                header
                if let explanation = model.bottleneckExplanation { bottleneck(explanation) }
                if !model.rows.isEmpty { weakAndStrong }
                concepts
            }
            .padding(Token.Space.xl)
        }
        .background(Token.Color_.background)
        .navigationTitle(model.skill.name)
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: Token.Space.sm) {
            if let goal = model.skill.goal {
                Text(goal).font(.callout).foregroundStyle(Token.Color_.secondaryLabel)
            }

            HStack(spacing: Token.Space.lg) {
                if model.summary.hasAnyEvidence {
                    Text("\(Int(model.summary.averageMastery))%")
                        .font(.system(.largeTitle, design: .rounded, weight: .semibold))
                        .monospacedDigit()
                    Text("\(model.summary.masteredCount) of \(model.summary.conceptCount) concepts ≥ 70")
                        .font(.callout)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                } else {
                    // No diagnostic yet. Showing 0% would read as failure rather than as
                    // "we haven't measured anything".
                    Text("Not assessed yet")
                        .font(.system(.title2, design: .rounded, weight: .medium))
                        .foregroundStyle(Token.Color_.secondaryLabel)
                    Text("\(model.summary.conceptCount) concepts")
                        .font(.callout)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                }
            }
        }
    }

    private func bottleneck(_ explanation: String) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.sm) {
            Label("Bottleneck", systemImage: "exclamationmark.triangle")
                .font(Token.Type_.sectionHeader)
                .foregroundStyle(.orange)
            Text(explanation)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if let id = model.bottleneck?.id {
                Button("Open") { onSelect(id) }
                    .buttonStyle(.link)
            }
        }
        .padding(Token.Space.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Token.Color_.controlBackground)
        .clipShape(RoundedRectangle(cornerRadius: Token.Radius.card))
    }

    private var weakAndStrong: some View {
        HStack(alignment: .top, spacing: Token.Space.xl) {
            column("Weakest", rows: model.weakest())
            column("Strongest", rows: model.strongest())
        }
    }

    private func column(_ title: String, rows: [SkillOverviewModel.Row]) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.sm) {
            Text(title.uppercased())
                .font(Token.Type_.sectionHeader)
                .foregroundStyle(Token.Color_.secondaryLabel)
            if rows.isEmpty {
                Text("—").foregroundStyle(Token.Color_.secondaryLabel)
            } else {
                ForEach(rows) { row in
                    Button { onSelect(row.id) } label: {
                        HStack {
                            Text(row.concept.name).lineLimit(1)
                            Spacer()
                            MasteryBadge(row: row)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Concepts

    private var concepts: some View {
        VStack(alignment: .leading, spacing: Token.Space.md) {
            Text("CONCEPTS")
                .font(Token.Type_.sectionHeader)
                .foregroundStyle(Token.Color_.secondaryLabel)

            if model.rows.isEmpty {
                ContentUnavailableView(
                    "No concepts yet",
                    systemImage: "point.3.connected.trianglepath.dotted",
                    description: Text("Add them by hand, or let the diagnostic build them in M3.")
                )
                .frame(maxWidth: .infinity)
                .padding(.vertical, Token.Space.xl)
            } else {
                // Lazy so a 300-concept skill doesn't build 300 views up front.
                LazyVStack(alignment: .leading, spacing: Token.Space.lg) {
                    ForEach(model.groups) { group in
                        VStack(alignment: .leading, spacing: 0) {
                            HStack {
                                Text(group.title).font(.headline)
                                Spacer()
                                Text("\(group.rows.count)")
                                    .font(.callout)
                                    .foregroundStyle(Token.Color_.secondaryLabel)
                            }
                            .padding(.bottom, Token.Space.sm)

                            ForEach(group.rows) { row in
                                ConceptRow(row: row) { onSelect(row.id) }
                                if row.id != group.rows.last?.id { Divider() }
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct ConceptRow: View {
    let row: SkillOverviewModel.Row
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: Token.Space.md) {
                Image(systemName: row.isLocked ? "lock" : "circle.dashed")
                    .foregroundStyle(Token.Color_.secondaryLabel)
                    .font(.caption)
                    .frame(width: 14)

                VStack(alignment: .leading, spacing: 2) {
                    Text(row.concept.name)
                    if row.isLocked {
                        Text("needs \(row.blockedBy.prefix(2).joined(separator: ", "))")
                            .font(.caption)
                            .foregroundStyle(Token.Color_.secondaryLabel)
                    } else if row.unlocksCount > 0 {
                        Text("unlocks \(row.unlocksCount)")
                            .font(.caption)
                            .foregroundStyle(Token.Color_.secondaryLabel)
                    }
                }

                Spacer()
                MasteryBadge(row: row)
            }
            .padding(.vertical, Token.Space.sm)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(row.isLocked ? "Blocked by \(row.blockedBy.joined(separator: ", "))" : "")
    }
}

/// Colour is never the sole carrier: the bar length and the number both encode the value,
/// and thin evidence is marked with a symbol rather than a shade (`NFR-USA-06`).
private struct MasteryBadge: View {
    let row: SkillOverviewModel.Row

    var body: some View {
        HStack(spacing: Token.Space.sm) {
            if row.showsRoughEstimate {
                Image(systemName: "questionmark.circle")
                    .font(.caption2)
                    .foregroundStyle(Token.Color_.secondaryLabel)
                    .help("Rough estimate — not many attempts behind this yet")
            }

            RoundedRectangle(cornerRadius: 2)
                .fill(Token.Color_.separator)
                .frame(width: 56, height: 4)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Token.Color_.mastery(row.masteryScore))
                        .frame(width: 56 * row.masteryScore / 100, height: 4)
                }

            Text(row.mastery.hasAbilityData ? "\(Int(row.masteryScore))" : "–")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(Token.Color_.secondaryLabel)
                .frame(width: 22, alignment: .trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(row.concept.name), mastery \(Int(row.masteryScore)) of 100"
                            + (row.isLocked ? ", locked" : ""))
    }
}
