import SwiftUI

struct BreadcrumbsView: View {
    let shareName: String
    let location: BrowserLocation
    let navigate: (Int?) -> Void

    var body: some View {
        HStack(spacing: 2) {
            Button {
                navigate(nil)
            } label: {
                Label(shareName, systemImage: "externaldrive.fill")
                    .labelStyle(.titleAndIcon)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .disabled(location == .root)

            ForEach(Array(location.components.enumerated()), id: \.offset) { index, component in
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                Button(component) {
                    navigate(index)
                }
                .buttonStyle(.plain)
                .lineLimit(1)
                .disabled(index == location.components.count - 1)
            }
        }
        .font(.callout)
        .frame(maxWidth: 440)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Current folder")
    }
}
