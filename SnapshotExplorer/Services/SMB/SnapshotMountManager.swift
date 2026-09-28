import Darwin
import Foundation

public actor SnapshotMountManager {
    typealias FileSystemInspector = @Sendable (URL) throws -> SMBMountStat

    private struct CacheKey: Hashable, Sendable {
        let sourceFingerprint: String
        let liveFileSystemID: SMBFileSystemID
        let liveMountPointPath: String
        let snapshotToken: String
    }

    private struct CacheEntry: Sendable {
        let registryID: UUID
        let rootURL: URL
        let browsingRootURL: URL
        let snapshot: SnapshotDescriptor
        let liveMount: LiveSMBMount
        let mountedFileSystemID: SMBFileSystemID
        var leaseIDs: Set<UUID>
        var lastAccess: Date
    }

    private struct RegistryRecord: Codable, Hashable, Sendable {
        let id: UUID
        let mountPath: String
        let sourceFingerprint: String
        let snapshotToken: String
        let createdAt: Date
    }

    private struct RegistryDocument: Codable, Sendable {
        let version: Int
        var mounts: [RegistryRecord]
    }

    private struct MountOperation: Sendable {
        let id: UUID
        let record: RegistryRecord
        let task: Task<MountedSnapshot, Error>
        var waiterIDs: Set<UUID>
    }

    private struct MountedSnapshot: Sendable {
        let rootURL: URL
        let browsingRootURL: URL
        let snapshot: SnapshotDescriptor
        let liveMount: LiveSMBMount
        let mountedFileSystemID: SMBFileSystemID
        let registryID: UUID
    }

    private struct EjectionOperation: Sendable {
        let id: UUID
        let entry: CacheEntry
        let task: Task<EjectionOutcome, Never>
    }

    private enum EjectionOutcome: Sendable {
        case unmounted
        case failed(String)
    }

    private let commandRunner: any SMBCommandRunning
    private let inspectFileSystem: FileSystemInspector
    public nonisolated let mountRoot: URL
    public nonisolated let maximumCachedMounts: Int
    public nonisolated let idleLifetime: TimeInterval

    private var storageLoaded = false
    private var registry: [UUID: RegistryRecord] = [:]
    private var entries: [CacheKey: CacheEntry] = [:]
    private var mountOperations: [CacheKey: MountOperation] = [:]
    private var ejectionOperations: [CacheKey: EjectionOperation] = [:]
    private var expirationTasks: [CacheKey: Task<Void, Never>] = [:]
    /// App-owned exact mounts that could not be verified or ejected safely.
    /// They are deliberately not leasable, but still consume a hard cache slot
    /// so repeated failures can never exceed the three-mount safety limit.
    private var retainedMountPaths: Set<String> = []
    private var didPrepareForLaunch = false

    public init(
        commandRunner: any SMBCommandRunning = POSIXCommandRunner(),
        mountRoot: URL? = nil,
        maximumCachedMounts: Int = 3,
        idleLifetime: TimeInterval = 90
    ) {
        self.commandRunner = commandRunner
        self.inspectFileSystem = SMBSystemInspection.mountedFileSystem
        self.mountRoot = (mountRoot ?? Self.defaultMountRoot()).standardizedFileURL
        self.maximumCachedMounts = min(3, max(1, maximumCachedMounts))
        self.idleLifetime = idleLifetime.isFinite ? max(1, idleLifetime) : 90
    }

    init(
        commandRunner: any SMBCommandRunning,
        mountRoot: URL,
        maximumCachedMounts: Int = 3,
        idleLifetime: TimeInterval = 90,
        inspectFileSystem: @escaping FileSystemInspector
    ) {
        self.commandRunner = commandRunner
        self.inspectFileSystem = inspectFileSystem
        self.mountRoot = mountRoot.standardizedFileURL
        self.maximumCachedMounts = min(3, max(1, maximumCachedMounts))
        self.idleLifetime = idleLifetime.isFinite ? max(1, idleLifetime) : 90
    }

    public var cachedMountCount: Int { entries.count }
    public var activeLeaseCount: Int {
        entries.values.reduce(into: 0) { $0 += $1.leaseIDs.count }
    }
    var retainedMountCount: Int { retainedMountPaths.count }
    var pendingLeaseCount: Int {
        mountOperations.values.reduce(into: 0) { $0 += $1.waiterIDs.count }
    }

    /// Reconciles the crash-recovery registry and normally ejects every stale,
    /// app-owned snapshot mount before the first browsing lease is requested.
    @discardableResult
    public func prepareForLaunch() async -> [SnapshotMountCleanupIssue] {
        var issues: [SnapshotMountCleanupIssue] = []
        var inspectedMountPaths: Set<String> = []
        do {
            try loadStorageIfNeeded()
        } catch {
            return [.init(path: mountRoot.path, message: error.localizedDescription)]
        }
        guard !didPrepareForLaunch else { return [] }
        didPrepareForLaunch = true
        let records = registry.values.sorted { $0.createdAt < $1.createdAt }
        for record in records {
            guard let candidate = safeURL(for: record) else {
                registry.removeValue(forKey: record.id)
                issues.append(.init(path: record.mountPath, message: "Ignored an unsafe registry path."))
                continue
            }

            guard FileManager.default.fileExists(atPath: candidate.path) else {
                registry.removeValue(forKey: record.id)
                continue
            }

            if isExactMountPoint(candidate) {
                inspectedMountPaths.insert(candidate.path)
                let verification = await Self.verifyMountedSnapshot(
                    at: candidate,
                    expectedToken: record.snapshotToken,
                    commandRunner: commandRunner,
                    inspectFileSystem: inspectFileSystem
                )
                guard verification == nil else {
                    registerRetainedMount(at: candidate)
                    issues.append(.init(path: candidate.path, message: verification!))
                    continue
                }
                let outcome = await Self.unmount(candidate, commandRunner: commandRunner, inspectFileSystem: inspectFileSystem)
                switch outcome {
                case .unmounted:
                    retainedMountPaths.remove(candidate.standardizedFileURL.path)
                    if Self.removeEmptyOwnedDirectory(candidate) {
                        registry.removeValue(forKey: record.id)
                    } else {
                        issues.append(.init(
                            path: candidate.path,
                            message: "The stale mount was ejected, but its non-empty directory was retained."
                        ))
                    }
                case let .failed(message):
                    registerRetainedMount(at: candidate)
                    issues.append(.init(path: candidate.path, message: message))
                }
            } else if Self.removeEmptyOwnedDirectory(candidate) {
                registry.removeValue(forKey: record.id)
            } else {
                issues.append(.init(
                    path: candidate.path,
                    message: "An app-owned stale mount directory is not empty and was retained."
                ))
            }
        }

        // Mounting and registry persistence cannot be one atomic operation.
        // Consult the kernel mount table as well so a crash or quarantined
        // registry cannot strand an otherwise untracked app-owned mount.
        do {
            let orphanedMounts = try SMBSystemInspection.mountedFileSystems().filter {
                $0.fileSystemType == "smbfs" &&
                    $0.mountPoint.deletingLastPathComponent().standardizedFileURL == mountRoot &&
                    UUID(uuidString: $0.mountPoint.lastPathComponent) != nil &&
                    SMBSystemInspection.isContained($0.mountPoint, by: mountRoot) &&
                    !inspectedMountPaths.contains($0.mountPoint.path)
            }
            for mounted in orphanedMounts {
                guard mounted.isReadOnly else {
                    registerRetainedMount(at: mounted.mountPoint)
                    issues.append(.init(
                        path: mounted.mountPoint.path,
                        message: "An unregistered SMB mount is not read-only and was retained."
                    ))
                    continue
                }
                if let verification = await Self.verifyMountedSnapshot(
                    at: mounted.mountPoint,
                    expectedToken: nil,
                    commandRunner: commandRunner,
                    inspectFileSystem: inspectFileSystem
                ) {
                    registerRetainedMount(at: mounted.mountPoint)
                    issues.append(.init(path: mounted.mountPoint.path, message: verification))
                    continue
                }
                switch await Self.unmount(mounted.mountPoint, commandRunner: commandRunner, inspectFileSystem: inspectFileSystem) {
                case .unmounted:
                    retainedMountPaths.remove(mounted.mountPoint.standardizedFileURL.path)
                    if !Self.removeEmptyOwnedDirectory(mounted.mountPoint) {
                        issues.append(.init(
                            path: mounted.mountPoint.path,
                            message: "The orphaned snapshot was ejected, but its non-empty directory was retained."
                        ))
                    }
                case let .failed(message):
                    registerRetainedMount(at: mounted.mountPoint)
                    issues.append(.init(path: mounted.mountPoint.path, message: message))
                }
            }
        } catch {
            issues.append(.init(
                path: mountRoot.path,
                message: "Orphaned snapshot mounts could not be reconciled: \(error.localizedDescription)"
            ))
        }
        do {
            try persistRegistry()
        } catch {
            issues.append(.init(path: registryURL.path, message: error.localizedDescription))
        }
        return issues
    }

    public func lease(
        snapshot: SnapshotDescriptor,
        on liveMount: LiveSMBMount
    ) async throws -> SnapshotLease {
        try Task.checkCancellation()
        try loadStorageIfNeeded()
        try validate(liveMount: liveMount)
        let key = CacheKey(
            sourceFingerprint: liveMount.sourceFingerprint,
            liveFileSystemID: liveMount.fileSystemID,
            liveMountPointPath: liveMount.mountPoint.standardizedFileURL.path,
            snapshotToken: snapshot.token
        )

        if let ejection = ejectionOperations[key] {
            let outcome = await ejection.task.value
            finalizeEjection(key: key, operation: ejection, outcome: outcome)
            return try await lease(snapshot: snapshot, on: liveMount)
        }

        if var entry = entries[key] {
            // Reserve the lease before verification suspends the actor. Other
            // requests and releases must update the current reference count.
            let lease = makeLease(for: key, entry: &entry)
            do {
                let verification = await Self.verifyMountedSnapshot(
                    at: entry.rootURL,
                    expectedToken: entry.snapshot.token,
                    expectedFileSystemID: entry.mountedFileSystemID,
                    expectedSource: entry.liveMount.source,
                    commandRunner: commandRunner,
                    inspectFileSystem: inspectFileSystem
                )
                try Task.checkCancellation()
                guard entries[key]?.registryID == entry.registryID else {
                    throw SnapshotMountManagerError.cachedMountChanged(
                        "The cached snapshot was invalidated during verification."
                    )
                }
                if let verification {
                    expirationTasks.removeValue(forKey: key)?.cancel()
                    entries.removeValue(forKey: key)
                    if !isExactMountPoint(entry.rootURL) {
                        registry.removeValue(forKey: entry.registryID)
                        _ = Self.removeEmptyOwnedDirectory(entry.rootURL)
                        try persistRegistry()
                        await lease.release()
                        return try await self.lease(snapshot: snapshot, on: liveMount)
                    }
                    registerRetainedMount(at: entry.rootURL)
                    throw SnapshotMountManagerError.cachedMountChanged(verification)
                }
                return lease
            } catch {
                await lease.release()
                throw error
            }
        }

        if let operation = mountOperations[key] {
            if operation.task.isCancelled {
                try await settleMountOperation(key: key, operation: operation)
                try Task.checkCancellation()
                return try await lease(snapshot: snapshot, on: liveMount)
            }
            try await waitForMount(key: key, operation: operation)
            return try await lease(snapshot: snapshot, on: liveMount)
        }

        try await makeCacheRoom()
        try Task.checkCancellation()
        // Cache eviction can suspend this actor while another caller starts
        // the same mount. Reuse it instead of overwriting its operation.
        if entries[key] != nil || mountOperations[key] != nil || ejectionOperations[key] != nil {
            return try await lease(snapshot: snapshot, on: liveMount)
        }
        let record = try prepareMountDirectory(for: key)
        let task = Task {
            try await Self.mountAndVerify(
                snapshot: snapshot,
                liveMount: liveMount,
                at: URL(fileURLWithPath: record.mountPath, isDirectory: true),
                registryID: record.id,
                commandRunner: commandRunner,
                inspectFileSystem: inspectFileSystem
            )
        }
        let operation = MountOperation(id: UUID(), record: record, task: task, waiterIDs: [])
        mountOperations[key] = operation
        try await waitForMount(key: key, operation: operation)
        return try await lease(snapshot: snapshot, on: liveMount)
    }

    private func waitForMount(key: CacheKey, operation: MountOperation) async throws {
        let waiterID = UUID()
        mountOperations[key]?.waiterIDs.insert(waiterID)
        try await withTaskCancellationHandler {
            do {
                let mounted = try await operation.task.value
                try finishMountOperation(key: key, operation: operation, result: mounted)
            } catch {
                try finishFailedMountOperation(key: key, operation: operation)
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                if let managerError = error as? SnapshotMountManagerError { throw managerError }
                throw SnapshotMountManagerError.mountFailed(error.localizedDescription)
            }
            try Task.checkCancellation()
        } onCancel: {
            Task { await self.cancelMountWaiter(key: key, operationID: operation.id, waiterID: waiterID) }
        }
    }

    private func cancelMountWaiter(key: CacheKey, operationID: UUID, waiterID: UUID) {
        guard var operation = mountOperations[key], operation.id == operationID else { return }
        operation.waiterIDs.remove(waiterID)
        mountOperations[key] = operation
        if operation.waiterIDs.isEmpty { operation.task.cancel() }
    }

    private func settleMountOperation(key: CacheKey, operation: MountOperation) async throws {
        do {
            let mounted = try await operation.task.value
            try finishMountOperation(key: key, operation: operation, result: mounted)
        } catch {
            try finishFailedMountOperation(key: key, operation: operation)
        }
    }

    /// Ejects every currently unused cache entry. Active leases are untouched.
    @discardableResult
    public func ejectUnused() async -> [SnapshotMountCleanupIssue] {
        var issues: [SnapshotMountCleanupIssue] = []
        let keys = entries
            .filter { $0.value.leaseIDs.isEmpty }
            .map(\.key)
        for key in keys {
            if let issue = await ejectEntry(for: key) { issues.append(issue) }
        }
        return issues
    }

    /// Cancels pending mount attempts, then normally ejects every unused mount.
    /// Leased mounts are deliberately never force-unmounted.
    @discardableResult
    public func shutdown() async -> [SnapshotMountCleanupIssue] {
        expirationTasks.values.forEach { $0.cancel() }
        expirationTasks.removeAll()
        var issues: [SnapshotMountCleanupIssue] = []
        let operations = Array(mountOperations.map { ($0.key, $0.value) })
        operations.forEach { $0.1.task.cancel() }
        for (key, operation) in operations {
            do {
                let mounted = try await operation.task.value
                try finishMountOperation(key: key, operation: operation, result: mounted)
            } catch {
                do {
                    try finishFailedMountOperation(key: key, operation: operation)
                } catch {
                    issues.append(.init(path: operation.record.mountPath, message: error.localizedDescription))
                }
            }
        }
        issues.append(contentsOf: await ejectUnused())
        return issues
    }

    fileprivate func releaseLease(_ leaseID: UUID) async {
        guard let key = entries.first(where: { $0.value.leaseIDs.contains(leaseID) })?.key,
              var entry = entries[key] else { return }
        entry.leaseIDs.remove(leaseID)
        entry.lastAccess = Date()
        entries[key] = entry
        if entry.leaseIDs.isEmpty { scheduleExpiration(for: key, lastAccess: entry.lastAccess) }
    }

    private func makeLease(for key: CacheKey, entry: inout CacheEntry) -> SnapshotLease {
        expirationTasks.removeValue(forKey: key)?.cancel()
        let leaseID = UUID()
        entry.leaseIDs.insert(leaseID)
        entry.lastAccess = Date()
        entries[key] = entry
        return SnapshotLease(
            id: leaseID,
            rootURL: entry.browsingRootURL,
            mountPointURL: entry.rootURL,
            snapshot: entry.snapshot,
            liveMount: entry.liveMount,
            manager: self
        )
    }

    func makeCacheRoom() async throws {
        while Self.occupiedMountSlotCount(
            entries: entries.count,
            mounting: mountOperations.count,
            ejecting: ejectionOperations.count,
            retained: retainedMountPaths.count
        ) >= maximumCachedMounts {
            if let cancelled = mountOperations.first(where: { $0.value.task.isCancelled }) {
                try await settleMountOperation(key: cancelled.key, operation: cancelled.value)
                continue
            }
            if let ejection = ejectionOperations.first {
                let outcome = await ejection.value.task.value
                finalizeEjection(key: ejection.key, operation: ejection.value, outcome: outcome)
                continue
            }
            guard let candidate = entries
                .filter({ $0.value.leaseIDs.isEmpty })
                .min(by: { $0.value.lastAccess < $1.value.lastAccess }) else {
                throw SnapshotMountManagerError.cacheCapacityReached(maximumCachedMounts)
            }
            if let issue = await ejectEntry(for: candidate.key) {
                throw SnapshotMountManagerError.couldNotEjectCachedMount(issue.message)
            }
        }
    }

    private func ejectEntry(for key: CacheKey) async -> SnapshotMountCleanupIssue? {
        if let existing = ejectionOperations[key] {
            let outcome = await existing.task.value
            return finalizeEjection(key: key, operation: existing, outcome: outcome)
        }
        guard let entry = entries[key], entry.leaseIDs.isEmpty else { return nil }
        expirationTasks.removeValue(forKey: key)?.cancel()
        entries.removeValue(forKey: key)
        let operation = EjectionOperation(
            id: UUID(),
            entry: entry,
            task: Task { await Self.unmountVerified(entry, commandRunner: commandRunner, inspectFileSystem: inspectFileSystem) }
        )
        ejectionOperations[key] = operation
        let outcome = await operation.task.value
        return finalizeEjection(key: key, operation: operation, outcome: outcome)
    }

    @discardableResult
    private func finalizeEjection(
        key: CacheKey,
        operation: EjectionOperation,
        outcome: EjectionOutcome
    ) -> SnapshotMountCleanupIssue? {
        guard ejectionOperations[key]?.id == operation.id else { return nil }
        ejectionOperations.removeValue(forKey: key)
        switch outcome {
        case .unmounted:
            guard Self.removeEmptyOwnedDirectory(operation.entry.rootURL) else {
                return SnapshotMountCleanupIssue(
                    path: operation.entry.rootURL.path,
                    message: "The snapshot was ejected, but its non-empty directory was retained."
                )
            }
            registry.removeValue(forKey: operation.entry.registryID)
            do {
                try persistRegistry()
                return nil
            } catch {
                return SnapshotMountCleanupIssue(
                    path: operation.entry.rootURL.path,
                    message: "The snapshot was ejected, but the recovery registry could not be saved: \(error.localizedDescription)"
                )
            }
        case let .failed(message):
            entries[key] = operation.entry
            scheduleExpiration(for: key, lastAccess: operation.entry.lastAccess)
            return SnapshotMountCleanupIssue(path: operation.entry.rootURL.path, message: message)
        }
    }

    private func scheduleExpiration(for key: CacheKey, lastAccess: Date) {
        expirationTasks.removeValue(forKey: key)?.cancel()
        let nanoseconds = UInt64(min(idleLifetime, 86_400) * 1_000_000_000)
        expirationTasks[key] = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            await self?.expire(key: key, expectedLastAccess: lastAccess)
        }
    }

    private func expire(key: CacheKey, expectedLastAccess: Date) async {
        guard let entry = entries[key],
              entry.leaseIDs.isEmpty,
              entry.lastAccess == expectedLastAccess else { return }
        _ = await ejectEntry(for: key)
    }

    private func finishMountOperation(
        key: CacheKey,
        operation: MountOperation,
        result: MountedSnapshot
    ) throws {
        guard mountOperations[key]?.id == operation.id else { return }
        mountOperations.removeValue(forKey: key)
        retainedMountPaths.remove(result.rootURL.standardizedFileURL.path)
        entries[key] = CacheEntry(
            registryID: result.registryID,
            rootURL: result.rootURL,
            browsingRootURL: result.browsingRootURL,
            snapshot: result.snapshot,
            liveMount: result.liveMount,
            mountedFileSystemID: result.mountedFileSystemID,
            leaseIDs: [],
            lastAccess: Date()
        )
        scheduleExpiration(for: key, lastAccess: entries[key]!.lastAccess)
    }

    private func finishFailedMountOperation(key: CacheKey, operation: MountOperation) throws {
        guard mountOperations[key]?.id == operation.id else { return }
        mountOperations.removeValue(forKey: key)
        let url = URL(fileURLWithPath: operation.record.mountPath, isDirectory: true)
        if isExactMountPoint(url) {
            registerRetainedMount(at: url)
            return
        }
        retainedMountPaths.remove(url.standardizedFileURL.path)
        if !isExactMountPoint(url), Self.removeEmptyOwnedDirectory(url) {
            registry.removeValue(forKey: operation.record.id)
            try persistRegistry()
        }
        // If a timed-out command left a mount behind, retain its registry entry
        // for launch reconciliation rather than deleting or force-unmounting it.
    }

    func registerRetainedMount(at url: URL) {
        retainedMountPaths.insert(url.standardizedFileURL.path)
    }

    static func occupiedMountSlotCount(
        entries: Int,
        mounting: Int,
        ejecting: Int,
        retained: Int
    ) -> Int {
        max(0, entries) + max(0, mounting) + max(0, ejecting) + max(0, retained)
    }

    private func prepareMountDirectory(for key: CacheKey) throws -> RegistryRecord {
        let id = UUID()
        let url = mountRoot.appendingPathComponent(id.uuidString, isDirectory: true)
        guard SMBSystemInspection.isContained(url, by: mountRoot),
              url.deletingLastPathComponent().standardizedFileURL == mountRoot else {
            throw SnapshotMountManagerError.unsafeMountDirectory
        }
        do {
            try FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw SnapshotMountManagerError.cannotCreateMountDirectory(error.localizedDescription)
        }
        guard SMBSystemInspection.isOwnedDirectory(url, requireEmpty: true) else {
            throw SnapshotMountManagerError.unsafeMountDirectory
        }
        let record = RegistryRecord(
            id: id,
            mountPath: url.path,
            sourceFingerprint: key.sourceFingerprint,
            snapshotToken: key.snapshotToken,
            createdAt: Date()
        )
        registry[id] = record
        do {
            try persistRegistry()
        } catch {
            registry.removeValue(forKey: id)
            _ = Self.removeEmptyOwnedDirectory(url)
            throw error
        }
        return record
    }

    private func isExactMountPoint(_ url: URL) -> Bool {
        Self.isExactMountPoint(url, inspectFileSystem: inspectFileSystem)
    }

    private static func isExactMountPoint(_ url: URL, inspectFileSystem: FileSystemInspector) -> Bool {
        guard let information = try? inspectFileSystem(url) else { return false }
        return information.mountPoint.standardizedFileURL == url.standardizedFileURL
    }

    private func validate(liveMount: LiveSMBMount) throws {
        let current: SMBMountStat
        do {
            current = try inspectFileSystem(liveMount.mountPoint)
        } catch {
            throw SnapshotMountManagerError.liveShareUnavailable
        }
        guard current.mountPoint == liveMount.mountPoint.standardizedFileURL,
              current.fileSystemType == "smbfs",
              current.fileSystemID == liveMount.fileSystemID,
              let source = try? SMBMountSource(validating: current.mountedFrom),
              source.fingerprint == liveMount.sourceFingerprint else {
            throw SnapshotMountManagerError.liveShareChanged
        }
    }

    private func loadStorageIfNeeded() throws {
        guard !storageLoaded else { return }
        let manager = FileManager.default
        do {
            try manager.createDirectory(
                at: mountRoot,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw SnapshotMountManagerError.storageUnavailable(error.localizedDescription)
        }
        guard SMBSystemInspection.isOwnedDirectory(mountRoot, requireEmpty: false) else {
            throw SnapshotMountManagerError.unsafeMountRoot
        }
        do {
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mountRoot.path)
        } catch {
            throw SnapshotMountManagerError.storageUnavailable(error.localizedDescription)
        }

        let url = registryURL
        if manager.fileExists(atPath: url.path) {
            do {
                let data = try Data(contentsOf: url)
                let document = try JSONDecoder().decode(RegistryDocument.self, from: data)
                guard document.version == 1 else { throw SnapshotMountManagerError.unsupportedRegistry }
                registry = Dictionary(document.mounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            } catch {
                let backup = mountRoot.appendingPathComponent(
                    "mount-registry.corrupt-\(UUID().uuidString).json",
                    isDirectory: false
                )
                do {
                    try manager.moveItem(at: url, to: backup)
                } catch {
                    throw SnapshotMountManagerError.invalidRegistry(error.localizedDescription)
                }
                registry = [:]
            }
        }
        storageLoaded = true
    }

    private var registryURL: URL {
        mountRoot.appendingPathComponent("mount-registry.json", isDirectory: false)
    }

    private func persistRegistry() throws {
        let document = RegistryDocument(
            version: 1,
            mounts: registry.values.sorted { $0.createdAt < $1.createdAt }
        )
        do {
            let data = try JSONEncoder().encode(document)
            try data.write(to: registryURL, options: [.atomic])
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: registryURL.path
            )
        } catch {
            throw SnapshotMountManagerError.registryWriteFailed(error.localizedDescription)
        }
    }

    private func safeURL(for record: RegistryRecord) -> URL? {
        let url = URL(fileURLWithPath: record.mountPath, isDirectory: true).standardizedFileURL
        guard url.deletingLastPathComponent().standardizedFileURL == mountRoot,
              url.lastPathComponent == record.id.uuidString,
              SMBSystemInspection.isContained(url, by: mountRoot),
              (try? SnapshotDescriptor(validating: record.snapshotToken)) != nil,
              record.sourceFingerprint.count == 64,
              record.sourceFingerprint.utf8.allSatisfy({
                  (0x30...0x39).contains($0) || (0x61...0x66).contains($0)
              }) else { return nil }
        return url
    }

    private static func mountAndVerify(
        snapshot: SnapshotDescriptor,
        liveMount: LiveSMBMount,
        at mountPoint: URL,
        registryID: UUID,
        commandRunner: any SMBCommandRunning,
        inspectFileSystem: @escaping FileSystemInspector
    ) async throws -> MountedSnapshot {
        do {
            return try await performMountAndVerify(
                snapshot: snapshot,
                liveMount: liveMount,
                at: mountPoint,
                registryID: registryID,
                commandRunner: commandRunner,
                inspectFileSystem: inspectFileSystem
            )
        } catch {
            guard Task.isCancelled else { throw error }
            if isExactMountPoint(mountPoint, inspectFileSystem: inspectFileSystem) {
                switch await unmountIgnoringCancellation(mountPoint, commandRunner: commandRunner, inspectFileSystem: inspectFileSystem) {
                case .unmounted:
                    break
                case let .failed(message):
                    throw SnapshotMountManagerError.couldNotEjectCachedMount(
                        "A cancelled snapshot mount was retained because it could not be ejected normally. \(message)"
                    )
                }
            }
            throw CancellationError()
        }
    }

    private static func performMountAndVerify(
        snapshot: SnapshotDescriptor,
        liveMount: LiveSMBMount,
        at mountPoint: URL,
        registryID: UUID,
        commandRunner: any SMBCommandRunning,
        inspectFileSystem: @escaping FileSystemInspector
    ) async throws -> MountedSnapshot {
        guard SMBSystemInspection.isOwnedDirectory(mountPoint, requireEmpty: true) else {
            throw SnapshotMountManagerError.unsafeMountDirectory
        }

        // OneFS reports shadow copies for the entire SMB share. Probe the share
        // root first so a timestamp belonging to a sibling folder is rejected
        // quickly instead of letting mount_smbfs stall on a nonexistent
        // submount. This private probe is never leased to UI code.
        let shareRootSource: SMBMountSource
        do {
            shareRootSource = try SMBMountSource(validating: liveMount.source.shareRootRawValue)
        } catch {
            throw SnapshotMountManagerError.mountFailed(error.localizedDescription)
        }
        let probeFailures = try await invokeSnapshotMount(
            snapshot: snapshot,
            sourceRawValue: shareRootSource.rawValue,
            liveMount: liveMount,
            at: mountPoint,
            commandRunner: commandRunner,
            exactMountExists: { isExactMountPoint($0, inspectFileSystem: inspectFileSystem) },
            inspectFileSystem: inspectFileSystem
        )
        var mountedInformation = try await verifiedMountInformation(
            at: mountPoint,
            snapshot: snapshot,
            expectedSource: shareRootSource,
            invocationFailures: probeFailures,
            commandRunner: commandRunner,
            inspectFileSystem: inspectFileSystem
        )

        do {
            _ = try scopedBrowsingRoot(
                within: mountPoint,
                source: liveMount.source,
                snapshot: snapshot
            )
        } catch {
            switch await unmount(mountPoint, commandRunner: commandRunner, inspectFileSystem: inspectFileSystem) {
            case .unmounted:
                throw error
            case let .failed(message):
                throw SnapshotMountManagerError.couldNotEjectCachedMount(
                    "The snapshot did not contain the selected folder, and its temporary volume could not be ejected. \(message)"
                )
            }
        }

        // A root source needs no narrower remount. For a Finder submount,
        // replace the probe with the exact validated source so Finder and every
        // lease are physically unable to navigate into sibling share folders.
        if !liveMount.source.subpathComponents.isEmpty {
            switch await unmount(mountPoint, commandRunner: commandRunner, inspectFileSystem: inspectFileSystem) {
            case .unmounted:
                break
            case let .failed(message):
                throw SnapshotMountManagerError.couldNotEjectCachedMount(
                    "The temporary share-root probe could not be ejected. \(message)"
                )
            }
            guard SMBSystemInspection.isOwnedDirectory(mountPoint, requireEmpty: true) else {
                throw SnapshotMountManagerError.unsafeMountDirectory
            }

            let exactFailures = try await invokeSnapshotMount(
                snapshot: snapshot,
                sourceRawValue: liveMount.source.rawValue,
                liveMount: liveMount,
                at: mountPoint,
                commandRunner: commandRunner,
                exactMountExists: { isExactMountPoint($0, inspectFileSystem: inspectFileSystem) },
                inspectFileSystem: inspectFileSystem
            )
            mountedInformation = try await verifiedMountInformation(
                at: mountPoint,
                snapshot: snapshot,
                expectedSource: liveMount.source,
                invocationFailures: exactFailures,
                commandRunner: commandRunner,
                inspectFileSystem: inspectFileSystem
            )
        }

        return MountedSnapshot(
            rootURL: mountPoint,
            browsingRootURL: mountPoint,
            snapshot: snapshot,
            liveMount: liveMount,
            mountedFileSystemID: mountedInformation.fileSystemID,
            registryID: registryID
        )
    }

    static func invokeSnapshotMount(
        snapshot: SnapshotDescriptor,
        sourceRawValue: String,
        liveMount: LiveSMBMount,
        at mountPoint: URL,
        commandRunner: any SMBCommandRunning,
        exactMountExists: @escaping @Sendable (URL) -> Bool = {
            SMBSystemInspection.isExactMountPoint($0)
        },
        cancellationUnmount: (@Sendable (URL) async -> String?)? = nil,
        inspectFileSystem: @escaping FileSystemInspector = SMBSystemInspection.mountedFileSystem
    ) async throws -> [String] {
        let options = [
            "rdonly", "nobrowse", "nodev", "nosuid", "noexec", "soft",
            "nopassprompt", "snapshot=\(snapshot.token)"
        ].joined(separator: ",")
        var failures: [String] = []

        for attempt in 0..<2 {
            try Task.checkCancellation()
            guard SMBSystemInspection.isOwnedDirectory(mountPoint, requireEmpty: true) else {
                throw SnapshotMountManagerError.unsafeMountDirectory
            }
            do {
                let result = try await commandRunner.run(
                    .mount,
                    arguments: [
                        "-t", "smbfs", "-o", options,
                        sourceRawValue, mountPoint.path
                    ],
                    timeout: 60
                )
                if result.succeeded || exactMountExists(mountPoint) {
                    break
                }
                failures.append(
                    result.standardErrorString.smbTrimmedDiagnostic.isEmpty
                        ? "mount exited with status \(result.exitStatus)."
                        : result.standardErrorString.smbTrimmedDiagnostic
                )
            } catch is CancellationError {
                if exactMountExists(mountPoint) {
                    let failure: String?
                    if let cancellationUnmount {
                        failure = await Task.detached(priority: .utility) {
                            await cancellationUnmount(mountPoint)
                        }.value
                    } else {
                        switch await unmountIgnoringCancellation(
                            mountPoint,
                            commandRunner: commandRunner,
                            inspectFileSystem: inspectFileSystem
                        ) {
                        case .unmounted:
                            failure = nil
                        case let .failed(message):
                            failure = message
                        }
                    }
                    if let failure {
                        throw SnapshotMountManagerError.couldNotEjectCachedMount(
                            "A cancelled snapshot mount was retained because it could not be ejected normally. \(failure)"
                        )
                    }
                }
                throw CancellationError()
            } catch {
                failures.append(error.localizedDescription)
                // A command can time out just after the kernel installed the
                // mount. Treat the mount table as authoritative and continue to
                // full source/read-only/snapshot verification instead of
                // retrying against a now non-empty mount point.
                if exactMountExists(mountPoint) { break }
            }

            if attempt == 0, !exactMountExists(mountPoint) {
                try await Task.sleep(for: .milliseconds(450))
                try Task.checkCancellation()
                guard let current = try? inspectFileSystem(liveMount.mountPoint),
                      current.mountPoint == liveMount.mountPoint,
                      current.fileSystemID == liveMount.fileSystemID,
                      current.fileSystemType == "smbfs",
                      let currentSource = try? SMBMountSource(validating: current.mountedFrom),
                      currentSource.fingerprint == liveMount.sourceFingerprint else {
                    throw SnapshotMountManagerError.liveShareChanged
                }
            }
        }
        return failures
    }

    private static func unmountIgnoringCancellation(
        _ mountPoint: URL,
        commandRunner: any SMBCommandRunning,
        inspectFileSystem: @escaping FileSystemInspector
    ) async -> EjectionOutcome {
        await Task.detached(priority: .utility) {
            await Self.unmount(mountPoint, commandRunner: commandRunner, inspectFileSystem: inspectFileSystem)
        }.value
    }

    private static func verifiedMountInformation(
        at mountPoint: URL,
        snapshot: SnapshotDescriptor,
        expectedSource: SMBMountSource,
        invocationFailures: [String],
        commandRunner: any SMBCommandRunning,
        inspectFileSystem: @escaping FileSystemInspector
    ) async throws -> SMBMountStat {
        if let verificationError = await verifyMountedSnapshot(
            at: mountPoint,
            expectedToken: snapshot.token,
            expectedFileSystemID: nil,
            expectedSource: expectedSource,
            commandRunner: commandRunner,
            inspectFileSystem: inspectFileSystem
        ) {
            var detail = invocationFailures.last.map { "\($0) \(verificationError)" } ?? verificationError
            if isExactMountPoint(mountPoint, inspectFileSystem: inspectFileSystem),
               case let .failed(message) = await unmount(mountPoint, commandRunner: commandRunner, inspectFileSystem: inspectFileSystem) {
                detail += " The unverified volume was retained because it could not be ejected normally: \(message)"
            }
            throw SnapshotMountManagerError.mountVerificationFailed(detail)
        }

        guard let information = try? inspectFileSystem(mountPoint),
              information.mountPoint == mountPoint.standardizedFileURL else {
            _ = await unmount(mountPoint, commandRunner: commandRunner, inspectFileSystem: inspectFileSystem)
            throw SnapshotMountManagerError.mountVerificationFailed(
                "The historical volume identity changed during verification."
            )
        }
        return information
    }

    /// Converts a share-wide shadow-copy mount back into the exact folder the
    /// user selected in Finder. Every component is inspected without following
    /// symbolic links, so the browser can never escape to a sibling share path.
    private static func scopedBrowsingRoot(
        within mountedShareRoot: URL,
        source: SMBMountSource,
        snapshot: SnapshotDescriptor
    ) throws -> URL {
        var candidate = mountedShareRoot.standardizedFileURL
        for component in source.subpathComponents {
            candidate.appendPathComponent(component, isDirectory: true)
            guard SMBSystemInspection.isContained(candidate, by: mountedShareRoot) else {
                throw SnapshotMountManagerError.unsafeSnapshotSubpath
            }

            var information = stat()
            let status = candidate.path.withCString { Darwin.lstat($0, &information) }
            guard status == 0 else {
                if errno == ENOENT || errno == ENOTDIR {
                    throw SnapshotMountManagerError.snapshotDoesNotContainSubpath(
                        snapshot.token,
                        source.subpathComponents.joined(separator: "/")
                    )
                }
                throw SnapshotMountManagerError.snapshotSubpathUnavailable(
                    String(cString: strerror(errno))
                )
            }
            guard (information.st_mode & S_IFMT) == S_IFDIR else {
                throw SnapshotMountManagerError.unsafeSnapshotSubpath
            }
        }
        return candidate
    }

    /// Returns a diagnostic on failure and `nil` only for a verified SMB,
    /// read-only, server-reported snapshot mount.
    private static func verifyMountedSnapshot(
        at mountPoint: URL,
        expectedToken: String?,
        expectedFileSystemID: SMBFileSystemID? = nil,
        expectedSource: SMBMountSource? = nil,
        commandRunner: any SMBCommandRunning,
        inspectFileSystem: @escaping FileSystemInspector
    ) async -> String? {
        guard let information = try? inspectFileSystem(mountPoint),
              information.mountPoint == mountPoint.standardizedFileURL,
              information.fileSystemType == "smbfs" else {
            return "The expected SMB snapshot volume is not mounted."
        }
        guard information.isReadOnly else { return "The mounted volume is not read-only." }
        if let expectedFileSystemID, information.fileSystemID != expectedFileSystemID {
            return "The snapshot volume identity changed while it was cached."
        }
        if let expectedSource {
            guard let actualSource = try? SMBMountSource(validating: information.mountedFrom),
                  actualSource.user == expectedSource.user,
                  actualSource.server.caseInsensitiveCompare(expectedSource.server) == .orderedSame,
                  actualSource.shareName.caseInsensitiveCompare(expectedSource.shareName) == .orderedSame,
                  actualSource.subpathComponents == expectedSource.subpathComponents else {
                return "The mounted snapshot came from a different SMB share."
            }
        }

        do {
            let result = try await commandRunner.run(
                .smbutil,
                arguments: ["statshares", "-m", mountPoint.path, "-f", "JSON"],
                timeout: 20
            )
            guard result.succeeded else {
                return result.standardErrorString.smbTrimmedDiagnostic.isEmpty
                    ? "macOS could not verify the snapshot mount."
                    : result.standardErrorString.smbTrimmedDiagnostic
            }
            let status = try SMBStatSharesParser.parse(result.standardOutput)
            guard status.isSnapshotMount else { return "The server did not report a snapshot mount." }
            // OneFS reports VOLUME_RDONLY=false even for an @GMT mount that the
            // macOS kernel has mounted MNT_RDONLY. The kernel flag above is the
            // enforced write barrier; statshares supplies the independent
            // SNAPSHOT_MOUNT and SNAPSHOT_TIME identity checks.
            if let expectedToken {
                guard let reportedTime = status.snapshotTime,
                      let reportedSnapshot = try? SnapshotDescriptor(validating: reportedTime) else {
                    return "The server did not report a valid snapshot time."
                }
                guard reportedSnapshot.token == expectedToken else {
                    return "The server mounted a different snapshot than requested."
                }
            }
            return nil
        } catch {
            return "macOS could not verify the snapshot mount: \(error.localizedDescription)"
        }
    }

    private static func unmount(
        _ mountPoint: URL,
        commandRunner: any SMBCommandRunning,
        inspectFileSystem: @escaping FileSystemInspector
    ) async -> EjectionOutcome {
        guard isExactMountPoint(mountPoint, inspectFileSystem: inspectFileSystem) else { return .unmounted }
        do {
            let result = try await commandRunner.run(
                .unmount,
                arguments: [mountPoint.path],
                timeout: 30
            )
            if !isExactMountPoint(mountPoint, inspectFileSystem: inspectFileSystem) { return .unmounted }
            let diagnostic = result.standardErrorString.smbTrimmedDiagnostic
            return .failed(diagnostic.isEmpty
                ? "The snapshot volume could not be ejected normally."
                : diagnostic)
        } catch {
            // Reconcile timeout/cancellation with actual mount state; the tool
            // may have completed just as the timeout fired.
            if !isExactMountPoint(mountPoint, inspectFileSystem: inspectFileSystem) { return .unmounted }
            return .failed("The snapshot volume could not be ejected normally: \(error.localizedDescription)")
        }
    }

    private static func unmountVerified(
        _ entry: CacheEntry,
        commandRunner: any SMBCommandRunning,
        inspectFileSystem: @escaping FileSystemInspector
    ) async -> EjectionOutcome {
        guard isExactMountPoint(entry.rootURL, inspectFileSystem: inspectFileSystem) else { return .unmounted }
        if let verification = await verifyMountedSnapshot(
            at: entry.rootURL,
            expectedToken: entry.snapshot.token,
            expectedFileSystemID: entry.mountedFileSystemID,
            expectedSource: entry.liveMount.source,
            commandRunner: commandRunner,
            inspectFileSystem: inspectFileSystem
        ) {
            return .failed("Refused to eject a mount whose identity changed. \(verification)")
        }
        return await unmount(entry.rootURL, commandRunner: commandRunner, inspectFileSystem: inspectFileSystem)
    }

    private static func removeEmptyOwnedDirectory(_ url: URL) -> Bool {
        guard SMBSystemInspection.isOwnedDirectory(url, requireEmpty: true) else { return false }
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            return false
        }
    }

    private nonisolated static func defaultMountRoot() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support
            .appendingPathComponent("com.senzailab.SnapshotExplorer", isDirectory: true)
            .appendingPathComponent("SnapshotMounts", isDirectory: true)
    }
}

/// A reference-counted claim on a historical mount. Call `release()` when an
/// operation completes; deinitialization is a fallback that releases it too.
public final class SnapshotLease: @unchecked Sendable, Identifiable {
    public let id: UUID
    /// The share-relative folder that callers are allowed to browse.
    public let rootURL: URL
    /// The private, share-wide SMB volume used to back `rootURL`.
    public let mountPointURL: URL
    public let snapshot: SnapshotDescriptor
    public let liveMount: LiveSMBMount

    private let manager: SnapshotMountManager
    private let lock = NSLock()
    private var released = false

    fileprivate init(
        id: UUID,
        rootURL: URL,
        mountPointURL: URL,
        snapshot: SnapshotDescriptor,
        liveMount: LiveSMBMount,
        manager: SnapshotMountManager
    ) {
        self.id = id
        self.rootURL = rootURL
        self.mountPointURL = mountPointURL
        self.snapshot = snapshot
        self.liveMount = liveMount
        self.manager = manager
    }

    public func release() async {
        guard markReleased() else { return }
        await manager.releaseLease(id)
    }

    deinit {
        guard markReleased() else { return }
        let manager = manager
        let id = id
        Task { await manager.releaseLease(id) }
    }

    private func markReleased() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !released else { return false }
        released = true
        return true
    }
}

public struct SnapshotMountCleanupIssue: Hashable, Sendable, Identifiable {
    public let id: UUID
    public let path: String
    public let message: String

    public init(id: UUID = UUID(), path: String, message: String) {
        self.id = id
        self.path = path
        self.message = message
    }
}

public enum SnapshotMountManagerError: Error, Equatable, LocalizedError, Sendable {
    case storageUnavailable(String)
    case unsafeMountRoot
    case invalidRegistry(String)
    case unsupportedRegistry
    case registryWriteFailed(String)
    case liveShareUnavailable
    case liveShareChanged
    case cacheCapacityReached(Int)
    case cachedMountChanged(String)
    case couldNotEjectCachedMount(String)
    case cannotCreateMountDirectory(String)
    case unsafeMountDirectory
    case unsafeSnapshotSubpath
    case snapshotDoesNotContainSubpath(String, String)
    case snapshotSubpathUnavailable(String)
    case mountFailed(String)
    case mountVerificationFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .storageUnavailable(detail): "Snapshot mount storage is unavailable. \(detail)"
        case .unsafeMountRoot: "The snapshot mount storage is not an app-owned directory."
        case let .invalidRegistry(detail): "The snapshot mount registry is invalid. \(detail)"
        case .unsupportedRegistry: "The snapshot mount registry was written by an unsupported version."
        case let .registryWriteFailed(detail): "The snapshot mount registry could not be saved. \(detail)"
        case .liveShareUnavailable: "The live SMB share is no longer connected. Reconnect it in Finder."
        case .liveShareChanged: "The SMB share was reconnected or changed. Select it again."
        case let .cacheCapacityReached(limit):
            "All \(limit) snapshot slots are in use. Close Finder windows using historical files or wait for recovery to finish."
        case let .cachedMountChanged(detail):
            "A cached historical volume changed identity and was left mounted for safety. Quit the app, close anything using it, then reopen Snapshot Explorer. \(detail)"
        case let .couldNotEjectCachedMount(detail): "A cached snapshot could not be ejected. \(detail)"
        case let .cannotCreateMountDirectory(detail): "A private snapshot mount directory could not be created. \(detail)"
        case .unsafeMountDirectory: "The private snapshot mount directory failed its safety checks."
        case .unsafeSnapshotSubpath:
            "The historical folder path failed its containment checks."
        case let .snapshotDoesNotContainSubpath(_, subpath):
            "This version does not include \(subpath.split(separator: "/").last.map(String.init) ?? "the selected folder"). It belongs to another folder on this OneFS share."
        case let .snapshotSubpathUnavailable(detail):
            "The historical folder could not be inspected safely. \(detail)"
        case let .mountFailed(detail):
            "The snapshot could not be mounted. \(detail)"
        case let .mountVerificationFailed(detail): "The historical volume failed read-only verification. \(detail)"
        }
    }
}
