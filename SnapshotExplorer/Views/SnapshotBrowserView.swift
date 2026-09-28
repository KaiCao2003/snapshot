import AppKit
import SwiftUI

struct SnapshotBrowserView: View {
    @ObservedObject var model: AppModel
    let onRequestExit: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var deckTravel: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            let layout = TimeMachineStageLayout(size: geometry.size)

            ZStack {
                TimeMachineBackdrop()
                    .ignoresSafeArea()

                snapshotTunnel(layout: layout, travel: reduceMotion ? 0 : deckTravel)

                finderWindow
                    .frame(width: layout.windowWidth, height: layout.windowHeight)
                    .scaleEffect(reduceMotion ? 1 : 1 + deckTravel * 0.028)
                    .offset(y: reduceMotion ? 0 : deckTravel * 24)
                    .opacity(model.isChangingVersion ? 0.82 : 1)
                    .position(x: layout.windowCenterX, y: layout.windowCenterY)
                    .animation(stageAnimation, value: deckTravel)
                    .animation(.easeOut(duration: 0.16), value: model.isChangingVersion)
                    .zIndex(20)

                VersionArrowControls(model: model)
                    .position(x: layout.arrowCenterX, y: layout.windowCenterY)
                    .zIndex(30)

                SnapshotTimelineView(model: model)
                    .frame(width: layout.timelineWidth, height: layout.timelineHeight)
                    .position(x: layout.timelineCenterX, y: layout.timelineCenterY)
                    .zIndex(30)

                TimeMachineSceneHeader(model: model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.top, 18)
                    .padding(.leading, 20)
                    .zIndex(40)

                StageActionBar(model: model, onRequestExit: onRequestExit)
                    .frame(width: layout.windowWidth)
                    .position(x: layout.windowCenterX, y: layout.actionCenterY)
                    .zIndex(40)
            }
            .clipped()
            .contentShape(Rectangle())
        }
        .background(Color.black)
        .onChange(of: model.selectedSnapshotID) { _, targetID in
            updateDeckTravel(to: targetID)
        }
        .onChange(of: model.displayedSnapshot?.id) { _, _ in
            deckTravel = 0
        }
        .onChange(of: model.isChangingVersion) { _, isChanging in
            if !isChanging { deckTravel = 0 }
        }
    }

    @ViewBuilder
    private func snapshotTunnel(layout: TimeMachineStageLayout, travel: CGFloat) -> some View {
        ForEach(Array((1...layout.visibleDepth).reversed()), id: \.self) { depth in
            let effectiveDepth = max(0.22, CGFloat(depth) - travel * 0.72)
            let scale = layout.scale(at: effectiveDepth)
            HistoricalFinderWindow(
                snapshot: proxySnapshot(atDepth: depth),
                depth: depth
            )
            .frame(width: layout.windowWidth, height: layout.windowHeight)
            .scaleEffect(scale)
            .position(
                x: layout.projectedCenterX(scale: scale),
                y: layout.projectedCenterY(scale: scale)
            )
            .opacity(layout.opacity(at: effectiveDepth, reduceTransparency: reduceTransparency))
            .animation(stageAnimation, value: travel)
            .zIndex(Double(10 - depth))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private var stageAnimation: Animation {
        reduceMotion
            ? .easeOut(duration: 0.16)
            : .spring(response: 0.54, dampingFraction: 1, blendDuration: 0.08)
    }

    private func updateDeckTravel(to targetID: String?) {
        guard model.isChangingVersion else {
            deckTravel = 0
            return
        }
        let currentIndex = timelineIndex(for: model.displayedSnapshot?.id)
        let targetIndex = timelineIndex(for: targetID)
        let delta = targetIndex - currentIndex
        guard delta != 0 else {
            deckTravel = 0
            return
        }
        let magnitude = min(CGFloat(abs(delta)), 4)
        let distance = 1 + (magnitude - 1) * 0.12
        deckTravel = (delta > 0 ? 1 : -1) * distance
    }

    private func timelineIndex(for snapshotID: String?) -> Int {
        guard let snapshotID,
              let index = model.snapshots.firstIndex(where: { $0.id == snapshotID }) else { return 0 }
        return index + 1
    }

    private func proxySnapshot(atDepth depth: Int) -> SnapshotDescriptor? {
        let firstOlderIndex: Int
        if let displayedSnapshot = model.displayedSnapshot,
           let selectedIndex = model.snapshots.firstIndex(of: displayedSnapshot) {
            firstOlderIndex = selectedIndex + 1
        } else {
            firstOlderIndex = 0
        }

        let index = firstOlderIndex + depth - 1
        guard model.snapshots.indices.contains(index) else { return nil }
        return model.snapshots[index]
    }

    private var finderWindow: some View {
        VStack(spacing: 0) {
            FinderToolbar(model: model, onRequestExit: onRequestExit)
            Divider()

            GeometryReader { geometry in
                HStack(spacing: 0) {
                    FinderSidebar(model: model)
                        .frame(width: geometry.size.width < 760 ? 126 : 154)
                    Divider()
                    browserContent
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    contrast == .increased ? Color.white.opacity(0.9) : Color.white.opacity(0.28),
                    lineWidth: contrast == .increased ? 2 : 1
                )
        }
        .shadow(color: .black.opacity(0.5), radius: 30, y: 16)
    }

    @ViewBuilder
    private var browserContent: some View {
        VStack(spacing: 0) {
            if case .failed(let issue) = model.catalogState {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Label(issue.title, systemImage: "exclamationmark.triangle")
                            .font(.callout.weight(.semibold))
                        Spacer(minLength: 8)
                        Button("Retry Previous Versions") { model.reloadSnapshots() }
                            .accessibilityIdentifier("versions.retry")
                    }
                    Text(issue.message)
                    if let suggestion = issue.recoverySuggestion {
                        Text(suggestion)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.orange.opacity(0.11))
            }

            if model.isChangingVersion {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Opening \(model.requestedVersionTitle)…")
                            .fontWeight(.medium)
                        Text("Currently showing \(model.versionTitle).")
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button("Cancel Opening") { model.cancelVersionChange() }
                        .accessibilityIdentifier("versions.cancel-opening")
                }
                .font(.callout)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.accentColor.opacity(0.08))
            }

            if let notice = model.versionNotice {
                HStack(spacing: 9) {
                    Image(systemName: "folder.badge.questionmark")
                    Text(notice)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Button("Dismiss", systemImage: "xmark") {
                        model.dismissVersionNotice()
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.11))
            }

            if let message = model.missingLocationMessage {
                Label(message, systemImage: "clock.badge.exclamationmark")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.08))
            }

            switch model.contentState {
            case .noShare:
                EmptyView()
            case .loading:
                ProgressView("Reading folder…")
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let issue):
                ContentUnavailableView {
                    Label(issue.title, systemImage: "exclamationmark.triangle")
                } description: {
                    Text(issue.message)
                } actions: {
                    Button("Try Again") { model.refreshFolder() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready where model.visibleItems.isEmpty && (model.isLoadingDirectory || model.isUpdatingVisibleItems):
                ProgressView(model.searchText.isEmpty ? "Reading folder…" : "Finding matching items…")
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready where model.visibleItems.isEmpty && !model.searchText.isEmpty:
                ContentUnavailableView {
                    Label("No Matching Items", systemImage: "magnifyingglass")
                } description: {
                    Text("No names or file kinds match “\(model.searchText)” in this folder.")
                } actions: {
                    Button("Clear Search") { model.searchText = "" }
                }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready where model.visibleItems.isEmpty:
                ContentUnavailableView {
                    Label("This Folder Is Empty", systemImage: "folder")
                } description: {
                    Text(model.showsHiddenFiles ? "There are no items in this folder." : "There are no visible items in this folder.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready:
                fileTable
            }

            if model.contentState == .ready {
                Divider()
                HStack(spacing: 8) {
                    if model.isLoadingDirectory || model.isUpdatingVisibleItems {
                        ProgressView()
                            .controlSize(.mini)
                            .accessibilityLabel("Updating file list")
                    }
                    Text(model.directoryCountDescription)
                    if model.isLoadingDirectory { Text("· Loading…") }
                    Spacer(minLength: 0)
                    if !model.selectedItemIDs.isEmpty {
                        Text("\(model.selectedItemIDs.count.formatted()) selected")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .padding(.horizontal, 12)
                .frame(height: 28)
                .accessibilityIdentifier("browser.status")
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var fileTable: some View {
        Table(model.visibleItems, selection: $model.selectedItemIDs, sortOrder: $model.sortOrder) {
            TableColumn("Name", value: \.name) { item in
                HStack(spacing: 8) {
                    Image(systemName: item.iconSymbolName)
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(item.isDirectory ? Color.accentColor : Color.secondary)
                        .frame(width: 19, height: 19)
                        .accessibilityHidden(true)
                    Text(item.name)
                        .lineLimit(1)
                    if item.isSymbolicLink {
                        Image(systemName: "arrow.turn.up.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .accessibilityLabel("Symbolic link")
                    }
                }
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
                .accessibilityHint(item.isDirectory ? "Double-click to open" : "Use Show in Finder to access this file")
                .accessibilityIdentifier("browser.item.\(item.relativePath)")
            }
            .width(min: 180, ideal: 310)

            TableColumn("Kind", value: \.kindDescription) { item in
                Text(item.kindDescription)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .width(min: 82, ideal: 120, max: 180)

            TableColumn("Modified", value: \.modifiedAt) { item in
                Text(modificationText(item.modifiedAt))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .width(min: 108, ideal: 138, max: 175)

            TableColumn("Size", value: \.byteSize) { item in
                Text(item.sizeDescription)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 60, ideal: 80, max: 110)
        }
        .contextMenu(forSelectionType: BrowserItem.ID.self) { ids in
            if let item = model.items.first(where: { ids.contains($0.id) }) {
                itemContextMenu(item)
            }
        } primaryAction: { ids in
            if ids.count == 1, let item = model.items.first(where: { ids.contains($0.id) }) {
                model.open(item)
            }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .id(model.location)
        .id(model.displayedSnapshot?.id)
        .accessibilityLabel("Files in \(model.location.displayName)")
    }

    @ViewBuilder
    private func itemContextMenu(_ item: BrowserItem) -> some View {
        let contextItems = model.selectedItemIDs.contains(item.id) ? model.selectedItems : [item]
        if item.isDirectory && !item.isSymbolicLink {
            Button("Open") { model.open(item) }
        }
        Button("Show in Finder") { model.showInFinder(contextItems) }
        Divider()
        Button("Copy To…") { model.beginCopyTo(contextItems) }
            .disabled(!model.canStartRecovery)
        Button("Restore to Original Location…") {
            model.beginRestoreToOriginalLocation(contextItems)
        }
        .disabled(!model.canStartRecovery)
    }

    private func modificationText(_ date: Date) -> String {
        date == .distantPast ? "--" : date.formatted(date: .numeric, time: .shortened)
    }
}

private struct TimeMachineStageLayout {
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
    var vanishingX: CGFloat { windowCenterX }
    var vanishingY: CGFloat { windowTop - 165 }
    var arrowCenterX: CGFloat { windowCenterX + windowWidth / 2 + 29 }
    var actionCenterY: CGFloat { min(size.height - 27, windowTop + windowHeight + 37) }
    // Only the five visible shells exist in the SwiftUI tree. The catalog can
    // contain hundreds of dates without creating hundreds of Finder views.
    var visibleDepth: Int { size.height < 640 ? 4 : 5 }

    func scale(at depth: CGFloat) -> CGFloat {
        pow(0.92, depth)
    }

    func projectedCenterX(scale: CGFloat) -> CGFloat {
        vanishingX + (windowCenterX - vanishingX) * scale
    }

    func projectedCenterY(scale: CGFloat) -> CGFloat {
        vanishingY + (windowCenterY - vanishingY) * scale
    }

    func opacity(at depth: CGFloat, reduceTransparency: Bool) -> Double {
        if reduceTransparency { return max(0.34, 0.9 - Double(depth) * 0.07) }
        return max(0.18, 0.92 - Double(depth) * 0.085)
    }
}

private struct FinderToolbar: View {
    @ObservedObject var model: AppModel
    let onRequestExit: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        HStack(spacing: 10) {
            Button("Close History", systemImage: "xmark.circle") { onRequestExit() }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(model.recoveryActivity.isBusy)
                .help("Return to shares")
                .accessibilityIdentifier("browser.close-history")
                .padding(.trailing, 3)

            HStack(spacing: 2) {
                Button("Back", systemImage: "chevron.left") { model.goBack() }
                    .disabled(!model.canGoBack)
                Button("Forward", systemImage: "chevron.right") { model.goForward() }
                    .disabled(!model.canGoForward)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)

            BreadcrumbsView(model: model)
                .frame(maxWidth: 340, alignment: .leading)

            Spacer(minLength: 8)

            if model.isChangingVersion {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Opening previous version")
            }

            if model.isHistorical {
                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("This historical version is read only")
                    .accessibilityLabel("Historical version, read only")
            }

            Button("Reload", systemImage: "arrow.clockwise") { model.refreshFolder() }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search this folder", text: $model.searchText)
                    .textFieldStyle(.plain)
                    .accessibilityLabel("Search this folder")
                    .accessibilityIdentifier("browser.search")
                if !model.searchText.isEmpty {
                    Button("Clear Search", systemImage: "xmark.circle.fill") {
                        model.searchText = ""
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Clear search")
                }
            }
            .padding(.horizontal, 9)
            .frame(width: 158, height: 28)
            .background(Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .padding(.horizontal, 14)
        .frame(height: 54)
        .background(
            reduceTransparency
                ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor))
                : AnyShapeStyle(.regularMaterial)
        )
    }
}

private struct TrafficLights: View {
    private let colors: [Color] = [
        Color(red: 1, green: 0.37, blue: 0.34),
        Color(red: 1, green: 0.74, blue: 0.18),
        Color(red: 0.18, green: 0.78, blue: 0.35)
    ]

    var body: some View {
        HStack(spacing: 7) {
            ForEach(Array(colors.enumerated()), id: \.offset) { _, color in
                Circle()
                    .fill(color)
                    .frame(width: 11, height: 11)
                    .overlay(Circle().strokeBorder(.black.opacity(0.12)))
            }
        }
        .accessibilityHidden(true)
    }
}

private struct FinderSidebar: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("SHARE")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 12)
                .padding(.top, 13)
                .padding(.bottom, 6)

            Button {
                model.navigate(to: .root)
            } label: {
                sidebarRow(
                    model.currentShare?.name ?? "Share",
                    icon: "externaldrive.fill",
                    selected: model.location == .root
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open share root")
            .accessibilityIdentifier("browser.share-root")

            Spacer()

            VStack(alignment: .leading, spacing: 3) {
                Text(model.isHistorical ? "VIEWING" : "NOW")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                Text(model.versionTitle)
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .lineLimit(2)
            }
            .padding(12)
        }
        .background(
            reduceTransparency
                ? AnyShapeStyle(Color(nsColor: .underPageBackgroundColor))
                : AnyShapeStyle(.thinMaterial)
        )
        .accessibilityElement(children: .contain)
    }

    private func sidebarRow(_ title: String, icon: String, selected: Bool) -> some View {
        Label(title, systemImage: icon)
            .font(.callout)
            .lineLimit(1)
            .foregroundStyle(selected ? Color.primary : .secondary)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .background(
                selected ? Color.accentColor.opacity(0.17) : .clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
    }
}

private struct HistoricalFinderWindow: View {
    let snapshot: SnapshotDescriptor?
    let depth: Int

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                TrafficLights()
                Image(systemName: "chevron.left")
                Image(systemName: "chevron.right")
                Spacer()
                Image(systemName: "folder.fill")
                    .foregroundStyle(Color.accentColor)
                Text(title)
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                Spacer()
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .frame(height: 52)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            HStack(spacing: 0) {
                proxySidebar
                .frame(width: 150)
                .background(Color(nsColor: .underPageBackgroundColor))

                Divider()
                proxyFileSurface
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.white.opacity(0.26))
        }
        .shadow(color: .black.opacity(0.34), radius: CGFloat(10 + depth), y: CGFloat(6 + depth))
    }

    private var proxySidebar: some View {
        Canvas { context, size in
            let lengths: [CGFloat] = [0.46, 0.72, 0.58, 0.66]
            for (index, length) in lengths.enumerated() {
                let y = CGFloat(21 + index * 27)
                let rect = CGRect(x: 15, y: y, width: (size.width - 30) * length, height: 8)
                context.fill(Path(roundedRect: rect, cornerRadius: 4), with: .color(.secondary.opacity(index == 0 ? 0.34 : 0.2)))
            }
        }
        .accessibilityHidden(true)
    }

    private var proxyFileSurface: some View {
        Canvas { context, size in
            let header = CGRect(x: 0, y: 0, width: size.width, height: 26)
            context.fill(Path(header), with: .color(.secondary.opacity(0.07)))
            for index in 1...9 {
                let y = CGFloat(index) * 30
                var line = Path()
                line.move(to: CGPoint(x: 0, y: y))
                line.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(line, with: .color(.secondary.opacity(0.09)), lineWidth: 1)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .accessibilityHidden(true)
    }

    private var title: String {
        guard let snapshot else { return "Earlier Version" }
        return snapshot.date.formatted(date: .abbreviated, time: .shortened)
    }
}

private struct VersionArrowControls: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        VStack(spacing: 7) {
            Button("Newer Version", systemImage: "chevron.up") {
                model.stepSnapshot(older: false)
            }
            .accessibilityIdentifier("timeline.newer")
            Button("Older Version", systemImage: "chevron.down") {
                model.stepSnapshot(older: true)
            }
            .accessibilityIdentifier("timeline.older")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(TimeArrowButtonStyle(isOpaque: reduceTransparency))
        .accessibilityElement(children: .contain)
    }
}

private struct TimeArrowButtonStyle: ButtonStyle {
    let isOpaque: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 31, height: 31)
            .background(
                isOpaque ? AnyShapeStyle(Color(white: 0.16)) : AnyShapeStyle(.ultraThinMaterial),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(.white.opacity(configuration.isPressed ? 0.5 : 0.25))
            }
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
    }
}

private struct TimeMachineSceneHeader: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(model.shares) { share in
                    Button {
                        model.selectShare(share.id)
                    } label: {
                        if share.id == model.selectedShareID {
                            Label(share.name, systemImage: "checkmark")
                        } else {
                            Text(share.name)
                        }
                    }
                }
                Divider()
                Button("Choose Another Share…") { model.chooseMountedShare() }
            } label: {
                Label(model.currentShare?.name ?? "Share", systemImage: "externaldrive.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.white)
            }
            .menuStyle(.borderlessButton)

            Menu {
                Button {
                    model.selectSnapshot(id: nil)
                } label: {
                    if model.selectedSnapshotID == nil {
                        Label("Present", systemImage: "checkmark")
                    } else {
                        Text("Present")
                    }
                }
                Divider()
                if model.catalogState == .loading {
                    Text("Finding previous versions…")
                } else if case .failed = model.catalogState {
                    Text("Previous versions unavailable")
                } else if model.snapshots.isEmpty {
                    Text("No previous versions returned by this share")
                }
                ForEach(model.snapshots) { snapshot in
                    let unavailable = model.unavailableSnapshotIDs.contains(snapshot.id)
                    Button {
                        model.selectSnapshot(id: snapshot.id)
                    } label: {
                        let title = snapshot.date.formatted(
                            .dateTime.year().month(.abbreviated).day().hour().minute().second().timeZone()
                        ) + (unavailable ? " — Unavailable for this folder" : "")
                        if snapshot.id == model.selectedSnapshotID {
                            Label(title, systemImage: "checkmark")
                        } else {
                            Text(title)
                        }
                    }
                    .disabled(unavailable)
                    .accessibilityIdentifier("versions.snapshot.\(snapshot.id)")
                }
            } label: {
                Label(
                    model.catalogState == .loading
                        ? "Finding Versions…"
                        : "Versions (\(model.snapshots.count.formatted()))",
                    systemImage: "clock.arrow.circlepath"
                )
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white)
            }
            .menuStyle(.borderlessButton)
            .accessibilityLabel("Choose Previous Version")
            .accessibilityIdentifier("versions.picker")

            Button("Refresh Versions", systemImage: "arrow.clockwise") {
                model.reloadSnapshots()
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .foregroundStyle(.white.opacity(0.86))
            .disabled(model.catalogState == .loading)
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(
            reduceTransparency ? AnyShapeStyle(Color(white: 0.12)) : AnyShapeStyle(.ultraThinMaterial),
            in: Capsule()
        )
        .overlay(Capsule().strokeBorder(.white.opacity(0.16)))
    }
}

private struct StageActionBar: View {
    @ObservedObject var model: AppModel
    let onRequestExit: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(model.recoveryActivity.isBusy ? "Stop" : "Cancel") {
                if model.recoveryActivity.isBusy {
                    model.cancelRecovery()
                } else {
                    onRequestExit()
                }
            }
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("stage.cancel")

            status
                .frame(maxWidth: 300)

            Button("Copy To…") { model.beginCopyTo() }
                .disabled(!model.canRecover)

            Button("Restore") { model.beginRestoreToOriginalLocation() }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canRecover)
                .help("Restore selected items to their original location")
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .foregroundStyle(.white)
    }

    @ViewBuilder
    private var status: some View {
        switch model.recoveryActivity {
        case .idle:
            if model.isChangingVersion {
                HStack(spacing: 7) {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                    Text("Opening \(model.requestedVersionTitle)…")
                        .lineLimit(1)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.86))
            } else if let summary = model.recoverySummary {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(summary)
                        .lineLimit(1)
                    Button("Dismiss", systemImage: "xmark") { model.dismissRecoverySummary() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
                .font(.caption)
            } else {
                Text(model.isHistorical ? model.versionTitle : "Present")
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundStyle(.white.opacity(0.82))
            }
        case .preparing:
            ProgressView("Checking destination…")
                .controlSize(.small)
        case .copying(_, _, let itemName):
            VStack(spacing: 3) {
                ProgressView(value: model.recoveryActivity.fractionComplete)
                    .frame(maxWidth: 180)
                Text(itemName)
                    .font(.caption)
                    .lineLimit(1)
            }
        }
    }
}

private struct TimeMachineBackdrop: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color(white: 0.045)

                if !reduceTransparency {
                    RadialGradient(
                        colors: [Color(red: 0.16, green: 0.23, blue: 0.28), Color(white: 0.045)],
                        center: UnitPoint(x: 0.48, y: 0.32),
                        startRadius: 0,
                        endRadius: max(geometry.size.width, geometry.size.height) * 0.85
                    )
                }

                LinearGradient(
                    colors: [
                        Color.black.opacity(0.24),
                        Color.black.opacity(0.02),
                        Color.black.opacity(0.38)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )

                RadialGradient(
                    colors: [.clear, Color.black.opacity(0.52)],
                    center: UnitPoint(x: 0.44, y: 0.46),
                    startRadius: min(geometry.size.width, geometry.size.height) * 0.18,
                    endRadius: max(geometry.size.width, geometry.size.height) * 0.72
                )
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}
