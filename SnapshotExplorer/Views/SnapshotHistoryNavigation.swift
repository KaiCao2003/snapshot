import SwiftUI

struct SnapshotHistoryNavigation: View {
    @ObservedObject var model: AppModel
    let current: SnapshotFinderPage
    let layout: TimeMachineStageLayout
    let onRequestExit: () -> Void
    @State private var scrubPosition: CGFloat?
    @State private var hoveredWindow: String?
    @State private var departedPage: SnapshotFinderPage?
    @State private var lastSelection: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let displayed = model.timelinePosition(of: current.version) ?? -1
        let selection = model.selectedTimelinePosition.map { CGFloat($0) }
        let position = scrubPosition ?? selection
        let target = position ?? CGFloat(displayed)
        let rail = SnapshotTimelineGeometry(snapshotCount: model.snapshots.count, height: layout.timelineHeight)

        ZStack {
            windowStack(target: target, displayed: displayed)
            SnapshotTimelineView(
                model: model, position: position,
                onScrub: { y in scrubPosition = y.map { rail.position(at: $0) } },
                onSelect: { y in
                    let index = rail.snapshotIndex(at: y)
                    model.selectSnapshot(id: index.map { model.snapshots[$0].id })
                    scrubPosition = nil
                }
            )
            .frame(width: layout.timelineWidth, height: layout.timelineHeight)
            .position(x: layout.timelineCenterX, y: layout.timelineCenterY)
            .zIndex(1)
        }
        .onChange(of: model.selectedTimelinePosition) { old, _ in lastSelection = old }
        // Published delivers the new date before the model replaces the old rows.
        .onReceive(model.$displayedSnapshot.removeDuplicates()) { next in
            if next != model.displayedSnapshot { departedPage = SnapshotFinderPage(model) }
        }
    }

    private func layers(target: CGFloat, displayed: Int) -> [HistoryLayer] {
        let count = model.snapshots.count
        let target = min(count, max(0, Int(target.rounded(.down))))
        func neighbors(of position: Int) -> ClosedRange<Int> {
            max(0, position - 1)...min(count, position + layout.visibleDepth + 1)
        }
        var positions = Set(neighbors(of: target))
        positions.formUnion(neighbors(of: displayed))
        if let lastSelection { positions.insert(min(count, max(0, lastSelection))) }
        if let departedPage, let index = model.timelinePosition(of: departedPage.version) {
            positions.insert(index)
        }
        var layers = positions.sorted().map { position in
            HistoryLayer(version: position == 0 ? nil : model.snapshots[position - 1], position: position)
        }
        if let displayed = model.displayedSnapshot, model.timelinePosition(of: displayed) == nil {
            layers.append(HistoryLayer(version: displayed, position: -1))
        }
        return layers
    }

    private func windowStack(target: CGFloat, displayed: Int) -> some View {
        let animates = !reduceMotion && scrubPosition == nil
        let previous = departedPage.flatMap { $0.showsSameFolderAndFilter(as: current) ? $0 : nil }
        let pending = model.isChangingVersion ? SnapshotFinderPage(model, loadingSelection: true) : nil
        return ZStack {
            ForEach(layers(target: target, displayed: displayed)) { layer in
                let isFront = layer.position == Int(target.rounded()) && scrubPosition == nil
                let isLive = isFront && layer.version == current.version && pending == nil
                let page = if layer.version == current.version { current }
                    else if let pending, pending.version == layer.version { pending }
                    else { previous.flatMap { $0.version == layer.version ? $0 : nil } }
                // The selected date owns the camera. SMB completion updates only this card's contents.
                let depth = min(CGFloat(layout.visibleDepth + 1), max(-1, CGFloat(layer.position) - target))
                ZStack {
                    if let page {
                        SnapshotFinderWindow(
                            model: model, page: page, isLive: isLive,
                            selection: isLive ? $model.selectedItemIDs : .constant(page.selectedItemIDs),
                            sortOrder: isLive ? $model.sortOrder : .constant(page.sortOrder),
                            search: isFront ? $model.searchText : .constant(page.searchText),
                            onRequestExit: onRequestExit
                        )
                        .allowsHitTesting(isFront)
                    } else {
                        SnapshotDateCover(version: layer.version, folder: current.location == .root
                                          ? current.shareName : current.location.displayName)
                            .equatable()
                    }
                    if !isFront {
                        Rectangle()
                            .fill(.clear)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                hoveredWindow = nil
                                model.selectSnapshot(id: layer.version?.id)
                            }
                            .onHover { inside in
                                if inside { hoveredWindow = layer.version?.id }
                                else if hoveredWindow == layer.version?.id { hoveredWindow = nil }
                            }
                    }
                }
                // Table selection, scrolling and text layout use their normal transactions.
                // Only the outside of the window participates in the depth animation.
                .transaction { $0.animation = nil }
                .frame(width: layout.windowWidth, height: layout.windowHeight)
                .background {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color(nsColor: .windowBackgroundColor))
                        .shadow(color: .black.opacity(0.32), radius: 10, y: 6)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(.black.opacity(0.075 * Double(max(0, depth))))
                        .allowsHitTesting(false)
                }
                .modifier(SnapshotWindowProjection(depth: depth, layout: layout))
                .opacity(max(0, min(1, (1 + depth) / 0.6, CGFloat(layout.visibleDepth + 1) - depth)))
                .position(x: layout.windowCenterX, y: layout.windowCenterY)
                .zIndex(-Double(layer.position))
                .allowsHitTesting(isFront || (depth > 0 && depth <= CGFloat(layout.visibleDepth)))
                .accessibilityHidden(!isFront)
                .transition(isFront ? .asymmetric(insertion: .modifier(
                    active: SnapshotWindowProjection(depth: layer.position >= (lastSelection ?? displayed) ? 1 : -1, layout: layout),
                    identity: SnapshotWindowProjection(depth: 0, layout: layout)
                ), removal: .identity) : .identity)
            }

            if let hoveredWindow, scrubPosition == nil,
               let index = model.selectedTimelinePosition,
               let version = model.snapshots[index..<min(model.snapshots.count, index + layout.visibleDepth)].first(where: { $0.id == hoveredWindow }) {
                let scale = layout.scale(at: CGFloat(min(layout.visibleDepth, model.snapshots.count - index)))
                Text(version.date.formatted(date: .abbreviated, time: .standard))
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .position(x: layout.windowCenterX, y: layout.projectedCenterY(scale: scale) - layout.windowHeight * scale / 2 - 12)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .zIndex(2)
            }
        }
        .animation(animates ? .timingCurve(0.20, 0.78, 0.30, 1, duration: 0.18) : nil,
                   value: target)
        .transaction { transaction in
            if !animates {
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }
    }
}

private struct HistoryLayer: Identifiable {
    let version: SnapshotDescriptor?
    let position: Int
    var id: SnapshotDescriptor? { version }
}

private nonisolated struct SnapshotWindowProjection: GeometryEffect {
    var depth: CGFloat
    let layout: TimeMachineStageLayout

    var animatableData: CGFloat {
        get { depth }
        set { depth = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        let depth = layout.staggeredDepth(depth)
        let near = max(0, -depth)
        let scale = depth < 0 ? 1 + 0.18 * near : layout.scale(at: depth)
        let travel = depth < 0
            ? layout.windowHeight * 0.82 * near * near
            : layout.projectedCenterY(scale: scale) - layout.windowCenterY
        return ProjectionTransform(CGAffineTransform(
            a: scale, b: 0, c: 0, d: scale,
            tx: size.width * (1 - scale) / 2,
            ty: size.height * (1 - scale) / 2 + travel
        ))
    }
}

private struct SnapshotDateCover: View, Equatable {
    let version: SnapshotDescriptor?
    let folder: String

    var body: some View {
        let date = version?.date.formatted(date: .abbreviated, time: .standard) ?? "Present"
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color(nsColor: .windowBackgroundColor))
            .overlay(alignment: .top) {
                Text(date)
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .padding(.top, 2)
            }
            .overlay {
                VStack(spacing: 8) {
                    Image(systemName: "folder").font(.title2)
                    Text(folder).font(.headline)
                    Text(date).font(.callout.monospacedDigit())
                }
                .foregroundStyle(.secondary)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.separator)
            }
    }
}

struct TimeMachineStageLayout {
    let size: CGSize

    var timelineWidth: CGFloat { size.width < 1_020 ? 72 : 104 }
    var timelineHeight: CGFloat { max(430, size.height - 58) }
    var timelineCenterX: CGFloat { size.width - timelineWidth / 2 - 6 }
    var timelineCenterY: CGFloat { size.height / 2 + 7 }

    var windowWidth: CGFloat {
        // Native full-screen windows can report the display's full backing
        // width. An absolute 920-point ceiling made the browser look tiny on
        // Retina screens, so keep its size proportional to the stage.
        max(680, min(size.width * 0.72, size.width - timelineWidth - 148))
    }

    var windowHeight: CGFloat {
        max(420, min(size.height * 0.72, size.height - 170))
    }

    var windowCenterX: CGFloat {
        size.width / 2
    }

    var windowCenterY: CGFloat { size.height / 2 }
    var windowTop: CGFloat { windowCenterY - windowHeight / 2 }
    var vanishingY: CGFloat { windowTop - min(210, windowTop * 1.5) }
    var arrowCenterX: CGFloat { windowCenterX + windowWidth / 2 + 29 }
    var actionCenterY: CGFloat { min(size.height - 27, windowTop + windowHeight + 37) }
    var visibleDepth: Int { size.height < 640 ? 4 : 5 }

    func staggeredDepth(_ depth: CGFloat) -> CGFloat {
        guard depth > 0 else { return max(-1, depth) }
        let depth = min(depth, CGFloat(visibleDepth + 1))
        let band = floor(depth)
        let fraction = depth - band
        // Lead with the front window going older and the back window going newer.
        // The phase offset and its slope vanish at each tick so a long drag flows through it.
        let phase = min(1, band / CGFloat(visibleDepth - 1)) - 0.5
        let wave = sin(.pi * fraction)
        return depth + 0.24 * phase * wave * wave
    }

    func scale(at depth: CGFloat) -> CGFloat {
        pow(0.90, depth)
    }

    func projectedCenterY(scale: CGFloat) -> CGFloat {
        vanishingY + (windowCenterY - vanishingY) * scale
    }
}
