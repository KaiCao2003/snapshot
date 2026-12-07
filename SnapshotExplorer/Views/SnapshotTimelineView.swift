import SwiftUI

struct SnapshotTimelineView: View {
    @ObservedObject var model: AppModel
    let position: CGFloat?
    let onScrub: (CGFloat?) -> Void
    let onSelect: (CGFloat) -> Void
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let rail = SnapshotTimelineGeometry(snapshotCount: model.snapshots.count, height: size.height)
            let selectedY = position.map { rail.yPosition(for: $0) }
            ZStack {
                TimelineTicks(count: model.snapshots.count)
                    .equatable()
                    .allowsHitTesting(false)

                majorLabels(size: size, rail: rail, selectedY: selectedY)

                if let position, let selectedY {
                    let tick = Int(position.rounded())
                    Path { path in
                        path.move(to: CGPoint(x: size.width - 58, y: selectedY))
                        path.addLine(to: CGPoint(x: size.width - 18, y: selectedY))
                    }
                    .stroke(.red, lineWidth: 2.5)
                    .allowsHitTesting(false)

                    if differentiateWithoutColor {
                        Circle()
                            .fill(.white)
                            .frame(width: 6, height: 6)
                            .position(x: size.width - 63, y: selectedY)
                            .allowsHitTesting(false)
                    }

                    if model.snapshots.indices.contains(tick - 1) {
                        selectedLabel(for: model.snapshots[tick - 1], size: size, y: selectedY)
                    }
                }

                TimelineScrubber(onScrub: onScrub, onSelect: onSelect)
                    .frame(width: size.width, height: size.height)

                if model.catalogState == .loading {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                        .position(x: size.width - 18, y: 13)
                        .accessibilityLabel("Finding versions")
                } else if case .failed = model.catalogState {
                    Button("Try Again", systemImage: "exclamationmark.arrow.triangle.2.circlepath") {
                        model.reloadSnapshots()
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.white)
                    .position(x: size.width - 18, y: 14)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Backup timeline")
        .accessibilityIdentifier("timeline")
        .accessibilityValue(accessibilityValue)
        .accessibilityHint("Adjust to move through previous versions")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: model.stepSnapshot(older: false)
            case .decrement: model.stepSnapshot(older: true)
            @unknown default: break
            }
        }
    }

    private func majorLabels(size: CGSize, rail: SnapshotTimelineGeometry, selectedY: CGFloat?) -> some View {
        let nowSelected = position?.rounded() == 0
        let labelWidth = size.width - 18 - rail.majorTickLength(forWidth: size.width) - 4
        return ZStack {
            Text("Now")
                .font(.caption2.weight(nowSelected ? .bold : .medium))
                .foregroundStyle(.white.opacity(nowSelected ? 1 : 0.7))
                .frame(width: size.width - 28, alignment: .trailing)
                .position(x: (size.width - 28) / 2, y: rail.bottom + 10)

            ForEach(rail.labelIndices, id: \.self) { index in
                let y = rail.yPosition(forSnapshotAt: index)
                let clearance = selectedY.map { abs(y - $0) } ?? .infinity
                if clearance > 22 && rail.bottom - y > 20 {
                    Text(model.snapshots[index].date.formatted(.dateTime.month(.abbreviated).day()))
                        .font(.system(size: size.width < 88 ? 9 : 10, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                        .frame(width: labelWidth, alignment: .trailing)
                        .position(x: labelWidth / 2, y: y)
                        .allowsHitTesting(false)
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func selectedLabel(for snapshot: SnapshotDescriptor, size: CGSize, y: CGFloat) -> some View {
        VStack(alignment: .trailing, spacing: 0) {
            Text(snapshot.date.formatted(.dateTime.month(.abbreviated).day()))
                .font(.caption2.weight(.bold))
            if size.width >= 88 {
                Text(snapshot.date.formatted(.dateTime.hour().minute()))
                    .font(.system(size: 9).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.72))
            }
        }
        .foregroundStyle(.white)
        .frame(width: size.width - 33, alignment: .trailing)
        .position(x: (size.width - 33) / 2, y: y - (size.width >= 88 ? 13 : 9))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var accessibilityValue: String {
        let count = "\(model.snapshots.count) versions"
        if model.isChangingVersion {
            return "\(count), \(model.requestedVersionTitle), loading files"
        }
        return "\(count), \(model.versionTitle)"
    }
}

private struct TimelineScrubber: NSViewRepresentable {
    let onScrub: (CGFloat?) -> Void
    let onSelect: (CGFloat) -> Void

    func makeNSView(context: Context) -> TrackingView { TrackingView() }
    func updateNSView(_ view: TrackingView, context: Context) {
        view.onScrub = onScrub
        view.onSelect = onSelect
    }

    final class TrackingView: NSView {
        var onScrub: (CGFloat?) -> Void = { _ in }
        var onSelect: (CGFloat) -> Void = { _ in }
        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) { onScrub(convert(event.locationInWindow, from: nil).y) }
        override func mouseDragged(with event: NSEvent) { onScrub(convert(event.locationInWindow, from: nil).y) }
        override func mouseUp(with event: NSEvent) { onSelect(convert(event.locationInWindow, from: nil).y) }
        override func cancelOperation(_ sender: Any?) { onScrub(nil) }
    }
}

private struct TimelineTicks: View, Equatable {
    let count: Int

    var body: some View {
        Canvas { context, size in
            let geometry = SnapshotTimelineGeometry(snapshotCount: count, height: size.height)
            let x = size.width - 18
            var rail = Path()
            rail.move(to: CGPoint(x: x, y: geometry.top))
            rail.addLine(to: CGPoint(x: x, y: geometry.bottom))
            context.stroke(rail, with: .color(.white.opacity(0.22)), lineWidth: 1)

            var major = Path()
            var minor = Path()
            let stride = max(1, (count + 5) / 6)
            for index in 0..<count {
                let y = geometry.yPosition(forSnapshotAt: index)
                if index.isMultiple(of: stride) || index == count - 1 {
                    major.move(to: CGPoint(x: x - geometry.majorTickLength(forWidth: size.width), y: y))
                    major.addLine(to: CGPoint(x: x, y: y))
                } else {
                    minor.move(to: CGPoint(x: x - 10, y: y))
                    minor.addLine(to: CGPoint(x: x, y: y))
                }
            }
            major.move(to: CGPoint(x: x - 24, y: geometry.bottom))
            major.addLine(to: CGPoint(x: x, y: geometry.bottom))
            context.stroke(major, with: .color(.white.opacity(0.72)), lineWidth: 1)
            context.stroke(minor, with: .color(.white.opacity(0.42)), lineWidth: 1)
        }
    }
}

/// Drawing and hit testing share the same spacing, including the Present tick.
struct SnapshotTimelineGeometry {
    let snapshotCount: Int
    let height: CGFloat

    var top: CGFloat { 25 }
    var bottom: CGFloat { height - 30 }
    private var spacing: CGFloat { max(bottom - top, 1) / CGFloat(max(snapshotCount, 1)) }

    func majorTickLength(forWidth width: CGFloat) -> CGFloat { width < 88 ? 14 : 23 }

    var labelIndices: [Int] {
        guard snapshotCount > 0 else { return [] }
        let step = max(1, (snapshotCount + 4) / 5)
        var indices = Array(stride(from: 0, to: snapshotCount, by: step))
        if indices.last != snapshotCount - 1 { indices.append(snapshotCount - 1) }
        return indices
    }

    func position(at y: CGFloat) -> CGFloat {
        min(CGFloat(snapshotCount), max(0, (bottom - y) / spacing))
    }

    func yPosition(for position: CGFloat) -> CGFloat {
        bottom - position * spacing
    }

    func yPosition(forSnapshotAt index: Int) -> CGFloat {
        yPosition(for: CGFloat(index + 1))
    }

    func snapshotIndex(at y: CGFloat) -> Int? {
        let tick = Int(position(at: y).rounded())
        return tick == 0 ? nil : tick - 1
    }
}
