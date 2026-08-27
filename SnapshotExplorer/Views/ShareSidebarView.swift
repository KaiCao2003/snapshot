import SwiftUI

struct ShareSidebarView: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        VStack(spacing: 0) {
            sharesContent

            Divider()
            HStack(spacing: 8) {
                Button("Add Share", systemImage: "plus") {
                    model.chooseMountedShare()
                }
                .buttonStyle(.borderless)
                .help("Add a Mounted SMB Share")

                Spacer()

                Button("Discover Shares", systemImage: "arrow.clockwise") {
                    model.refreshMountedShares()
                }
                .buttonStyle(.borderless)
                .labelStyle(.iconOnly)
                .help("Discover Mounted Network Shares")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(footerBackground)
        }
        .navigationTitle("Shares")
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var sharesContent: some View {
        if model.shares.isEmpty {
            ContentUnavailableView {
                Label("No SMB Shares", systemImage: "externaldrive.badge.questionmark")
            } description: {
                Text("Connect a share in Finder, then add it here.")
            }
            .symbolRenderingMode(.hierarchical)
            .padding(16)
            .frame(maxHeight: .infinity)
        } else {
            List(selection: shareSelection) {
                Section("Mounted Shares") {
                    ForEach(model.shares) { share in
                        ShareRowContainer(model: model, share: share)
                            .tag(share.id)
                    }
                }
            }
            .listStyle(.sidebar)
        }
    }

    private var shareSelection: Binding<String?> {
        Binding(
            get: { model.selectedShareID },
            set: { model.selectShare($0) }
        )
    }

    private var footerBackground: AnyShapeStyle {
        reduceTransparency
            ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor))
            : AnyShapeStyle(.ultraThinMaterial)
    }
}

private struct ShareRowContainer: View {
    @ObservedObject var model: AppModel
    let share: AppModel.ConnectedShare

    var body: some View {
        ShareRow(share: share, isSelected: share.id == model.selectedShareID)
            .contextMenu {
                Button("Open in Finder") {
                    NSWorkspace.shared.open(share.mount.mountPoint)
                }
                Divider()
                Button("Remove from Sidebar") {
                    model.forgetShare(share.id)
                }
            }
    }
}

private struct ShareRow: View {
    let share: AppModel.ConnectedShare
    let isSelected: Bool

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(share.name)
                    .lineLimit(1)
                Text(share.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        } icon: {
            Image(systemName: "externaldrive.connected.to.line.below")
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(share.name), server \(share.detail)")
    }
}
