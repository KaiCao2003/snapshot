import SwiftUI

struct SnapshotTimelineView: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @State private var lastScrubbedID: String?

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                timelineCanvas(size: geometry.size)
                    .contentShape(Rectangle())
                    .gesture(scrubGesture(size: geometry.size))

                majorLabels(size: geometry.size)
                selectedLabel(size: geometry.size)

                if model.catalogState == .loading {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                        .position(x: geometry.size.width - 18, y: 13)
                        .accessibilityLabel("Finding versions")
                } else if case .failed = model.catalogState {
                    Button("Try Again", systemImage: "exclamationmark.arrow.triangle.2.circlepath") {
                        model.reloadSnapshots()
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.white)
                    .position(x: geometry.size.width - 18, y: 14)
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
            case .increment:
                model.stepSnapshot(older: false)
            case .decrement:
                model.stepSnapshot(older: true)
            @unknown default:
                break
            }
        }
        .animation(
            reduceMotion ? .easeOut(duration: 0.14) : .spring(response: 0.36, dampingFraction: 1),
            value: model.displayedSnapshot?.id
        )
    }

    private func timelineCanvas(size: CGSize) -> some View {
        Canvas { context, canvasSize in
            let railX = canvasSize.width - 18
            let top = topInset
            let bottom = canvasSize.height - bottomInset
            let count = model.snapshots.count
            let majorStride = max(1, Int(ceil(Double(max(count, 1)) / 6.0)))

            var rail = Path()
            rail.move(to: CGPoint(x: railX, y: top))
            rail.addLine(to: CGPoint(x: railX, y: bottom))
            context.stroke(rail, with: .color(.white.opacity(0.22)), lineWidth: 1)

            for (index, snapshot) in model.snapshots.enumerated() {
                let y = yPosition(forSnapshotAt: index, size: canvasSize)
                let isDisplayed = effectiveSnapshotID == snapshot.id
                let isPending = model.isChangingVersion && model.selectedSnapshotID == snapshot.id
                let isUnavailable = model.unavailableSnapshotIDs.contains(snapshot.id)
                let isMajor = index.isMultiple(of: majorStride) || index == count - 1
                let length: CGFloat = isDisplayed ? 40 : isPending ? 31 : isMajor ? 23 : 10
                let lineWidth: CGFloat = isDisplayed ? 2.5 : isPending ? 2 : 1

                var tick = Path()
                tick.move(to: CGPoint(x: railX - length, y: y))
                tick.addLine(to: CGPoint(x: railX, y: y))

                let color: Color
                if isDisplayed {
                    color = .red
                } else if isPending {
                    color = .white.opacity(0.66)
                } else if isUnavailable {
                    color = .white.opacity(0.13)
                } else {
                    color = .white.opacity(isMajor ? 0.72 : 0.42)
                }
                context.stroke(tick, with: .color(color), lineWidth: lineWidth)

                if isDisplayed && differentiateWithoutColor {
                    let marker = Path(ellipseIn: CGRect(x: railX - length - 7, y: y - 3, width: 6, height: 6))
                    context.fill(marker, with: .color(.white))
                }
            }

            let presentSelected = effectiveSnapshotID == nil
            var presentTick = Path()
            presentTick.move(to: CGPoint(x: railX - (presentSelected ? 40 : 24), y: bottom))
            presentTick.addLine(to: CGPoint(x: railX, y: bottom))
            context.stroke(
                presentTick,
                with: .color(presentSelected ? .red : .white.opacity(0.74)),
                lineWidth: presentSelected ? 2.5 : 1.5
            )
        }
        .accessibilityHidden(true)
    }

    private func majorLabels(size: CGSize) -> some View {
        let count = model.snapshots.count
        let stride = max(1, Int(ceil(Double(max(count, 1)) / 5.0)))

        return ZStack {
            Text("Now")
                .font(.caption2.weight(effectiveSnapshotID == nil ? .bold : .medium))
                .foregroundStyle(effectiveSnapshotID == nil ? .white : .white.opacity(0.7))
                .frame(width: max(34, size.width - 28), alignment: .trailing)
                .position(x: (size.width - 28) / 2, y: size.height - bottomInset - 10)

            ForEach(Array(model.snapshots.enumerated()), id: \.element.id) { index, snapshot in
                if index.isMultiple(of: stride) || index == count - 1 {
                    let y = yPosition(forSnapshotAt: index, size: size)
                    if abs(y - selectedY(size: size)) > 19 {
                        Text(compactDate(snapshot.date))
                            .font(.system(size: size.width < 88 ? 9 : 10, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.72))
                            .lineLimit(1)
                            .frame(width: max(34, size.width - 31), alignment: .trailing)
                            .position(x: (size.width - 31) / 2, y: y)
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func selectedLabel(size: CGSize) -> some View {
        if let snapshot = effectiveSnapshot,
           let index = model.snapshots.firstIndex(of: snapshot) {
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
            .frame(width: max(38, size.width - 33), alignment: .trailing)
            .position(
                x: (size.width - 33) / 2,
                y: yPosition(forSnapshotAt: index, size: size) - (size.width >= 88 ? 13 : 9)
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func scrubGesture(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                selectNearestSnapshot(to: value.location.y, size: size)
            }
            .onEnded { _ in
                let selectedID = lastScrubbedID
                lastScrubbedID = nil
                if selectedID == "present" {
                    model.selectSnapshot(id: nil)
                } else if let selectedID {
                    model.selectSnapshot(id: selectedID)
                }
            }
    }

    private func selectNearestSnapshot(to y: CGFloat, size: CGSize) {
        let bottom = size.height - bottomInset
        let top = topInset
        let count = model.snapshots.count

        guard count > 0, y < bottom - 8 else {
            if lastScrubbedID != "present" {
                lastScrubbedID = "present"
            }
            return
        }

        let normalized = min(max((bottom - y) / max(bottom - top, 1), 0), 1)
        let rawIndex = Int(round(normalized * CGFloat(count))) - 1
        let index = min(max(rawIndex, 0), count - 1)
        guard let available = nearestAvailableIndex(to: index) else { return }
        let id = model.snapshots[available].id
        guard lastScrubbedID != id else { return }
        lastScrubbedID = id
    }

    private func nearestAvailableIndex(to index: Int) -> Int? {
        guard model.snapshots.indices.contains(index) else { return nil }
        if !model.unavailableSnapshotIDs.contains(model.snapshots[index].id) { return index }

        for distance in 1..<model.snapshots.count {
            let newer = index - distance
            if model.snapshots.indices.contains(newer),
               !model.unavailableSnapshotIDs.contains(model.snapshots[newer].id) {
                return newer
            }
            let older = index + distance
            if model.snapshots.indices.contains(older),
               !model.unavailableSnapshotIDs.contains(model.snapshots[older].id) {
                return older
            }
        }
        return nil
    }

    private func yPosition(forSnapshotAt index: Int, size: CGSize) -> CGFloat {
        let count = max(model.snapshots.count, 1)
        let bottom = size.height - bottomInset
        let span = max(bottom - topInset, 1)
        return bottom - CGFloat(index + 1) / CGFloat(count) * span
    }

    private func selectedY(size: CGSize) -> CGFloat {
        guard let snapshot = effectiveSnapshot,
              let index = model.snapshots.firstIndex(of: snapshot) else {
            return size.height - bottomInset
        }
        return yPosition(forSnapshotAt: index, size: size)
    }

    private func compactDate(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day())
    }

    private var accessibilityValue: String {
        let selected = model.displayedSnapshot?.date.formatted(date: .complete, time: .standard) ?? "Now"
        return "\(model.snapshots.count) versions, \(selected)"
    }

    private var effectiveSnapshotID: String? {
        guard let lastScrubbedID else { return model.displayedSnapshot?.id }
        return lastScrubbedID == "present" ? nil : lastScrubbedID
    }

    private var effectiveSnapshot: SnapshotDescriptor? {
        guard let effectiveSnapshotID else { return nil }
        return model.snapshots.first { $0.id == effectiveSnapshotID }
    }

    private var topInset: CGFloat { 25 }
    private var bottomInset: CGFloat { 30 }
}
