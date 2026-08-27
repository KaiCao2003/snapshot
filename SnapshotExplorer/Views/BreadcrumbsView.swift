import SwiftUI

struct BreadcrumbsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 2) {
            Button {
                model.navigateToBreadcrumb(nil)
            } label: {
                Label(model.currentShare?.name ?? "Share", systemImage: "externaldrive.fill")
                    .labelStyle(.titleAndIcon)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .disabled(model.location == .root)

            ForEach(Array(model.location.components.enumerated()), id: \.offset) { index, component in
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                Button(component) {
                    model.navigateToBreadcrumb(index)
                }
                .buttonStyle(.plain)
                .lineLimit(1)
                .disabled(index == model.location.components.count - 1)
            }
        }
        .font(.callout)
        .frame(maxWidth: 440)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Current folder")
    }
}
