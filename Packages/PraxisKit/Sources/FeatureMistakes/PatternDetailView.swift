import SwiftUI
import LearningCore
import DesignSystem

/// S09 — Mistake Pattern Detail.
///
/// Ordered by what the learner can act on: the remedy first, the evidence for it second, the
/// instances last. The opposite order — a list of everything you got wrong, with the advice
/// at the bottom — is the shape that makes a mistakes screen feel like a scolding.
public struct PatternDetailView: View {
    private let model: PatternDetailModel?
    private let onDrill: () -> Void
    private let onReteach: () -> Void
    private let onRecategorise: (Int64, MistakeCategory) -> Void
    private let onDismiss: (Int64) -> Void

    public init(model: PatternDetailModel? = nil,
                onDrill: @escaping () -> Void = {},
                onReteach: @escaping () -> Void = {},
                onRecategorise: @escaping (Int64, MistakeCategory) -> Void = { _, _ in },
                onDismiss: @escaping (Int64) -> Void = { _ in }) {
        self.model = model
        self.onDrill = onDrill
        self.onReteach = onReteach
        self.onRecategorise = onRecategorise
        self.onDismiss = onDismiss
    }

    public var body: some View {
        Group {
            if let model { loaded(model) } else { missing }
        }
        .background(Token.Color_.background)
        .navigationTitle("Pattern")
    }

    /// A pattern can be opened and then dismissed out from under the screen, and until the
    /// vectoriser lands (ADR-024) nothing produces patterns at all — so "not found" is a
    /// state this screen genuinely reaches rather than a defensive branch.
    private var missing: some View {
        VStack(spacing: Token.Space.sm) {
            Text("This pattern is no longer here").font(Token.Type_.title)
            Text("It may have been dismissed, or its mistakes recategorised out of it.")
                .font(.callout).foregroundStyle(Token.Color_.secondaryLabel)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func loaded(_ model: PatternDetailModel) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Token.Space.xl) {
                heading(model)
                remedy(model)
                evidence(model)
                instances(model)
            }
            .padding(Token.Space.xl)
        }
    }

    private func heading(_ model: PatternDetailModel) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.xs) {
            HStack(spacing: Token.Space.sm) {
                if model.isResolved {
                    Image(systemName: "checkmark.circle")
                        .foregroundStyle(Token.Color_.secondaryLabel)
                }
                Text(model.label).font(Token.Type_.title)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("\(model.category.displayName) · \(model.skillName ?? "no skill")")
                .font(.callout).foregroundStyle(Token.Color_.secondaryLabel)
            // The category's plain-English gloss, because the taxonomy word alone does not
            // tell you what kind of wrong this is.
            Text(model.category.label)
                .font(.callout).foregroundStyle(Token.Color_.secondaryLabel)
        }
    }

    // MARK: - The remedy, first

    private func remedy(_ model: PatternDetailModel) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.sm) {
            Text(model.remedy.headline).font(.title3.weight(.semibold))
            Text(model.remedy.detail)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(Token.Color_.secondaryLabel)

            if let label = model.remedy.actionLabel {
                Button(label) {
                    model.remedy.kind == .reteach ? onReteach() : onDrill()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Token.Space.lg)
        .background(Token.Color_.controlBackground,
                    in: .rect(cornerRadius: Token.Radius.card))
    }

    // MARK: - The evidence for it

    private func evidence(_ model: PatternDetailModel) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.sm) {
            Text("THE EVIDENCE").font(Token.Type_.sectionHeader)
                .foregroundStyle(Token.Color_.secondaryLabel)

            HStack(alignment: .top, spacing: Token.Space.xxl) {
                stat("\(model.occurrences)", "times")
                stat(model.firstSeenLabel, "first")
                stat(model.lastSeenLabel, "most recent")
            }

            HStack(spacing: Token.Space.xs) {
                // No arrow at all below the threshold — direction is never implied by a
                // glyph the words then have to walk back (`FR-MIS-06`).
                if model.hasDirection {
                    Image(systemName: Self.trendIcon(model.trend))
                }
                Text(model.trendLabel)
            }
            .font(.callout)
            .foregroundStyle(Token.Color_.secondaryLabel)

            if !model.weekly.isEmpty { sparkline(model.weekly) }
        }
    }

    private func stat(_ value: String, _ caption: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.title3.weight(.semibold)).monospacedDigit()
            Text(caption).font(.caption).foregroundStyle(Token.Color_.secondaryLabel)
        }
    }

    private static func trendIcon(_ trend: MistakePattern.Trend) -> String {
        switch trend {
        case .worsening: "arrow.up.right"
        case .improving: "arrow.down.right"
        case .flat:      "arrow.right"
        case .unknown:   "questionmark"
        }
    }

    private func sparkline(_ weekly: [Int]) -> some View {
        let peak = max(weekly.max() ?? 1, 1)
        return VStack(alignment: .leading, spacing: Token.Space.xs) {
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(Array(weekly.enumerated()), id: \.offset) { _, value in
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Token.Color_.secondaryLabel.opacity(value == 0 ? 0.25 : 0.7))
                        .frame(width: 10, height: max(2, 28 * CGFloat(value) / CGFloat(peak)))
                }
            }
            .frame(height: 30, alignment: .bottom)
            Text("occurrences per week, oldest first").font(.caption2)
                .foregroundStyle(Token.Color_.secondaryLabel)
        }
    }

    // MARK: - The instances

    private func instances(_ model: PatternDetailModel) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.sm) {
            Text("EVERY TIME IT HAPPENED").font(Token.Type_.sectionHeader)
                .foregroundStyle(Token.Color_.secondaryLabel)

            ForEach(model.instances) { instance in
                VStack(alignment: .leading, spacing: Token.Space.xs) {
                    Text(instance.summary).font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: Token.Space.sm) {
                        // Recategorising here can take an instance out of the pattern, which
                        // is the point: a pattern is only as good as its membership, and
                        // `FR-MIS-08` makes the correction permanent.
                        Picker("", selection: Binding(
                            get: { instance.category },
                            set: { onRecategorise(instance.id, $0) })) {
                            ForEach(MistakeCategory.allCases, id: \.self) { category in
                                Text(category.displayName).tag(category)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 150)

                        if instance.isUserSet {
                            Text("your call").font(.caption)
                                .foregroundStyle(Token.Color_.secondaryLabel)
                        } else if instance.isApproximate {
                            Text("from timing").font(.caption)
                                .foregroundStyle(Token.Color_.secondaryLabel)
                        }
                        Text(instance.conceptName ?? "no concept").font(.caption)
                            .foregroundStyle(Token.Color_.secondaryLabel)
                        Text(instance.whenLabel).font(.caption)
                            .foregroundStyle(Token.Color_.secondaryLabel)
                        Spacer()
                        Button("Dismiss") { onDismiss(instance.id) }
                            .buttonStyle(.link)
                    }
                }
                .padding(.vertical, Token.Space.xs)
                Divider()
            }

            // The count above and the list below must never silently disagree.
            if model.hiddenInstanceCount > 0 {
                Text("\(model.hiddenInstanceCount) more not shown here.")
                    .font(.caption).foregroundStyle(Token.Color_.secondaryLabel)
            }
        }
    }
}
