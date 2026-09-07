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
    @Published private(set) var snapshots: [SnapshotDescriptor] = []
    @Published private(set) var items: [BrowserItem] = [] {
        didSet {
            itemsRevision += 1
            updateVisibleItems()
        }
    }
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
    @Published private(set) var versionNotice: String?
    @Published private(set) var unavailableSnapshotIDs: Set<String> = []
    @Published private(set) var isChangingVersion = false
    @Published private(set) var recoveryActivity: RecoveryActivity = .idle
    @Published var selectedShareID: String?
    @Published var selectedSnapshotID: String?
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
    private var timeTravelLocation: BrowserLocation = .root
    private var backStack: [BrowserLocation] = []
    private var forwardStack: [BrowserLocation] = []
    private var versionTask: Task<Void, Never>?
    private var catalogTask: Task<Void, Never>?
    private var browseTask: Task<Void, Never>?
    private var listingTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var exitCleanupTask: Task<Void, Never>?
    private var versionGeneration = 0
    private var browseGeneration = 0
    private var catalogGeneration = 0
    private var listingGeneration = 0
    private var itemsRevision = 0
    private var hasStarted = false

    init(
        resolver: LiveSMBMountResolver,
        catalog: SnapshotCatalog,
        mountManager: SnapshotMountManager,
        recoveryEngine: RecoveryEngine
    ) {
        self.resolver = resolver
        self.catalog = catalog
        self.mountManager = mountManager
        self.recoveryEngine = recoveryEngine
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
        guard let selectedSnapshotID,
              let snapshot = snapshots.first(where: { $0.id == selectedSnapshotID }) else { return "Present" }
        return snapshot.date.formatted(date: .abbreviated, time: .standard)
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
        versionTask?.cancel()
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
        await catalogTask?.value
        await browseTask?.value
        await recoveryTask?.value
        versionTask = nil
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
        items = []
        location = .root
        timeTravelLocation = .root
        contentState = .noShare
        catalogState = .idle
        selectedSnapshotID = nil
        displayedSnapshot = nil
        versionNotice = nil
        unavailableSnapshotIDs = []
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
        selectedSnapshotID = nil
        displayedSnapshot = nil
        snapshots = []
        items = []
        location = .root
        timeTravelLocation = .root
        backStack = []
        forwardStack = []
        selectedItemIDs = []
        searchText = ""
        missingLocationMessage = nil
        versionNotice = nil
        unavailableSnapshotIDs = []
        isChangingVersion = false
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
        selectedSnapshotID = nil
        displayedSnapshot = nil
        activeMount = nil
        activeRootURL = nil
        snapshots = []
        items = []
        location = .root
        timeTravelLocation = .root
        backStack = []
        forwardStack = []
        selectedItemIDs = []
        searchText = ""
        missingLocationMessage = nil
        versionNotice = nil
        unavailableSnapshotIDs = []
        isChangingVersion = false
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

    func dismissVersionNotice() {
        versionNotice = nil
    }

    func toggleHiddenFiles() {
        showsHiddenFiles.toggle()
        Task { await loadCurrentFolder() }
    }

    func selectSnapshot(id: String?) {
        guard id != selectedSnapshotID else { return }
        if let id, unavailableSnapshotIDs.contains(id) { return }
        let target = id.flatMap { requestedID in
            snapshots.first { $0.id == requestedID }
        }
        guard id == nil || target != nil else { return }

        isChangingVersion = true
        selectedSnapshotID = id
        versionTask?.cancel()
        browseTask?.cancel()
        browseGeneration += 1
        isLoadingDirectory = false
        versionGeneration += 1
        let generation = versionGeneration
        versionTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(250))
                try Task.checkCancellation()
                await switchVersion(to: target, generation: generation)
            } catch is CancellationError {
                // The next selection owns the progress state.
            } catch {
                finishVersionFailure(error, generation: generation)
            }
        }
    }

    func stepSnapshot(older: Bool) {
        let ids: [String?] = [nil] + snapshots
            .filter { !unavailableSnapshotIDs.contains($0.id) }
            .map(\.id)
        let currentIndex = ids.firstIndex { $0 == selectedSnapshotID } ?? 0
        let delta = older ? 1 : -1
        let nextIndex = min(max(currentIndex + delta, 0), ids.count - 1)
        selectSnapshot(id: ids[nextIndex])
    }

    func open(_ item: BrowserItem) {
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
        let requestedItems = requestedItems ?? selectedItems
        guard !requestedItems.isEmpty else { return }
        Task {
            do {
                var urls = requestedItems.map(\.url)
                if let snapshot = displayedSnapshot, let mount = activeMount {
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
        unavailableSnapshotIDs = []
        versionNotice = nil
        catalogTask = Task {
            do {
                let loaded = try await catalog.snapshots(for: mount)
                try Task.checkCancellation()
                guard generation == catalogGeneration, activeMount?.id == mount.id else { return }
                snapshots = loaded
                catalogState = .ready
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
        if isChangingVersion {
            versionTask?.cancel()
            versionGeneration += 1
            selectedSnapshotID = displayedSnapshot?.id
            isChangingVersion = false
        }
        browseTask?.cancel()
        browseGeneration += 1
        let generation = browseGeneration
        let requestedLocation = location
        let includesHidden = showsHiddenFiles
        items = []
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
                var loaded: [BrowserItem] = []
                var publication = BrowserPublicationThrottle()
                while let page = try await cursor.next() {
                    try Task.checkCancellation()
                    guard generation == browseGeneration, requestedLocation == location else { return }
                    loaded.append(contentsOf: page)
                    if publication.shouldPublish() {
                        items = loaded
                        contentState = .ready
                    }
                    await Task.yield()
                }
                try Task.checkCancellation()
                guard generation == browseGeneration, requestedLocation == location else { return }
                items = loaded
                selectedItemIDs.formIntersection(Set(loaded.map(\.id)))
                contentState = .ready
            } catch is CancellationError {
                // Superseded navigation owns the state.
            } catch {
                guard generation == browseGeneration else { return }
                items = []
                selectedItemIDs = []
                contentState = .failed(.browsing(error))
            }
        }
        await browseTask?.value
    }

    private func switchVersion(to snapshot: SnapshotDescriptor?, generation: Int) async {
        guard let mount = activeMount else { return }
        let oldLease = activeLease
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
            try Task.checkCancellation()

            let requested = timeTravelLocation
            let nearest = try await browserService.nearestExistingLocation(to: requested, beneath: root)
            let cursor = try await browserService.pageCursor(
                of: nearest.location,
                beneath: root,
                includesHiddenFiles: showsHiddenFiles
            )
            var loaded = try await cursor.next() ?? []
            try Task.checkCancellation()
            guard generation == versionGeneration else {
                if let replacementLease { await replacementLease.release() }
                return
            }

            activeLease = replacementLease
            replacementLease = nil
            activeRootURL = root
            displayedSnapshot = snapshot
            selectedSnapshotID = snapshot?.id
            location = nearest.location
            missingLocationMessage = nearest.exactMatch
                ? nil
                : "This folder did not exist yet. Showing the nearest available parent."
            versionNotice = nil
            items = loaded
            selectedItemIDs.removeAll()
            contentState = .ready
            isChangingVersion = false
            // Remaining pages belong to a folder load, not the version task.
            // Navigation/reload must be able to cancel them independently.
            browseGeneration += 1
            let folderGeneration = browseGeneration
            let displayedLocation = nearest.location
            isLoadingDirectory = true
            browseTask = Task {
                defer {
                    if folderGeneration == browseGeneration { isLoadingDirectory = false }
                }
                do {
                    var publication = BrowserPublicationThrottle()
                    while let page = try await cursor.next() {
                        try Task.checkCancellation()
                        guard folderGeneration == browseGeneration,
                              location == displayedLocation, activeRootURL == root else { return }
                        loaded.append(contentsOf: page)
                        if publication.shouldPublish() { items = loaded }
                        await Task.yield()
                    }
                    try Task.checkCancellation()
                    guard folderGeneration == browseGeneration,
                          location == displayedLocation, activeRootURL == root else { return }
                    items = loaded
                } catch is CancellationError {
                    // A newer folder load owns the displayed rows.
                } catch {
                    guard folderGeneration == browseGeneration else { return }
                    items = []
                    selectedItemIDs = []
                    contentState = .failed(.browsing(error))
                }
            }
            if let oldLease { await oldLease.release() }
        } catch is CancellationError {
            if let replacementLease { await replacementLease.release() }
        } catch {
            if let replacementLease { await replacementLease.release() }
            if let snapshot,
               let mountError = error as? SnapshotMountManagerError,
               case .snapshotDoesNotContainSubpath = mountError {
                finishUnavailableSnapshot(snapshot, error: mountError, generation: generation)
            } else {
                finishVersionFailure(error, generation: generation)
            }
        }
    }

    private func finishUnavailableSnapshot(
        _ snapshot: SnapshotDescriptor,
        error: SnapshotMountManagerError,
        generation: Int
    ) {
        guard generation == versionGeneration else { return }
        unavailableSnapshotIDs.insert(snapshot.id)
        selectedSnapshotID = displayedSnapshot?.id
        isChangingVersion = false
        versionNotice = error.localizedDescription
    }

    private func finishVersionFailure(_ error: Error, generation: Int) {
        guard generation == versionGeneration else { return }
        selectedSnapshotID = displayedSnapshot?.id
        isChangingVersion = false
        presentedIssue = .snapshots(error)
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
        versionTask?.cancel()
        catalogTask?.cancel()
        browseTask?.cancel()
        versionGeneration += 1
        catalogGeneration += 1
        browseGeneration += 1
        isLoadingDirectory = false
        isChangingVersion = false
    }

    private func updateVisibleItems() {
        listingTask?.cancel()
        listingGeneration += 1
        let generation = listingGeneration
        let revision = itemsRevision
        let requestedItems = items
        let requestedSort = sortOrder
        let query = searchText
        if items.isEmpty { visibleItems = [] }
        isUpdatingVisibleItems = !items.isEmpty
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
