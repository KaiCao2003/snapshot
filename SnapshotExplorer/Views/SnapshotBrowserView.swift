import AppKit
import SwiftUI

struct SnapshotBrowserView: View {
    @ObservedObject var model: AppModel
    let onRequestExit: () -> Void

    var body: some View {
        GeometryReader { geometry in
            let layout = TimeMachineStageLayout(size: geometry.size)

            ZStack {
                TimeMachineBackdrop()
                    .ignoresSafeArea()

                SnapshotHistoryNavigation(model: model, current: SnapshotFinderPage(model),
                                          layout: layout, onRequestExit: onRequestExit)
                    .id(model.selectedShareID)

                VersionArrowControls(model: model)
                    .position(x: layout.arrowCenterX, y: layout.windowCenterY)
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
    }
}

// Value storage lets an outgoing native table keep its own rows, selection and
// scroll position while the model opens a different version. Arrays share storage.
struct SnapshotFinderPage {
    let version: SnapshotDescriptor?
    let location: BrowserLocation
    let requestedLocation: BrowserLocation
    let visibleItems: [BrowserItem]
    let selectedItemIDs: Set<BrowserItem.ID>
    let sortOrder: [KeyPathComparator<BrowserItem>]
    let searchText: String
    let showsHiddenFiles: Bool
    let contentState: AppModel.ContentState
    let catalogState: AppModel.CatalogState
    let missingLocationMessage: String?
    let directoryCountDescription: String
    let isLoadingDirectory: Bool
    let isUpdatingVisibleItems: Bool
    let isLoadingSelection: Bool
    let shareName: String
    let versionTitle: String
    let canGoBack: Bool
    let canGoForward: Bool
    let recoveryIsBusy: Bool

    @MainActor init(_ model: AppModel, loadingSelection: Bool = false) {
        isLoadingSelection = loadingSelection
        version = loadingSelection ? model.selectedSnapshot : model.displayedSnapshot
        location = loadingSelection ? model.timeTravelLocation : model.location
        requestedLocation = model.timeTravelLocation
        visibleItems = loadingSelection ? [] : model.visibleItems
        selectedItemIDs = loadingSelection ? [] : model.selectedItemIDs
        sortOrder = model.sortOrder
        searchText = model.searchText
        showsHiddenFiles = model.showsHiddenFiles
        contentState = loadingSelection ? .loading : model.contentState
        catalogState = model.catalogState
        missingLocationMessage = loadingSelection ? nil : model.missingLocationMessage
        directoryCountDescription = loadingSelection ? "" : model.directoryCountDescription
        isLoadingDirectory = !loadingSelection && model.isLoadingDirectory
        isUpdatingVisibleItems = !loadingSelection && model.isUpdatingVisibleItems
        shareName = model.currentShare?.name ?? "Share"
        versionTitle = loadingSelection ? model.requestedVersionTitle : model.versionTitle
        canGoBack = !loadingSelection && model.canGoBack
        canGoForward = !loadingSelection && model.canGoForward
        recoveryIsBusy = model.recoveryActivity.isBusy
    }

    func showsSameFolderAndFilter(as page: Self) -> Bool {
        requestedLocation == page.requestedLocation && searchText == page.searchText
            && showsHiddenFiles == page.showsHiddenFiles && sortOrder == page.sortOrder
    }
}

struct SnapshotFinderWindow: View {
    let model: AppModel
    let page: SnapshotFinderPage
    let isLive: Bool
    @Binding var selection: Set<BrowserItem.ID>
    @Binding var sortOrder: [KeyPathComparator<BrowserItem>]
    @Binding var search: String
    let onRequestExit: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(spacing: 0) {
            FinderToolbar(model: model, page: page, search: $search, onRequestExit: onRequestExit)
            Divider()

            GeometryReader { geometry in
                HStack(spacing: 0) {
                    FinderSidebar(model: model, page: page)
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
    }

    @ViewBuilder
    private var browserContent: some View {
        VStack(spacing: 0) {
            if case .failed(let issue) = page.catalogState {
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

            if let message = page.missingLocationMessage {
                Label(message, systemImage: "clock.badge.exclamationmark")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.08))
            }

            switch page.contentState {
            case .noShare:
                EmptyView()
            case .loading:
                ProgressView(page.isLoadingSelection ? "Loading files…" : "Reading folder…")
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
            case .ready where page.visibleItems.isEmpty && (page.isLoadingDirectory || page.isUpdatingVisibleItems):
                ProgressView(page.searchText.isEmpty ? "Reading folder…" : "Finding matching items…")
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready where page.visibleItems.isEmpty && !page.searchText.isEmpty:
                ContentUnavailableView {
                    Label("No Matching Items", systemImage: "magnifyingglass")
                } description: {
                    Text("No names or file kinds match “\(page.searchText)” in this folder.")
                } actions: {
                    Button("Clear Search") { search = "" }
                }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready where page.visibleItems.isEmpty:
                ContentUnavailableView {
                    Label("This Folder Is Empty", systemImage: "folder")
                } description: {
                    Text(page.showsHiddenFiles ? "There are no items in this folder." : "There are no visible items in this folder.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready:
                fileTable
            }

            if page.contentState == .ready {
                Divider()
                HStack(spacing: 8) {
                    if page.isLoadingDirectory || page.isUpdatingVisibleItems {
                        ProgressView()
                            .controlSize(.mini)
                            .accessibilityLabel("Updating file list")
                    }
                    Text(page.directoryCountDescription)
                    if page.isLoadingDirectory { Text("· Loading…") }
                    Spacer(minLength: 0)
                    if !page.selectedItemIDs.isEmpty {
                        Text("\(page.selectedItemIDs.count.formatted()) selected")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .padding(.horizontal, 12)
                .frame(height: 28)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("browser.status")
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var fileTable: some View {
        Table(page.visibleItems, selection: $selection, sortOrder: $sortOrder) {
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
            if isLive, let item = page.visibleItems.first(where: { ids.contains($0.id) }) {
                itemContextMenu(item)
            }
        } primaryAction: { ids in
            if isLive, ids.count == 1, let item = page.visibleItems.first(where: { ids.contains($0.id) }) {
                model.open(item)
            }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .id(page.location)
        .accessibilityLabel("Files in \(page.location.displayName)")
    }

    @ViewBuilder
    private func itemContextMenu(_ item: BrowserItem) -> some View {
        let contextItems = page.selectedItemIDs.contains(item.id) ? model.selectedItems : [item]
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

private struct FinderToolbar: View {
    let model: AppModel
    let page: SnapshotFinderPage
    @Binding var search: String
    let onRequestExit: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button("Close History", systemImage: "xmark.circle") { onRequestExit() }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(page.recoveryIsBusy)
                .help("Return to shares")
                .accessibilityIdentifier("browser.close-history")
                .padding(.trailing, 3)

            HStack(spacing: 2) {
                Button("Back", systemImage: "chevron.left") { model.goBack() }
                    .disabled(!page.canGoBack)
                Button("Forward", systemImage: "chevron.right") { model.goForward() }
                    .disabled(!page.canGoForward)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)

            BreadcrumbsView(shareName: page.shareName, location: page.location, navigate: model.navigateToBreadcrumb)
                .disabled(page.isLoadingSelection)
                .frame(maxWidth: 340, alignment: .leading)

            Spacer(minLength: 8)

            if page.version != nil && !page.isLoadingSelection {
                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("This historical version is read only")
                    .accessibilityLabel("Historical version, read only")
            }

            Button("Reload", systemImage: "arrow.clockwise") { model.refreshFolder() }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(page.isLoadingSelection)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search this folder", text: $search)
                    .textFieldStyle(.plain)
                    .accessibilityLabel("Search this folder")
                    .accessibilityIdentifier("browser.search")
                if !page.searchText.isEmpty {
                    Button("Clear Search", systemImage: "xmark.circle.fill") {
                        search = ""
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
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct FinderSidebar: View {
    let model: AppModel
    let page: SnapshotFinderPage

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
                    page.shareName,
                    icon: "externaldrive.fill",
                    selected: page.location == .root
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open share root")
            .accessibilityIdentifier("browser.share-root")
            .disabled(page.isLoadingSelection)

            Spacer()

            VStack(alignment: .leading, spacing: 3) {
                Text(page.isLoadingSelection ? "OPENING" : (page.version != nil ? "VIEWING" : "NOW"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                Text(page.versionTitle)
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .lineLimit(2)
            }
            .padding(12)
        }
        .background(Color(nsColor: .underPageBackgroundColor))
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

private struct VersionArrowControls: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        VStack(spacing: 7) {
            Button("Older Version", systemImage: "chevron.up") {
                model.stepSnapshot(older: true)
            }
            .accessibilityIdentifier("timeline.older")
            .help("Older Version")
            .disabled(!model.canStepSnapshot(older: true))
            Button("Newer Version", systemImage: "chevron.down") {
                model.stepSnapshot(older: false)
            }
            .accessibilityIdentifier("timeline.newer")
            .help("Newer Version")
            .disabled(!model.canStepSnapshot(older: false))
        }
        .labelStyle(.iconOnly)
        .buttonStyle(TimeArrowButtonStyle(isOpaque: reduceTransparency))
        .accessibilityElement(children: .contain)
    }
}

private struct TimeArrowButtonStyle: ButtonStyle {
    let isOpaque: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 31, height: 31)
            .contentShape(Rectangle())
            .background(
                isOpaque ? AnyShapeStyle(Color(white: 0.16)) : AnyShapeStyle(.ultraThinMaterial),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(.white.opacity(configuration.isPressed ? 0.5 : 0.25))
            }
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
            .opacity(isEnabled ? 1 : 0.4)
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
                    Button {
                        model.selectSnapshot(id: snapshot.id)
                    } label: {
                        let title = snapshot.date.formatted(
                            .dateTime.year().month(.abbreviated).day().hour().minute().second().timeZone()
                        )
                        if snapshot.id == model.selectedSnapshotID {
                            Label(title, systemImage: "checkmark")
                        } else {
                            Text(title)
                        }
                    }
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
            if model.isChangingVersion && !model.recoveryActivity.isBusy {
                Button("Cancel Opening", action: model.cancelVersionChange)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("versions.cancel-opening")
            } else {
                Button(model.recoveryActivity.isBusy ? "Stop" : "Cancel") {
                    if model.recoveryActivity.isBusy { model.cancelRecovery() }
                    else { onRequestExit() }
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("stage.cancel")
            }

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
                Text(model.requestedVersionTitle)
                    .lineLimit(1)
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
