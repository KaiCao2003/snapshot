import AppKit
import Combine
import Foundation

@MainActor
final class AppModel: ObservableObject {
    struct ConnectedShare: Identifiable, Hashable {
        let mount: LiveSMBMount

        var id: String { mount.id }
        var name: String { mount.displayName }
        var detail: String { mount.source.server }
    }

    struct UserFacingIssue: Identifiable, Equatable {
        let id = UUID()
        let title: String
        let message: String
        let recoverySuggestion: String?

        static func connecting(_ error: Error) -> UserFacingIssue {
            return UserFacingIssue(
                title: "Couldn’t Open Share",
                message: error.localizedDescription,
                recoverySuggestion: "Make sure the SMB share is connected in Finder, then try again."
            )
        }

        static func snapshots(_ error: Error) -> UserFacingIssue {
            let recoverySuggestion: String?
            if let mountError = error as? SnapshotMountManagerError {
                switch mountError {
                case .liveShareUnavailable, .liveShareChanged:
                    recoverySuggestion = "Reconnect or rediscover the live share, then try again."
                case .cachedMountChanged:
                    recoverySuggestion = "Quit Snapshot Explorer, close anything using its historical volume, then reopen the app."
                case .mountFailed(let detail), .mountVerificationFailed(let detail):
                    recoverySuggestion = Self.looksLikeAuthenticationFailure(detail)
                        ? "Reconnect the live share in Finder to renew its SMB session, then try again."
                        : "Refresh Previous Versions and try again. The live share does not need to be reconnected unless Finder also cannot open it."
                default:
                    recoverySuggestion = "Refresh Previous Versions and try again. The live share does not need to be reconnected unless Finder also cannot open it."
                }
            } else {
                recoverySuggestion = "Refresh Previous Versions and try again."
            }
            return UserFacingIssue(
                title: "Previous Versions Unavailable",
                message: error.localizedDescription,
                recoverySuggestion: recoverySuggestion
            )
        }

        private static func looksLikeAuthenticationFailure(_ detail: String) -> Bool {
            let value = detail.lowercased()
            return value.contains("authentication")
                || value.contains("permission denied")
                || value.contains("access denied")
                || value.contains("logon failure")
        }

        static func browsing(_ error: Error) -> UserFacingIssue {
            UserFacingIssue(
                title: "Couldn’t Read This Folder",
                message: error.localizedDescription,
                recoverySuggestion: "Check that the share is still connected and that you have access to this folder."
            )
        }

        static func recovery(_ error: Error) -> UserFacingIssue {
            UserFacingIssue(
                title: "Recovery Didn’t Finish",
                message: error.localizedDescription,
                recoverySuggestion: "Existing destination items were left intact. Review any partial results before trying again."
            )
        }
    }

    enum ContentState: Equatable {
        case noShare
        case loading
        case ready
        case failed(UserFacingIssue)
    }

    enum CatalogState: Equatable {
        case idle
        case loading
        case ready
        case failed(UserFacingIssue)
    }

    struct RecoveryReview: Identifiable {
        let id = UUID()
        let request: RecoveryRequest
        let preflight: RecoveryPreflight
        var choices: [UUID: RecoveryConflictChoice]
        var applyToAll: RecoveryConflictChoice?
    }

    enum RecoveryActivity: Equatable {
        case idle
        case preparing
        case copying(completedBytes: Int64, totalBytes: Int64, itemName: String)

        var isBusy: Bool {
            if case .idle = self { return false }
            return true
        }

        var fractionComplete: Double? {
            guard case .copying(let completed, let total, _) = self, total > 0 else { return nil }
            return min(max(Double(completed) / Double(total), 0), 1)
        }
    }

    @Published private(set) var shares: [ConnectedShare] = []
    @Published private(set) var snapshots: [SnapshotDescriptor] = [] {
        didSet {
            timelinePositions = Dictionary(uniqueKeysWithValues: snapshots.enumerated().map { ($0.element.id, $0.offset + 1) })
        }
    }
    private var timelinePositions: [String: Int] = [:]
    @Published private(set) var items: [BrowserItem] = []
    @Published private(set) var visibleItems: [BrowserItem] = []
    @Published private(set) var isLoadingDirectory = false
    @Published private(set) var isUpdatingVisibleItems = false
    @Published var sortOrder = [KeyPathComparator(\BrowserItem.name, comparator: .localizedStandard)] {
        didSet { updateVisibleItems() }
    }
    @Published private(set) var contentState: ContentState = .noShare
    @Published private(set) var catalogState: CatalogState = .idle
    @Published private(set) var displayedSnapshot: SnapshotDescriptor?
    @Published private(set) var location: BrowserLocation = .root
    @Published private(set) var missingLocationMessage: String?
    private struct VersionRequest {
        let snapshot: SnapshotDescriptor?
    }

    @Published private var versionRequest: VersionRequest?
    @Published private(set) var recoveryActivity: RecoveryActivity = .idle
    @Published var selectedShareID: String?
    @Published var selectedItemIDs: Set<BrowserItem.ID> = []
    @Published var searchText = "" {
        didSet {
            selectedItemIDs.removeAll()
            updateVisibleItems()
        }
    }
    @Published var showsHiddenFiles = false
    @Published var presentedIssue: UserFacingIssue?
    @Published var recoveryReview: RecoveryReview?
    @Published private(set) var recoverySummary: String?

    private let resolver: LiveSMBMountResolver
    private let catalog: SnapshotCatalog
    private let mountManager: SnapshotMountManager
    private let recoveryEngine: RecoveryEngine
    private let enableSnapshotPrefetch: Bool
    private let browserService = BrowserFileService()
    private let discoveryService = MountedVolumeDiscoveryService()
    private let listingProcessor = BrowserListingProcessor()

    private var activeMount: LiveSMBMount?
    private var activeRootURL: URL?
    private var activeLease: SnapshotLease?
    private var finderLease: SnapshotLease?
    private var recoveryLease: SnapshotLease?
    /// The location the user asked to keep across time. `location` can differ
    /// temporarily when an older snapshot only contains an ancestor folder.
    private(set) var timeTravelLocation: BrowserLocation = .root
    private var backStack: [BrowserLocation] = []
    private var forwardStack: [BrowserLocation] = []
    private var versionTask: Task<Void, Never>?
    private var prefetchTask: Task<Void, Never>?
    private var prefetchedSnapshotID: String?
    private var catalogTask: Task<Void, Never>?
    private var browseTask: Task<Void, Never>?
    private var listingTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var exitCleanupTask: Task<Void, Never>?
    private var browseGeneration = 0
    private var catalogGeneration = 0
    private var listingGeneration = 0
    private var itemsRevision = 0
    private var revisionCounter = 0
    private var hasStarted = false

    init(
        resolver: LiveSMBMountResolver,
        catalog: SnapshotCatalog,
        mountManager: SnapshotMountManager,
        recoveryEngine: RecoveryEngine,
        enableSnapshotPrefetch: Bool = true
    ) {
        self.resolver = resolver
        self.catalog = catalog
        self.mountManager = mountManager
        self.recoveryEngine = recoveryEngine
        self.enableSnapshotPrefetch = enableSnapshotPrefetch
    }

    var currentShare: ConnectedShare? {
        shares.first { $0.id == selectedShareID }
    }

    var selectedItems: [BrowserItem] {
        items.filter { selectedItemIDs.contains($0.id) }
    }

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }
    var canStartRecovery: Bool {
        displayedSnapshot != nil && !recoveryActivity.isBusy && recoveryReview == nil
            && !isChangingVersion && !isUpdatingVisibleItems && contentState == .ready
    }
    var canRecover: Bool { canStartRecovery && !selectedItemIDs.isEmpty }
    var isHistorical: Bool { displayedSnapshot != nil }
    var isChangingVersion: Bool { versionRequest != nil }
    var selectedSnapshot: SnapshotDescriptor? {
        if let versionRequest { return versionRequest.snapshot }
        return displayedSnapshot
    }
    var selectedSnapshotID: String? { selectedSnapshot?.id }
    /// Present occupies position zero. A refreshed catalog can omit the open version.
    var selectedTimelinePosition: Int? {
        timelinePosition(of: selectedSnapshot)
    }
    func timelinePosition(of snapshot: SnapshotDescriptor?) -> Int? {
        guard let snapshot else { return 0 }
        return timelinePositions[snapshot.id]
    }

    var directoryCountDescription: String {
        let count = items.count
        let total = "\(count.formatted()) item\(count == 1 ? "" : "s")"
        return searchText.isEmpty ? total : "\(visibleItems.count.formatted()) of \(total)"
    }

    var versionTitle: String {
        guard let displayedSnapshot else { return "Present" }
        return displayedSnapshot.date.formatted(date: .abbreviated, time: .standard)
    }

    var requestedVersionTitle: String {
        selectedSnapshot?.date.formatted(date: .abbreviated, time: .standard) ?? "Present"
    }

    func start() async {
        guard !hasStarted else { return }
        hasStarted = true
        // UI tests must not reconcile or discover the user's real SMB mounts.
        if ProcessInfo.processInfo.arguments.contains("--ui-testing") {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--ui-testing-browser") {
                do {
                    let mount = try UITestBrowserFixture.makeShare()
                    addOrReplace(mount)
                    selectShare(mount.id)
                } catch {
                    presentedIssue = .browsing(error)
                }
            }
            #endif
            return
        }
        let cleanupIssues = await mountManager.prepareForLaunch()
        if let first = cleanupIssues.first {
            let additional = cleanupIssues.count - 1
            presentedIssue = UserFacingIssue(
                title: "Snapshot Cleanup Needs Attention",
                message: first.message + (additional > 0 ? "\n\nAnd \(additional) more cleanup issue\(additional == 1 ? "" : "s")." : ""),
                recoverySuggestion: "The app did not force-eject anything. Close files using the historical volume, then relaunch Snapshot Explorer."
            )
        }

        let candidates = await discoveryService.candidateNetworkVolumes()
        for candidate in candidates {
            do {
                let mount = try await resolver.resolve(selectedURL: candidate)
                addOrReplace(mount)
            } catch {
                // Non-SMB network volumes are expected here and are deliberately ignored.
            }
        }

        // Discover local mounts, but let the user choose which server to query.
    }

    func shutdown() async {
        cancelVersionChange()
        prefetchTask?.cancel()
        catalogTask?.cancel()
        browseTask?.cancel()
        listingTask?.cancel()
        recoveryTask?.cancel()

        // A fast Command-Q immediately after Cancel used to race the lease
        // cleanup and leave a stale registry entry behind. Finish that exact
        // app-owned cleanup before shutting the mount manager down.
        await exitCleanupTask?.value
        exitCleanupTask = nil

        // Stop an in-flight mount before waiting for the version task that is
        // awaiting it. Waiting first can otherwise hold app termination until
        // the network mount timeout expires.
        _ = await mountManager.shutdown()
        await versionTask?.value
        await prefetchTask?.value
        await catalogTask?.value
        await browseTask?.value
        await recoveryTask?.value
        versionTask = nil
        prefetchTask = nil
        catalogTask = nil
        browseTask = nil
        recoveryTask = nil
        await releaseLeases()
        _ = await mountManager.ejectUnused()
        #if DEBUG
        UITestBrowserFixture.cleanUp()
        #endif
    }

    func chooseMountedShare() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Mounted SMB Share"
        panel.message = "Choose the share itself or any folder inside it."
        panel.prompt = "Open Share"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = true

        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await connect(to: url) }
    }

    func refreshMountedShares() {
        Task {
            let candidates = await discoveryService.candidateNetworkVolumes()
            for candidate in candidates {
                if let mount = try? await resolver.resolve(selectedURL: candidate) {
                    addOrReplace(mount)
                }
            }
        }
    }

    func forgetShare(_ id: String) {
        guard let index = shares.firstIndex(where: { $0.id == id }) else { return }
        shares.remove(at: index)
        guard selectedShareID == id else { return }

        invalidateBrowsing()
        Task { await releaseActiveLease() }
        selectedShareID = nil
        activeMount = nil
        activeRootURL = nil
        snapshots = []
        publishItems([])
        location = .root
        timeTravelLocation = .root
        contentState = .noShare
        catalogState = .idle
        displayedSnapshot = nil
        selectedItemIDs = []
        backStack = []
        forwardStack = []
        missingLocationMessage = nil
        searchText = ""

        if let next = shares.first {
            selectShare(next.id)
        }
    }

    func selectShare(_ id: String?) {
        guard let id, id != selectedShareID || activeMount == nil,
              let share = shares.first(where: { $0.id == id }) else { return }

        invalidateBrowsing()
        selectedShareID = id
        activeMount = share.mount
        activeRootURL = share.mount.mountPoint
        displayedSnapshot = nil
        snapshots = []
        publishItems([])
        location = .root
        timeTravelLocation = .root
        backStack = []
        forwardStack = []
        selectedItemIDs = []
        searchText = ""
        missingLocationMessage = nil
        contentState = .loading
        catalogState = .loading

        Task {
            await releaseActiveLease()
            guard selectedShareID == id else { return }
            await loadCurrentFolder()
        }
        loadSnapshots()
    }

    func reloadSnapshots() {
        loadSnapshots()
    }

    func leaveTimeMachine() {
        guard currentShare != nil, !recoveryActivity.isBusy else { return }

        invalidateBrowsing()

        selectedShareID = nil
        displayedSnapshot = nil
        activeMount = nil
        activeRootURL = nil
        snapshots = []
        publishItems([])
        location = .root
        timeTravelLocation = .root
        backStack = []
        forwardStack = []
        selectedItemIDs = []
        searchText = ""
        missingLocationMessage = nil
        contentState = .noShare
        catalogState = .idle

        exitCleanupTask = Task {
            await releaseLeases()
            _ = await mountManager.ejectUnused()
        }
    }

    func refreshFolder() {
        Task { await loadCurrentFolder() }
    }

    func toggleHiddenFiles() {
        showsHiddenFiles.toggle()
        Task { await loadCurrentFolder() }
    }

    func selectSnapshot(id: String?) {
        guard let mount = activeMount else { return }
        if id == displayedSnapshot?.id {
            cancelVersionChange()
            return
        }
        guard id != selectedSnapshotID else { return }
        let snapshot = id.flatMap { timelinePositions[$0] }.map { snapshots[$0 - 1] }
        guard id == nil || snapshot != nil else { return }

        versionTask?.cancel()
        if id != prefetchedSnapshotID { prefetchTask?.cancel() }
        // Present uses the live share directly and never needs a historical mount slot.
        let prefetchToFinish = snapshot != nil && prefetchTask?.isCancelled == true ? prefetchTask : nil
        versionRequest = VersionRequest(snapshot: snapshot)
        versionTask = Task {
            do {
                // Free an unrelated warm-up's cache slot before mounting the
                // requested version. Same-target clicks join the existing mount.
                await prefetchToFinish?.value
                try Task.checkCancellation()
                try await switchVersion(to: snapshot, on: mount)
                try Task.checkCancellation()
                prefetchNextSnapshot()
            } catch {
                guard !Task.isCancelled else { return }
                versionRequest = nil
                presentedIssue = .snapshots(error)
            }
        }
    }

    func cancelVersionChange() {
        versionTask?.cancel()
        versionRequest = nil
    }

    func stepSnapshot(older: Bool) {
        guard let next = nextVersionRequest(older: older) else { return }
        selectSnapshot(id: next.snapshot?.id)
    }

    func canStepSnapshot(older: Bool) -> Bool {
        nextVersionRequest(older: older) != nil
    }

    private func nextVersionRequest(older: Bool) -> VersionRequest? {
        guard let position = selectedTimelinePosition else { return nil }
        let next = position + (older ? 1 : -1)
        guard (0...snapshots.count).contains(next) else { return nil }
        return VersionRequest(snapshot: next == 0 ? nil : snapshots[next - 1])
    }

    private func prefetchNextSnapshot() {
        guard enableSnapshotPrefetch, !isChangingVersion, let mount = activeMount else { return }
        prefetchTask?.cancel()
        let nextIndex = timelinePosition(of: displayedSnapshot) ?? 0
        guard snapshots.indices.contains(nextIndex) else { return }
        let next = snapshots[nextIndex]
        prefetchedSnapshotID = next.id
        // Warm one neighbor while the current folder stays interactive. A
        // foreground click joins this mount through the manager's existing cache.
        prefetchTask = Task(priority: .utility) {
            do {
                let lease = try await mountManager.lease(snapshot: next, on: mount)
                await lease.release()
            } catch {
                // Background warm-up failure must not interrupt browsing.
            }
        }
    }

    func open(_ item: BrowserItem) {
        guard !isChangingVersion else { return }
        if item.isDirectory && !item.isSymbolicLink {
            navigate(to: BrowserLocation(relativePath: item.relativePath))
        } else {
            showInFinder([item])
        }
    }

    func navigate(to newLocation: BrowserLocation) {
        guard newLocation != location else { return }
        backStack.append(location)
        forwardStack.removeAll()
        location = newLocation
        timeTravelLocation = newLocation
        missingLocationMessage = nil
        Task { await loadCurrentFolder() }
    }

    func navigateToBreadcrumb(_ index: Int?) {
        let newLocation = index.map { location.prefix(through: $0) } ?? .root
        navigate(to: newLocation)
    }

    func goBack() {
        guard let destination = backStack.popLast() else { return }
        forwardStack.append(location)
        location = destination
        timeTravelLocation = destination
        missingLocationMessage = nil
        Task { await loadCurrentFolder() }
    }

    func goForward() {
        guard let destination = forwardStack.popLast() else { return }
        backStack.append(location)
        location = destination
        timeTravelLocation = destination
        missingLocationMessage = nil
        Task { await loadCurrentFolder() }
    }

    func showInFinder(_ requestedItems: [BrowserItem]? = nil) {
        guard !isChangingVersion else { return }
        let requestedItems = requestedItems ?? selectedItems
        guard !requestedItems.isEmpty else { return }
        let snapshot = displayedSnapshot
        let mount = activeMount
        Task {
            do {
                var urls = requestedItems.map(\.url)
                if let snapshot, let mount {
                    let replacement = try await mountManager.lease(snapshot: snapshot, on: mount)
                    if let finderLease { await finderLease.release() }
                    finderLease = replacement
                    urls = requestedItems.map { rootedURL(relativePath: $0.relativePath, root: replacement.rootURL) }
                }
                NSWorkspace.shared.activateFileViewerSelecting(urls)
            } catch {
                presentedIssue = .browsing(error)
            }
        }
    }

    func beginCopyTo(_ requestedItems: [BrowserItem]? = nil) {
        let requestedItems = requestedItems ?? selectedItems
        guard canStartRecovery, !requestedItems.isEmpty else { return }

        let panel = NSOpenPanel()
        panel.title = "Choose a Recovery Destination"
        panel.message = "Recovered items will be copied into this folder."
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        prepareRecovery(items: requestedItems, destination: .copyTo(directory: destination))
    }

    func beginRestoreToOriginalLocation(_ requestedItems: [BrowserItem]? = nil) {
        let requestedItems = requestedItems ?? selectedItems
        guard let mount = activeMount, canStartRecovery, !requestedItems.isEmpty else { return }
        prepareRecovery(items: requestedItems, destination: .restoreOriginal(liveMountRoot: mount.mountPoint))
    }

    func commitRecovery(_ review: RecoveryReview) {
        recoveryReview = nil
        recoveryTask?.cancel()
        recoveryActivity = .copying(completedBytes: 0, totalBytes: 0, itemName: "Preparing…")

        recoveryTask = Task {
            do {
                let resolutions = RecoveryConflictResolutions(
                    confirmed: true,
                    perConflict: review.choices,
                    applyToAll: review.applyToAll
                )
                let outcome = try await recoveryEngine.recover(
                    review.preflight,
                    resolutions: resolutions
                ) { [weak self] progress in
                    await self?.receive(progress)
                }
                recoveryActivity = .idle
                recoverySummary = outcome.userFacingSummary
                await endRecoveryLease()
            } catch is CancellationError {
                recoveryActivity = .idle
                recoverySummary = "Recovery was cancelled. Existing destination items were left intact."
                await endRecoveryLease()
            } catch {
                recoveryActivity = .idle
                presentedIssue = .recovery(error)
                await endRecoveryLease()
            }
        }
    }

    func cancelRecoveryReview() {
        recoveryReview = nil
        Task { await endRecoveryLease() }
    }

    func recoveryReviewDidDismiss() {
        guard recoveryReview == nil, recoveryActivity == .idle else { return }
        Task { await endRecoveryLease() }
    }

    func cancelRecovery() {
        recoveryTask?.cancel()
    }

    func dismissRecoverySummary() {
        recoverySummary = nil
    }

    private func connect(to url: URL) async {
        do {
            let mount = try await resolver.resolve(selectedURL: url)
            addOrReplace(mount)
            selectShare(mount.id)
        } catch {
            presentedIssue = .connecting(error)
        }
    }

    func addOrReplace(_ mount: LiveSMBMount) {
        let share = ConnectedShare(mount: mount)
        let replacesCurrentSelection = shares.contains { existing in
            existing.id == selectedShareID
                && (existing.mount.mountPoint.standardizedFileURL == mount.mountPoint.standardizedFileURL
                    || existing.id == share.id)
        }
        shares.removeAll { existing in
            existing.mount.mountPoint.standardizedFileURL == mount.mountPoint.standardizedFileURL
                || existing.id == share.id
        }
        shares.append(share)
        shares.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if replacesCurrentSelection, selectedShareID != share.id {
            selectShare(share.id)
        }
    }

    private func loadSnapshots() {
        guard let mount = activeMount else { return }
        catalogTask?.cancel()
        catalogGeneration += 1
        let generation = catalogGeneration
        catalogState = .loading
        catalogTask = Task {
            do {
                let loaded = try await catalog.snapshots(for: mount)
                try Task.checkCancellation()
                guard generation == catalogGeneration, activeMount?.id == mount.id else { return }
                snapshots = loaded
                catalogState = .ready
                prefetchNextSnapshot()
            } catch is CancellationError {
                // The next refresh or share selection owns the catalog.
            } catch {
                guard !Task.isCancelled, generation == catalogGeneration,
                      activeMount?.id == mount.id else { return }
                catalogState = .failed(.snapshots(error))
            }
        }
    }

    private func loadCurrentFolder() async {
        guard let root = activeRootURL else { return }
        browseTask?.cancel()
        browseGeneration += 1
        let generation = browseGeneration
        let requestedLocation = location
        let includesHidden = showsHiddenFiles
        publishItems([])
        selectedItemIDs = []
        isLoadingDirectory = true
        contentState = .loading

        browseTask = Task {
            defer {
                if generation == browseGeneration { isLoadingDirectory = false }
            }
            do {
                let cursor = try await browserService.pageCursor(
                    of: requestedLocation,
                    beneath: root,
                    includesHiddenFiles: includesHidden
                )
                try await readPages(from: cursor, initialItems: [], generation: generation)
            } catch is CancellationError {
                // Superseded navigation owns the state.
            } catch {
                guard generation == browseGeneration else { return }
                publishItems([])
                selectedItemIDs = []
                contentState = .failed(.browsing(error))
            }
        }
        await browseTask?.value
    }

    private func readPages(
        from cursor: BrowserDirectoryPageCursor,
        initialItems: [BrowserItem],
        generation: Int
    ) async throws {
        var loaded = initialItems
        var publication = BrowserPublicationThrottle()
        while let page = try await cursor.next() {
            try Task.checkCancellation()
            guard generation == browseGeneration else { return }
            loaded.append(contentsOf: page)
            if publication.shouldPublish() {
                publishItems(loaded)
                contentState = .ready
            }
            await Task.yield()
        }
        try Task.checkCancellation()
        guard generation == browseGeneration else { return }
        if items.count != loaded.count || contentState != .ready { publishItems(loaded) }
        selectedItemIDs.formIntersection(Set(loaded.map(\.id)))
        contentState = .ready
    }

    private func switchVersion(to snapshot: SnapshotDescriptor?, on mount: LiveSMBMount) async throws {
        var replacementLease: SnapshotLease?
        do {
            let root: URL
            if let snapshot {
                let lease = try await mountManager.lease(snapshot: snapshot, on: mount)
                replacementLease = lease
                root = lease.rootURL
            } else {
                root = mount.mountPoint
            }
            while true {
                try Task.checkCancellation()
                let requestedLocation = timeTravelLocation
                let includesHiddenFiles = showsHiddenFiles
                let nearest = try await browserService.nearestExistingLocation(to: requestedLocation, beneath: root)
                try Task.checkCancellation()
                let cursor = try await browserService.pageCursor(
                    of: nearest.location,
                    beneath: root,
                    includesHiddenFiles: includesHiddenFiles
                )
                try Task.checkCancellation()
                let firstPage = try await cursor.next() ?? []
                let hasMorePages = await !cursor.reachedEnd
                let revision = reserveItemsRevision()
                var currentSort: [KeyPathComparator<BrowserItem>]
                var currentSearch: String
                var rows: [BrowserItem]
                repeat {
                    currentSort = sortOrder
                    currentSearch = searchText
                    rows = try await listingProcessor.results(
                        for: firstPage, revision: revision, sortOrder: currentSort, searchText: currentSearch
                    )
                    try Task.checkCancellation()
                } while currentSort != sortOrder || currentSearch != searchText
                // Only publish rows if they still match the requested folder and filter.
                guard requestedLocation == timeTravelLocation,
                      includesHiddenFiles == showsHiddenFiles else { continue }

                let oldLease = activeLease
                browseTask?.cancel()
                browseGeneration += 1
                activeLease = replacementLease
                replacementLease = nil
                activeRootURL = root
                displayedSnapshot = snapshot
                location = nearest.location
                missingLocationMessage = nearest.exactMatch
                    ? nil
                    : "This folder did not exist yet. Showing the nearest available parent."
                // Present the date and its actual sorted rows in the same UI update.
                listingTask?.cancel()
                listingGeneration += 1
                itemsRevision = revision
                items = firstPage
                visibleItems = rows
                isUpdatingVisibleItems = false
                selectedItemIDs.removeAll()
                contentState = .ready
                versionRequest = nil

                isLoadingDirectory = hasMorePages
                if hasMorePages {
                    // After commit, navigation owns the remaining pages independently.
                    let generation = browseGeneration
                    browseTask = Task {
                        defer {
                            if generation == browseGeneration { isLoadingDirectory = false }
                        }
                        do {
                            try await readPages(from: cursor, initialItems: firstPage, generation: generation)
                        } catch is CancellationError {
                            // Newer navigation owns the displayed rows.
                        } catch {
                            guard generation == browseGeneration else { return }
                            publishItems([])
                            selectedItemIDs = []
                            contentState = .failed(.browsing(error))
                        }
                    }
                } else {
                    browseTask = nil
                }
                if let oldLease { await oldLease.release() }
                return
            }
        } catch {
            if let replacementLease { await replacementLease.release() }
            throw error
        }
    }

    private func prepareRecovery(items: [BrowserItem], destination: RecoveryDestinationMode) {
        guard canStartRecovery, let snapshot = displayedSnapshot, let mount = activeMount else { return }
        recoveryActivity = .preparing
        recoveryTask = Task {
            do {
                await endRecoveryLease()
                let lease = try await mountManager.lease(snapshot: snapshot, on: mount)
                recoveryLease = lease
                let request = RecoveryRequest(
                    sourceRootURL: lease.rootURL,
                    items: items.map {
                        RecoverySourceItem(
                            sourceURL: rootedURL(relativePath: $0.relativePath, root: lease.rootURL),
                            relativePath: $0.relativePath
                        )
                    },
                    destination: destination
                )
                let preflight = try await recoveryEngine.preflight(request)
                try Task.checkCancellation()
                let defaults = Dictionary(uniqueKeysWithValues: preflight.conflicts.map { conflict in
                    let defaultChoice: RecoveryConflictChoice = conflict.allowedChoices.contains(.keepBoth)
                        ? .keepBoth
                        : .skip
                    return (conflict.id, defaultChoice)
                })
                recoveryReview = RecoveryReview(
                    request: request,
                    preflight: preflight,
                    choices: defaults,
                    applyToAll: nil
                )
                recoveryActivity = .idle
            } catch is CancellationError {
                recoveryActivity = .idle
                await endRecoveryLease()
            } catch {
                recoveryActivity = .idle
                presentedIssue = .recovery(error)
                await endRecoveryLease()
            }
        }
    }

    private func receive(_ progress: RecoveryProgress) {
        recoveryActivity = .copying(
            completedBytes: progress.completedBytes,
            totalBytes: progress.totalBytes,
            itemName: progress.itemName
        )
    }

    private func invalidateBrowsing() {
        cancelVersionChange()
        prefetchTask?.cancel()
        catalogTask?.cancel()
        browseTask?.cancel()
        catalogGeneration += 1
        browseGeneration += 1
        isLoadingDirectory = false
    }

    private func reserveItemsRevision() -> Int {
        revisionCounter += 1
        return revisionCounter
    }

    private func publishItems(_ newItems: [BrowserItem]) {
        itemsRevision = reserveItemsRevision()
        items = newItems
        updateVisibleItems()
    }

    private func updateVisibleItems() {
        listingTask?.cancel()
        listingGeneration += 1
        let generation = listingGeneration
        let revision = itemsRevision
        let requestedItems = items
        let requestedSort = sortOrder
        let query = searchText
        guard !items.isEmpty else {
            visibleItems = []
            isUpdatingVisibleItems = false
            return
        }
        isUpdatingVisibleItems = true
        listingTask = Task {
            do {
                let result = try await listingProcessor.results(
                    for: requestedItems, revision: revision,
                    sortOrder: requestedSort, searchText: query
                )
                try Task.checkCancellation()
                guard generation == listingGeneration else { return }
                visibleItems = result
                selectedItemIDs.formIntersection(Set(result.map(\.id)))
                isUpdatingVisibleItems = false
            } catch {
                // Superseded filtering must never replace the latest results.
                if generation == listingGeneration { isUpdatingVisibleItems = false }
            }
        }
    }

    private func releaseActiveLease() async {
        if let activeLease {
            self.activeLease = nil
            await activeLease.release()
        }
    }

    private func releaseLeases() async {
        await releaseActiveLease()
        if let finderLease {
            self.finderLease = nil
            await finderLease.release()
        }
        await endRecoveryLease()
    }

    private func endRecoveryLease() async {
        if let recoveryLease {
            self.recoveryLease = nil
            await recoveryLease.release()
        }
    }

    private func rootedURL(relativePath: String, root: URL) -> URL {
        relativePath.split(separator: "/").reduce(root) {
            $0.appendingPathComponent(String($1))
        }
    }
}

actor MountedVolumeDiscoveryService {
    func candidateNetworkVolumes() -> [URL] {
        let keys: [URLResourceKey] = [.volumeIsLocalKey]
        let volumes = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) ?? []
        return volumes.filter { url in
            (try? url.resourceValues(forKeys: Set(keys)).volumeIsLocal) == false
        }
    }
}

private extension RecoveryOutcome {
    var userFacingSummary: String {
        let copied = copiedCount
        let skipped = skippedCount
        let failed = failedCount
        var parts = ["Recovered \(copied) item\(copied == 1 ? "" : "s")"]
        if skipped > 0 { parts.append("\(skipped) skipped") }
        if failed > 0 { parts.append("\(failed) failed") }
        let cancelled = results.reduce(into: 0) { count, result in
            if case .cancelled = result.status { count += 1 }
        }
        if cancelled > 0 { parts.append("\(cancelled) cancelled") }

        var summary = parts.joined(separator: ", ") + "."
        let details = results.compactMap { result -> String? in
            switch result.status {
            case let .failed(message): "\(result.relativePath): \(message)"
            case .cancelled: "\(result.relativePath): cancelled"
            default: nil
            }
        }
        if !details.isEmpty {
            summary += " " + details.prefix(3).joined(separator: " · ")
            if details.count > 3 { summary += " · And \(details.count - 3) more." }
        }
        return summary
    }
}
