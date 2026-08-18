import SwiftUI
import LearningCore
import DesignSystem

/// S08 — Mistakes (`docs/05 § S08`).
///
/// Three sections in descending order of how much they are worth: patterns you keep
/// repeating, the shape of your errors by category, and the recent individual ones.
///
/// **The caveats are part of the content, not chrome.** Most categories here come from
/// timing and confidence rather than from a model reading the answer, and some wrong answers
/// are missing entirely because nothing could categorise them. Both are said once, in plain
/// words, near the top — rather than as a badge on every row, which trains you to stop
/// seeing it.
public struct MistakesView: View {
    private let model: MistakesScreenModel?
    private let onDrill: (Int64) -> Void
    private let onOpenPattern: (Int64) -> Void
    private let onRecategorise: (Int64, MistakeCategory) -> Void
    private let onDismiss: (Int64) -> Void

    public init(model: MistakesScreenModel? = nil,
                onDrill: @escaping (Int64) -> Void = { _ in },
                onOpenPattern: @escaping (Int64) -> Void = { _ in },
                onRecategorise: @escaping (Int64, MistakeCategory) -> Void = { _, _ in },
                onDismiss: @escaping (Int64) -> Void = { _ in }) {
        self.model = model
        self.onDrill = onDrill
        self.onOpenPattern = onOpenPattern
        self.onRecategorise = onRecategorise
        self.onDismiss = onDismiss
    }

    public var body: some View {
        Group {
            if let model {
                if model.isEmpty { empty } else { loaded(model) }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Token.Color_.background)
        .navigationTitle("Mistakes")
    }

    private var empty: some View {
        VStack(spacing: Token.Space.sm) {
            Text("No mistakes recorded yet").font(Token.Type_.title)
            Text("They appear here after you get something wrong in a session.")
                .font(.callout).foregroundStyle(Token.Color_.secondaryLabel)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func loaded(_ model: MistakesScreenModel) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Token.Space.xl) {
                HStack {
                    Text(model.windowLabel).font(.callout)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                    Spacer()
                }

                if let notice = model.approximateNotice {
                    caveat(notice, icon: "questionmark.circle")
                }
                // Up here with the other caveat, not at the foot of the list. It is the
                // sentence that stops this screen reading as a complete record, so burying
                // it under a scroll defeats the point of saying it at all.
                if let notice = model.unclassifiedNotice {
                    caveat(notice, icon: "minus.circle")
                }

                patterns(model)
                categories(model)
                recent(model)
            }
            .padding(Token.Space.xl)
        }
    }

    private func caveat(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon)
            .font(.callout)
            .padding(Token.Space.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Token.Color_.warningBackground,
                        in: .rect(cornerRadius: Token.Radius.control))
    }

    private func header(_ text: String) -> some View {
        Text(text).font(Token.Type_.sectionHeader)
            .foregroundStyle(Token.Color_.secondaryLabel)
    }

    // MARK: - Patterns

    @ViewBuilder
    private func patterns(_ model: MistakesScreenModel) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.sm) {
            header("PATTERNS")

            if model.patterns.isEmpty {
                // An empty box here means "nothing repeats yet", which is good news — unless
                // the grouping never ran, which is neither good nor news until it says so.
                Text(model.clusteringUnavailable
                     ?? "Nothing has repeated often enough to be a pattern yet.")
                    .font(.callout).foregroundStyle(Token.Color_.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(model.patterns.enumerated()), id: \.element.id) { index, pattern in
                        if index > 0 { Divider() }
                        patternRow(pattern)
                    }
                }
                .background(Token.Color_.controlBackground,
                            in: .rect(cornerRadius: Token.Radius.card))
            }
        }
    }

    private func patternRow(_ pattern: MistakesScreenModel.Pattern) -> some View {
        HStack(alignment: .top, spacing: Token.Space.md) {
            VStack(alignment: .leading, spacing: Token.Space.xs) {
                HStack(spacing: Token.Space.sm) {
                    if pattern.isResolved {
                        Image(systemName: "checkmark.circle")
                            .foregroundStyle(Token.Color_.secondaryLabel)
                    }
                    Text(pattern.label).font(.body.weight(.medium))
                }
                Text("\(pattern.category.displayName) · \(pattern.skillName ?? "no skill") · "
                     + "first \(pattern.firstSeenLabel), last \(pattern.lastSeenLabel)")
                    .font(.caption).foregroundStyle(Token.Color_.secondaryLabel)
                if !pattern.weekly.isEmpty {
                    sparkline(pattern.weekly)
                }
            }
            Spacer(minLength: Token.Space.md)
            VStack(alignment: .trailing, spacing: Token.Space.xs) {
                Text("×\(pattern.occurrences)").font(.body.weight(.semibold))
                    .monospacedDigit()
                // Never an arrow without a sample size behind it, and never one at all when
                // the sample is too small (`FR-MIS-06`).
                HStack(spacing: 4) {
                    if pattern.hasDirection {
                        Image(systemName: Self.trendIcon(pattern.trend))
                    }
                    Text(pattern.trendLabel)
                }
                .font(.caption).foregroundStyle(Token.Color_.secondaryLabel)
                Button("Drill") { onDrill(pattern.id) }
                    .buttonStyle(.link)
            }
        }
        .padding(Token.Space.md)
        .contentShape(.rect)
        .onTapGesture { onOpenPattern(pattern.id) }
    }

    /// Direction is carried by a named arrow *and* by the words next to it — colour and
    /// shape are never the sole carrier (`NFR-USA-06`).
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
        return HStack(alignment: .bottom, spacing: 2) {
            ForEach(Array(weekly.enumerated()), id: \.offset) { _, value in
                RoundedRectangle(cornerRadius: 1)
                    .fill(Token.Color_.secondaryLabel.opacity(value == 0 ? 0.25 : 0.7))
                    .frame(width: 6, height: max(2, 14 * CGFloat(value) / CGFloat(peak)))
            }
            Text("per week").font(.caption2)
                .foregroundStyle(Token.Color_.secondaryLabel)
                .padding(.leading, Token.Space.xs)
        }
        .frame(height: 16, alignment: .bottom)
    }

    // MARK: - Categories

    @ViewBuilder
    private func categories(_ model: MistakesScreenModel) -> some View {
        if !model.categoryCounts.isEmpty {
            VStack(alignment: .leading, spacing: Token.Space.sm) {
                header("BY CATEGORY · \(model.totalClassified) CLASSIFIED")
                ForEach(model.categoryCounts) { entry in
                    HStack(spacing: Token.Space.md) {
                        Text(entry.category.displayName)
                            .font(.callout)
                            .frame(width: 130, alignment: .leading)
                        GeometryReader { proxy in
                            RoundedRectangle(cornerRadius: 2)
                                .fill(Token.Color_.mastery(
                                    100 * Double(entry.count) / Double(model.categoryPeak)))
                                .frame(width: max(2, proxy.size.width
                                                  * CGFloat(entry.count)
                                                  / CGFloat(model.categoryPeak)))
                        }
                        .frame(height: 12)
                        Text("\(entry.count)").font(.callout).monospacedDigit()
                            .frame(width: 32, alignment: .trailing)
                    }
                }
            }
        }
    }

    // MARK: - Recent

    @ViewBuilder
    private func recent(_ model: MistakesScreenModel) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.sm) {
            header("RECENT")

            ForEach(model.recent) { mistake in
                VStack(alignment: .leading, spacing: Token.Space.xs) {
                    Text(mistake.summary).font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: Token.Space.sm) {
                        // The category is editable inline: on this machine it is usually a
                        // guess from timing, and `FR-MIS-08` makes the learner's correction
                        // permanent the moment they make it.
                        Picker("", selection: Binding(
                            get: { mistake.category },
                            set: { onRecategorise(mistake.id, $0) })) {
                            ForEach(MistakeCategory.allCases, id: \.self) { category in
                                Text(category.displayName).tag(category)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 150)

                        if mistake.isUserSet {
                            Text("your call").font(.caption)
                                .foregroundStyle(Token.Color_.secondaryLabel)
                        } else if mistake.isApproximate {
                            Text("from timing").font(.caption)
                                .foregroundStyle(Token.Color_.secondaryLabel)
                        }
                        Text(mistake.conceptName ?? "no concept").font(.caption)
                            .foregroundStyle(Token.Color_.secondaryLabel)
                        Text(mistake.whenLabel).font(.caption)
                            .foregroundStyle(Token.Color_.secondaryLabel)
                        Spacer()
                        Button("Dismiss") { onDismiss(mistake.id) }
                            .buttonStyle(.link)
                    }
                }
                .padding(.vertical, Token.Space.xs)
                Divider()
            }

        }
    }
}
