import SwiftUI

struct RecoveryConflictSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var review: AppModel.RecoveryReview

    init(model: AppModel, initialReview: AppModel.RecoveryReview) {
        self.model = model
        _review = State(initialValue: initialReview)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    destinationSummary
                    if review.preflight.conflicts.isEmpty {
                        noConflicts
                    } else {
                        conflictReview
                    }
                }
                .padding(22)
            }
            Divider()
            footer
        }
        .frame(minWidth: 650, idealWidth: 720, minHeight: 440, idealHeight: 560)
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "arrow.counterclockwise.circle.fill")
                .font(.system(size: 32))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Review Recovery")
                    .font(.title2.weight(.semibold))
                Text("Nothing is copied until you confirm these choices.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(22)
    }

    private var destinationSummary: some View {
        GroupBox {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 9) {
                GridRow {
                    Text("Destination")
                        .foregroundStyle(.secondary)
                    Text(destinationURL.path(percentEncoded: false))
                        .textSelection(.enabled)
                        .lineLimit(2)
                }
                GridRow {
                    Text("Items")
                        .foregroundStyle(.secondary)
                    Text("\(review.preflight.metrics.itemCount)")
                        .monospacedDigit()
                }
                GridRow {
                    Text("Total size")
                        .foregroundStyle(.secondary)
                    Text(ByteCountFormatter.string(
                        fromByteCount: review.preflight.metrics.byteCount,
                        countStyle: .file
                    ))
                    .monospacedDigit()
                }
            }
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        } label: {
            Label(destinationLabel, systemImage: destinationIcon)
        }
    }

    private var noConflicts: some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.title3)
            VStack(alignment: .leading, spacing: 3) {
                Text("No name conflicts found")
                    .font(.headline)
                Text("The selected items can be recovered without replacing existing items.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var conflictReview: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Resolve Name Conflicts")
                        .font(.headline)
                    Text("Folders are never merged. Replace is available only for files and packages.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !commonChoices.isEmpty {
                    Menu("Apply to All") {
                        ForEach(commonChoices, id: \.self) { choice in
                            Button(choice.displayName) { apply(choice) }
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }

            VStack(spacing: 0) {
                ForEach(Array(review.preflight.conflicts.enumerated()), id: \.element.id) { index, conflict in
                    conflictRow(conflict)
                    if index != review.preflight.conflicts.count - 1 { Divider() }
                }
            }
            .background(.background.opacity(0.55), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5))
            }
        }
    }

    private func conflictRow(_ conflict: RecoveryConflict) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon(for: conflict.sourceKind))
                .font(.title3)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.secondary)
                .frame(width: 26)

            VStack(alignment: .leading, spacing: 3) {
                Text(conflict.sourceURL.lastPathComponent)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Text(conflictDescription(conflict))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 12)

            Picker("Action", selection: choiceBinding(for: conflict)) {
                ForEach(orderedChoices(for: conflict), id: \.self) { choice in
                    Text(choice.displayName).tag(choice)
                }
            }
            .labelsHidden()
            .frame(width: 118)
            .accessibilityLabel("Action for \(conflict.sourceURL.lastPathComponent)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var footer: some View {
        HStack {
            if unresolvedCount > 0 {
                Label("Choose an action for \(unresolvedCount) item\(unresolvedCount == 1 ? "" : "s")", systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if review.preflight.conflicts.contains(where: { review.choices[$0.id] == .replace }) {
                Label("Replace overwrites the existing item", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Spacer()

            Button("Cancel", role: .cancel) {
                model.cancelRecoveryReview()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)

            Button("Recover \(review.preflight.request.items.count) Item\(review.preflight.request.items.count == 1 ? "" : "s")") {
                model.commitRecovery(review)
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(unresolvedCount > 0)
        }
        .padding(16)
    }

    private var destinationURL: URL {
        review.preflight.request.destination.rootURL
    }

    private var destinationLabel: String {
        switch review.preflight.request.destination {
        case .copyTo:
            "Copy into folder"
        case .restoreOriginal:
            "Restore to original location"
        }
    }

    private var destinationIcon: String {
        switch review.preflight.request.destination {
        case .copyTo: "folder"
        case .restoreOriginal: "arrow.uturn.backward.circle"
        }
    }

    private var unresolvedCount: Int {
        review.preflight.conflicts.filter { review.choices[$0.id] == nil }.count
    }

    private var commonChoices: [RecoveryConflictChoice] {
        guard var common = review.preflight.conflicts.first?.allowedChoices else { return [] }
        for conflict in review.preflight.conflicts.dropFirst() {
            common.formIntersection(conflict.allowedChoices)
        }
        return RecoveryConflictChoice.allCases.filter(common.contains)
    }

    private func choiceBinding(for conflict: RecoveryConflict) -> Binding<RecoveryConflictChoice> {
        Binding(
            get: { review.choices[conflict.id] ?? orderedChoices(for: conflict).first ?? .skip },
            set: { review.choices[conflict.id] = $0 }
        )
    }

    private func orderedChoices(for conflict: RecoveryConflict) -> [RecoveryConflictChoice] {
        RecoveryConflictChoice.allCases.filter(conflict.allowedChoices.contains)
    }

    private func apply(_ choice: RecoveryConflictChoice) {
        review.applyToAll = choice
        for conflict in review.preflight.conflicts where conflict.allowedChoices.contains(choice) {
            review.choices[conflict.id] = choice
        }
    }

    private func conflictDescription(_ conflict: RecoveryConflict) -> String {
        if conflict.reason == .duplicateRequestDestination {
            return "Another selected item has the same destination name."
        }
        let destinationKind = conflict.destinationKind?.displayName.lowercased() ?? "item"
        return "A \(destinationKind) with this name already exists."
    }

    private func icon(for kind: RecoveryFileKind) -> String {
        switch kind {
        case .directory: "folder.fill"
        case .package: "shippingbox.fill"
        case .regularFile: "doc.fill"
        case .symbolicLink: "arrow.triangle.turn.up.right.diamond.fill"
        case .other: "questionmark.square.fill"
        }
    }
}

private extension RecoveryConflictChoice {
    var displayName: String {
        switch self {
        case .keepBoth: "Keep Both"
        case .replace: "Replace"
        case .skip: "Skip"
        }
    }
}
