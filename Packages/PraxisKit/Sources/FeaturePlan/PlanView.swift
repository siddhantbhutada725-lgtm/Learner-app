import SwiftUI
import LearningCore
import DesignSystem

/// S15 — the 30-day plan.
public struct PlanView: View {
    private let model: PlanScreenModel
    private let onToggle: (PlanScreenModel.Item) -> Void
    private let onOpenConcept: (Int64) -> Void
    private let onRegenerate: () -> Void

    public init(model: PlanScreenModel,
                onToggle: @escaping (PlanScreenModel.Item) -> Void,
                onOpenConcept: @escaping (Int64) -> Void,
                onRegenerate: @escaping () -> Void) {
        self.model = model
        self.onToggle = onToggle
        self.onOpenConcept = onOpenConcept
        self.onRegenerate = onRegenerate
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Token.Space.xl) {
                header
                if let drift = model.summary.driftLabel {
                    Label(drift, systemImage: "calendar.badge.exclamationmark")
                        .font(.callout)
                        .padding(Token.Space.sm)
                        .background(Token.Color_.warningBackground,
                                    in: .rect(cornerRadius: Token.Radius.control))
                }
                rationale
                ForEach(model.weeks) { week in
                    weekSection(week)
                }
            }
            .padding(Token.Space.xl)
            .frame(maxWidth: 980, alignment: .leading)
        }
        .navigationTitle("Plan · \(model.skillName)")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Token.Space.sm) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(model.summary.horizonDays)-day plan").font(Token.Type_.title)
                Spacer()
                Button("Regenerate", systemImage: "arrow.clockwise", action: onRegenerate)
            }
            ProgressView(value: model.summary.completion)
            Text("\(model.summary.doneItems) of \(model.summary.totalItems) done · "
                 + "\(model.summary.totalMinutes) min planned")
                .font(.caption)
                .foregroundStyle(Token.Color_.secondaryLabel)
                .monospacedDigit()
        }
    }

    private var rationale: some View {
        VStack(alignment: .leading, spacing: Token.Space.xs) {
            Text("Why this order").font(Token.Type_.sectionHeader)
            Text(LocalizedStringKey(model.rationale))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Label(model.provenance,
                  systemImage: model.isAlgorithmic ? "function" : "sparkles")
                .font(.caption)
                .foregroundStyle(Token.Color_.secondaryLabel)
        }
        .padding(Token.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Token.Color_.controlBackground, in: .rect(cornerRadius: Token.Radius.card))
    }

    private func weekSection(_ week: PlanScreenModel.Week) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.sm) {
            HStack {
                Text(week.title).font(Token.Type_.sectionHeader)
                Spacer()
                Text("\(week.plannedMinutes) min")
                    .font(.caption)
                    .foregroundStyle(Token.Color_.secondaryLabel)
                    .monospacedDigit()
            }
            ForEach(week.days) { day in
                dayRow(day)
            }
        }
    }

    private func dayRow(_ day: PlanScreenModel.Day) -> some View {
        HStack(alignment: .top, spacing: Token.Space.md) {
            VStack(alignment: .leading, spacing: 0) {
                Text(day.weekdayLabel).font(.caption).foregroundStyle(Token.Color_.secondaryLabel)
                Text(day.label).font(.callout.weight(day.isToday ? .bold : .regular))
            }
            .frame(width: 64, alignment: .leading)

            if day.isRest {
                Text("Rest").foregroundStyle(Token.Color_.secondaryLabel).font(.callout)
            } else if day.isEmpty {
                Text("—").foregroundStyle(Token.Color_.secondaryLabel)
            } else {
                VStack(alignment: .leading, spacing: Token.Space.xs) {
                    ForEach(day.items) { item in
                        itemRow(item)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(Token.Space.sm)
        .background(day.isToday ? Token.Color_.selection : .clear,
                    in: .rect(cornerRadius: Token.Radius.control))
        .opacity(day.isPast && day.completion == 0 ? 0.55 : 1)
    }

    private func itemRow(_ item: PlanScreenModel.Item) -> some View {
        HStack(spacing: Token.Space.sm) {
            Button {
                onToggle(item)
            } label: {
                Image(systemName: item.isDone ? "checkmark.circle.fill" : "circle")
            }
            .buttonStyle(.plain)
            .help(item.isDone ? "Mark as not done" : "Mark as done")

            Image(systemName: item.symbolName)
                .foregroundStyle(Token.Color_.secondaryLabel)
                .imageScale(.small)

            Text(item.title)
                .strikethrough(item.isDone, color: Token.Color_.secondaryLabel)
                .foregroundStyle(item.isDone ? Token.Color_.secondaryLabel : Token.Color_.label)

            Text("\(item.estimatedMinutes)m")
                .font(.caption)
                .foregroundStyle(Token.Color_.secondaryLabel)
                .monospacedDigit()

            if let conceptID = item.conceptID {
                Button("Open", systemImage: "arrow.forward") { onOpenConcept(conceptID) }
                    .buttonStyle(.plain)
                    .labelStyle(.iconOnly)
                    .foregroundStyle(Token.Color_.secondaryLabel)
            }
        }
        .contentShape(.rect)
    }
}
