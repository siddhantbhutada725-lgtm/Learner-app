import SwiftUI
import LearningCore
import DesignSystem

/// S19 — Onboarding / New Skill.
public struct NewSkillView: View {
    private let model: NewSkillModel
    @State private var description: String
    @State private var goal: String
    @State private var domainID: Int64?
    private let onGenerate: (String, String, Int64) -> Void
    private let onAccept: ([String]) -> Void
    private let onCancel: () -> Void
    private let onAuthorManually: () -> Void

    @State private var excluded: Set<String> = []

    public init(model: NewSkillModel,
                onGenerate: @escaping (String, String, Int64) -> Void,
                onAccept: @escaping ([String]) -> Void,
                onCancel: @escaping () -> Void,
                onAuthorManually: @escaping () -> Void) {
        self.model = model
        self._description = State(initialValue: model.description)
        self._goal = State(initialValue: model.goal)
        self._domainID = State(initialValue: model.domainID)
        self.onGenerate = onGenerate
        self.onAccept = onAccept
        self.onCancel = onCancel
        self.onAuthorManually = onAuthorManually
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Token.Space.lg) {
            switch model.step {
            case .describing:
                describing
            case .generating(let note):
                generating(note)
            case .reviewing(let review):
                reviewing(review)
            case .unavailable(let reason, let canAuthor):
                unavailable(reason, canAuthorManually: canAuthor)
            }
        }
        .padding(Token.Space.xl)
        .frame(maxWidth: 860, maxHeight: .infinity, alignment: .top)
        .navigationTitle("New skill")
    }

    // MARK: - Describe

    private var describing: some View {
        VStack(alignment: .leading, spacing: Token.Space.lg) {
            Text("What do you want to learn?").font(Token.Type_.title)

            TextField("e.g. Swift concurrency", text: $description, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...3)
                .font(.title3)
                .accessibilityIdentifier("new-skill-description")

            VStack(alignment: .leading, spacing: Token.Space.xs) {
                Text("What are you aiming at?").font(Token.Type_.sectionHeader)
                TextField("shipping production code · interview depth · understanding the runtime",
                          text: $goal)
                    .textFieldStyle(.roundedBorder)
                Text("Optional, and worth thirty seconds — it changes what gets proposed.")
                    .font(.caption)
                    .foregroundStyle(Token.Color_.secondaryLabel)
            }

            Picker("Domain", selection: $domainID) {
                Text("Choose…").tag(Int64?.none)
                ForEach(model.domains) { domain in
                    Text(domain.name).tag(Int64?.some(domain.id))
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: 320)
            .accessibilityIdentifier("new-skill-domain")

            HStack {
                Button("Cancel", action: onCancel)
                Spacer()
                Button("Generate concepts") {
                    if let domainID {
                        onGenerate(description, goal, domainID)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canGenerate)
                .accessibilityIdentifier("new-skill-generate")
            }
        }
    }

    private func generating(_ note: String) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.md) {
            Text("Working out the concepts").font(Token.Type_.title)
            ProgressView()
            Text(note).foregroundStyle(Token.Color_.secondaryLabel)
            Text("Nothing is saved until you've looked at it.")
                .font(.caption)
                .foregroundStyle(Token.Color_.secondaryLabel)
        }
    }

    // MARK: - Review

    private func reviewing(_ review: NewSkillModel.Review) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.md) {
            Text("Here's what I'd cover").font(Token.Type_.title)

            HStack(spacing: Token.Space.md) {
                Label("\(review.includedCount) concepts", systemImage: "circle.grid.2x2")
                Label("\(review.edgeCount) links", systemImage: "arrow.triangle.branch")
                Label("~\(review.totalMinutes / 60)h", systemImage: "clock")
            }
            .font(.caption)
            .foregroundStyle(Token.Color_.secondaryLabel)

            Label(review.provenance, systemImage: review.isDegraded ? "exclamationmark.triangle" : "sparkles")
                .font(.caption)
                .foregroundStyle(Token.Color_.secondaryLabel)

            if let summary = review.repairSummary {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: Token.Space.xs) {
                        ForEach(review.repairs, id: \.self) { repair in
                            Text("· \(repair)").font(.caption)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label(summary, systemImage: "wrench.adjustable").font(.callout)
                }
                .padding(Token.Space.sm)
                .background(Token.Color_.warningBackground,
                            in: .rect(cornerRadius: Token.Radius.control))
            }

            Text("Untick anything you already know or don't need. You can edit all of this later.")
                .font(.caption)
                .foregroundStyle(Token.Color_.secondaryLabel)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(review.concepts) { row in
                        conceptRow(row)
                        Divider()
                    }
                }
            }
            .frame(maxHeight: .infinity)

            HStack {
                Button("Start over", action: onCancel)
                Spacer()
                Button("Accept and place me") {
                    onAccept(review.concepts.map(\.name).filter { !excluded.contains($0) })
                }
                .buttonStyle(.borderedProminent)
                .disabled(excluded.count >= review.concepts.count)
            }
        }
    }

    private func conceptRow(_ row: NewSkillModel.Review.Row) -> some View {
        let isIncluded = !excluded.contains(row.id)
        return HStack(alignment: .top, spacing: Token.Space.sm) {
            Toggle(isOn: Binding(
                get: { isIncluded },
                set: { isOn in
                    if isOn { excluded.remove(row.id) } else { excluded.insert(row.id) }
                }
            )) { EmptyView() }
            .labelsHidden()
            .toggleStyle(.checkbox)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: Token.Space.sm) {
                    Text(row.name).font(.body.weight(.medium))
                    Text(row.difficulty.rawValue)
                        .font(.caption2)
                        .padding(.horizontal, Token.Space.xs)
                        .background(Token.Color_.controlBackground,
                                    in: .capsule)
                    Text("\(row.estimatedMinutes)m")
                        .font(.caption)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                        .monospacedDigit()
                }
                if let summary = row.summary {
                    Text(summary)
                        .font(.callout)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !row.prerequisites.isEmpty {
                    Text("after: \(row.prerequisites.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, Token.Space.sm)
        .opacity(isIncluded ? 1 : 0.45)
    }

    private func unavailable(_ reason: String, canAuthorManually: Bool) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.md) {
            ContentUnavailableView("Couldn't generate a graph",
                                   systemImage: "point.3.connected.trianglepath.dotted",
                                   description: Text(reason))
            if canAuthorManually {
                HStack {
                    Button("Cancel", action: onCancel)
                    Spacer()
                    Button("Try again") {
                        guard let domainID else { return }
                        onGenerate(description, goal, domainID)
                    }
                    .disabled(!canGenerate)
                    Button("Build it by hand", action: onAuthorManually)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private var canGenerate: Bool {
        !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && domainID != nil
    }
}
