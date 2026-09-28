import Foundation
import XCTest
@testable import SnapshotExplorer

final class SMBMountManagerTests: XCTestCase {
    func testCancellingOnlyLeaseWaiterStopsMountAndFreesCapacity() async throws {
        let fixture = try LeaseLifecycleFixture()
        defer { fixture.remove() }
        let started = expectation(description: "Mount started")
        let cancelled = expectation(description: "Mount cancelled")
        let gate = LeaseCommandGate(onArrival: { started.fulfill() }, onCancellation: { cancelled.fulfill() })
        fixture.runner.mountGate = gate
        let manager = fixture.manager(maximumCachedMounts: 1)

        let abandoned = Task { try await manager.lease(snapshot: fixture.snapshot, on: fixture.liveMount) }
        await fulfillment(of: [started], timeout: 2)
        abandoned.cancel()
        await fulfillment(of: [cancelled], timeout: 2)
        await gate.open()
        do {
            _ = try await abandoned.value
            XCTFail("The abandoned version must report cancellation")
        } catch is CancellationError {}

        let nextSnapshot = try SnapshotDescriptor(validating: "@GMT-2026.08.12-21.00.08")
        let lease = try await manager.lease(snapshot: nextSnapshot, on: fixture.liveMount)
        let activeCount = await manager.activeLeaseCount
        XCTAssertEqual(activeCount, 1)
        XCTAssertEqual(fixture.runner.mountCommandCount, 2)
        XCTAssertEqual(lease.snapshot, nextSnapshot)
        await lease.release()
        let issues = await manager.shutdown()
        XCTAssertTrue(issues.isEmpty)
    }

    func testCancellingOneWaiterPreservesMountNeededByAnother() async throws {
        let fixture = try LeaseLifecycleFixture()
        defer { fixture.remove() }
        let started = expectation(description: "Shared mount started")
        let gate = LeaseCommandGate(onArrival: { started.fulfill() })
        fixture.runner.mountGate = gate
        let manager = fixture.manager()

        let first = Task { try await manager.lease(snapshot: fixture.snapshot, on: fixture.liveMount) }
        await fulfillment(of: [started], timeout: 2)
        let second = Task { try await manager.lease(snapshot: fixture.snapshot, on: fixture.liveMount) }
        await waitForPendingLeases(2, in: manager)
        first.cancel()
        await waitForPendingLeases(1, in: manager)
        let cancellationCount = await gate.cancellationCount
        XCTAssertEqual(cancellationCount, 0)
        await gate.open()

        do {
            _ = try await first.value
            XCTFail("The cancelled waiter must not acquire a lease")
        } catch is CancellationError {}
        let lease = try await second.value
        XCTAssertEqual(fixture.runner.mountCommandCount, 1)
        let activeCount = await manager.activeLeaseCount
        XCTAssertEqual(activeCount, 1)
        await lease.release()
        let issues = await manager.shutdown()
        XCTAssertTrue(issues.isEmpty)
    }

    func testConcurrentCachedLeasesStayReservedDuringVerification() async throws {
        let fixture = try LeaseLifecycleFixture()
        defer { fixture.remove() }
        let manager = fixture.manager()
        let initial = try await manager.lease(snapshot: fixture.snapshot, on: fixture.liveMount)
        let started = expectation(description: "Both cached verifications started")
        started.expectedFulfillmentCount = 2
        let gate = LeaseCommandGate(onArrival: { started.fulfill() })
        fixture.runner.verificationGate = gate

        let first = Task { try await manager.lease(snapshot: fixture.snapshot, on: fixture.liveMount) }
        let second = Task { try await manager.lease(snapshot: fixture.snapshot, on: fixture.liveMount) }
        await fulfillment(of: [started], timeout: 2)
        let reservedCount = await manager.activeLeaseCount
        XCTAssertEqual(reservedCount, 3)
        await initial.release()
        if reservedCount == 3 {
            let issues = await manager.ejectUnused()
            XCTAssertTrue(issues.isEmpty)
            XCTAssertEqual(fixture.runner.unmountCommandCount, 0)
        }
        await gate.open()
        let firstLease = try await first.value
        let secondLease = try await second.value
        let activeCount = await manager.activeLeaseCount
        XCTAssertEqual(activeCount, 2)
        await firstLease.release()
        let remainingCount = await manager.activeLeaseCount
        XCTAssertEqual(remainingCount, 1)
        await secondLease.release()
        let issues = await manager.shutdown()
        XCTAssertTrue(issues.isEmpty)
        XCTAssertEqual(fixture.runner.unmountCommandCount, 1)
    }

    func testLateVerificationFailureCannotRemoveReplacementMount() async throws {
        let fixture = try LeaseLifecycleFixture()
        defer { fixture.remove() }
        let manager = fixture.manager()
        let initial = try await manager.lease(snapshot: fixture.snapshot, on: fixture.liveMount)
        let firstStarted = expectation(description: "First cached verification started")
        let firstGate = LeaseCommandGate(onArrival: { firstStarted.fulfill() })
        fixture.runner.verificationGate = firstGate
        let first = Task { try await manager.lease(snapshot: fixture.snapshot, on: fixture.liveMount) }
        await fulfillment(of: [firstStarted], timeout: 2)

        let secondStarted = expectation(description: "Second cached verification started")
        let secondGate = LeaseCommandGate(onArrival: { secondStarted.fulfill() })
        fixture.runner.verificationGate = secondGate
        let second = Task { try await manager.lease(snapshot: fixture.snapshot, on: fixture.liveMount) }
        await fulfillment(of: [secondStarted], timeout: 2)
        await initial.release()

        // Model the old kernel mount disappearing while both status commands
        // are suspended. The first request replaces it before the second fails.
        fixture.runner.removeMount(at: initial.mountPointURL)
        fixture.runner.verificationGate = nil
        await firstGate.open()
        let replacement = try await first.value
        XCTAssertNotEqual(replacement.mountPointURL, initial.mountPointURL)
        await secondGate.open()
        do {
            let unexpected = try await second.value
            await unexpected.release()
            XCTFail("The stale request must not replace the newer cached mount")
        } catch let error as SnapshotMountManagerError {
            guard case .cachedMountChanged = error else {
                return XCTFail("Unexpected stale-verification error: \(error)")
            }
        }
        let activeCount = await manager.activeLeaseCount
        let cachedCount = await manager.cachedMountCount
        XCTAssertEqual(activeCount, 1)
        XCTAssertEqual(cachedCount, 1)
        XCTAssertEqual(fixture.runner.mountCommandCount, 2)
        await replacement.release()
        let issues = await manager.shutdown()
        XCTAssertTrue(issues.isEmpty)
    }

    func testCancelledCachedVerificationDoesNotInvalidateOtherLease() async throws {
        let fixture = try LeaseLifecycleFixture()
        defer { fixture.remove() }
        let manager = fixture.manager()
        let initial = try await manager.lease(snapshot: fixture.snapshot, on: fixture.liveMount)
        let started = expectation(description: "Cached verification started")
        let cancelled = expectation(description: "Cached verification cancelled")
        let gate = LeaseCommandGate(onArrival: { started.fulfill() }, onCancellation: { cancelled.fulfill() })
        fixture.runner.verificationGate = gate
        let abandoned = Task { try await manager.lease(snapshot: fixture.snapshot, on: fixture.liveMount) }
        await fulfillment(of: [started], timeout: 2)
        abandoned.cancel()
        await fulfillment(of: [cancelled], timeout: 2)
        await gate.open()
        do {
            _ = try await abandoned.value
            XCTFail("The cancelled verification must not acquire a lease")
        } catch is CancellationError {}
        let activeCount = await manager.activeLeaseCount
        let cachedCount = await manager.cachedMountCount
        XCTAssertEqual(activeCount, 1)
        XCTAssertEqual(cachedCount, 1)
        XCTAssertEqual(fixture.runner.unmountCommandCount, 0)
        await initial.release()
        let issues = await manager.shutdown()
        XCTAssertTrue(issues.isEmpty)
    }

    private func waitForPendingLeases(_ expected: Int, in manager: SnapshotMountManager) async {
        for _ in 0..<200 {
            if await manager.pendingLeaseCount == expected { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let actual = await manager.pendingLeaseCount
        XCTAssertEqual(actual, expected)
    }

    func testUnsafeStorageSymlinkDoesNotChangeTargetPermissions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SnapshotStorageTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target")
        let link = root.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let issues = await SnapshotMountManager(mountRoot: link).prepareForLaunch()
        XCTAssertFalse(issues.isEmpty)
        let attributes = try FileManager.default.attributesOfItem(atPath: target.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o755)
    }

    func testCacheLimitIsHardCappedAtThreeAndStorageIsPrivate() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnapshotExplorerTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = SnapshotMountManager(
            mountRoot: root,
            maximumCachedMounts: 20,
            idleLifetime: 0
        )
        XCTAssertEqual(manager.maximumCachedMounts, 3)
        XCTAssertEqual(manager.idleLifetime, 1)
        let issues = await manager.prepareForLaunch()
        XCTAssertTrue(issues.isEmpty)

        let attributes = try FileManager.default.attributesOfItem(atPath: root.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func testThrownMountErrorWithExactMountContinuesToVerificationWithoutRetry() async throws {
        let fixture = try MountInvocationFixture()
        defer { fixture.remove() }
        let state = LockedMountInvocationState()
        let runner = AppearingMountRunner(state: state, outcome: .timeout)

        let failures = try await SnapshotMountManager.invokeSnapshotMount(
            snapshot: fixture.snapshot,
            sourceRawValue: fixture.liveMount.source.rawValue,
            liveMount: fixture.liveMount,
            at: fixture.mountPoint,
            commandRunner: runner,
            exactMountExists: { _ in state.isMounted }
        )

        XCTAssertEqual(state.commandCount, 1)
        XCTAssertTrue(state.isMounted)
        XCTAssertEqual(failures, ["simulated mount timeout"])
    }

    func testCancellationUnmountsAppearedMountBeforeThrowingCancellation() async throws {
        let fixture = try MountInvocationFixture()
        defer { fixture.remove() }
        let state = LockedMountInvocationState()
        let runner = AppearingMountRunner(state: state, outcome: .cancel)

        do {
            _ = try await SnapshotMountManager.invokeSnapshotMount(
                snapshot: fixture.snapshot,
                sourceRawValue: fixture.liveMount.source.rawValue,
                liveMount: fixture.liveMount,
                at: fixture.mountPoint,
                commandRunner: runner,
                exactMountExists: { _ in state.isMounted },
                cancellationUnmount: { _ in
                    state.recordUnmount(succeeded: true)
                    return nil
                }
            )
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected only after the appeared mount was reconciled.
        }

        XCTAssertEqual(state.commandCount, 1)
        XCTAssertEqual(state.unmountCount, 1)
        XCTAssertFalse(state.isMounted)
    }

    func testFailedCancellationUnmountIsReportedAndRetainedMountConsumesCapacity() async throws {
        let fixture = try MountInvocationFixture()
        defer { fixture.remove() }
        let state = LockedMountInvocationState()
        let runner = AppearingMountRunner(state: state, outcome: .cancel)

        do {
            _ = try await SnapshotMountManager.invokeSnapshotMount(
                snapshot: fixture.snapshot,
                sourceRawValue: fixture.liveMount.source.rawValue,
                liveMount: fixture.liveMount,
                at: fixture.mountPoint,
                commandRunner: runner,
                exactMountExists: { _ in state.isMounted },
                cancellationUnmount: { _ in
                    state.recordUnmount(succeeded: false)
                    return "device busy"
                }
            )
            XCTFail("Expected retained-mount error")
        } catch let error as SnapshotMountManagerError {
            guard case let .couldNotEjectCachedMount(detail) = error else {
                return XCTFail("Unexpected manager error: \(error)")
            }
            XCTAssertTrue(detail.contains("device busy"))
        }

        XCTAssertTrue(state.isMounted)
        XCTAssertEqual(state.unmountCount, 1)

        let manager = SnapshotMountManager(
            commandRunner: runner,
            mountRoot: fixture.managerRoot,
            maximumCachedMounts: 1
        )
        await manager.registerRetainedMount(at: fixture.mountPoint)
        let retainedMountCount = await manager.retainedMountCount
        XCTAssertEqual(retainedMountCount, 1)
        do {
            try await manager.makeCacheRoom()
            XCTFail("A retained exact mount must consume the only cache slot")
        } catch let error as SnapshotMountManagerError {
            XCTAssertEqual(error, .cacheCapacityReached(1))
        }
    }
}

private struct MountInvocationFixture {
    let root: URL
    let mountPoint: URL
    let managerRoot: URL
    let snapshot: SnapshotDescriptor
    let liveMount: LiveSMBMount

    init() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnapshotMountInvocation-\(UUID().uuidString)", isDirectory: true)
        let mountPoint = root.appendingPathComponent("mount", isDirectory: true)
        let managerRoot = root.appendingPathComponent("manager", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: false)
        let snapshot = try SnapshotDescriptor(validating: "@GMT-2026.08.13-21.00.08")
        let liveMount = LiveSMBMount(
            mountPoint: URL(fileURLWithPath: "/Volumes/ExampleShare", isDirectory: true),
            fileSystemID: SMBFileSystemID(first: 11, second: 22),
            source: try SMBMountSource(
                validating: "//user@server.example/research/Department/Team/Project"
            )
        )
        self.root = root
        self.mountPoint = mountPoint
        self.managerRoot = managerRoot
        self.snapshot = snapshot
        self.liveMount = liveMount
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private enum AppearingMountOutcome: Sendable {
    case timeout
    case cancel
}

private struct AppearingMountRunner: SMBCommandRunning {
    let state: LockedMountInvocationState
    let outcome: AppearingMountOutcome

    func run(
        _ executable: SMBSystemExecutable,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> SMBCommandResult {
        state.recordMountCommand()
        switch outcome {
        case .timeout:
            throw SimulatedMountError.timeout
        case .cancel:
            throw CancellationError()
        }
    }
}

private enum SimulatedMountError: LocalizedError, Sendable {
    case timeout

    var errorDescription: String? { "simulated mount timeout" }
}

private final class LockedMountInvocationState: @unchecked Sendable {
    private let lock = NSLock()
    private var mounted = false
    private var commands = 0
    private var unmounts = 0

    var isMounted: Bool {
        lock.withLock { mounted }
    }

    var commandCount: Int {
        lock.withLock { commands }
    }

    var unmountCount: Int {
        lock.withLock { unmounts }
    }

    func recordMountCommand() {
        lock.withLock {
            commands += 1
            mounted = true
        }
    }

    func recordUnmount(succeeded: Bool) {
        lock.withLock {
            unmounts += 1
            if succeeded { mounted = false }
        }
    }
}

private struct LeaseLifecycleFixture: Sendable {
    let root: URL
    let snapshot: SnapshotDescriptor
    let liveMount: LiveSMBMount
    let runner: LeaseLifecycleRunner

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnapshotLeaseLifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        snapshot = try SnapshotDescriptor(validating: "@GMT-2026.08.13-21.00.08")
        liveMount = LiveSMBMount(
            mountPoint: root.appendingPathComponent("live", isDirectory: true),
            fileSystemID: SMBFileSystemID(first: 11, second: 22),
            source: try SMBMountSource(validating: "//user@server.example/share")
        )
        runner = LeaseLifecycleRunner(liveMount: liveMount)
    }

    func manager(maximumCachedMounts: Int = 3) -> SnapshotMountManager {
        SnapshotMountManager(
            commandRunner: runner,
            mountRoot: root.appendingPathComponent("mounts", isDirectory: true),
            maximumCachedMounts: maximumCachedMounts,
            inspectFileSystem: { try runner.inspect($0) }
        )
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private actor LeaseCommandGate {
    private var isOpen = false
    private var waiting: [UUID: CheckedContinuation<Void, Error>] = [:]
    private let onArrival: @Sendable () -> Void
    private let onCancellation: @Sendable () -> Void
    private(set) var cancellationCount = 0

    init(
        onArrival: @escaping @Sendable () -> Void = {},
        onCancellation: @escaping @Sendable () -> Void = {}
    ) {
        self.onArrival = onArrival
        self.onCancellation = onCancellation
    }

    func wait() async throws {
        try Task.checkCancellation()
        if isOpen { return }
        let id = UUID()
        onArrival()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiting[id] = $0 }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    func open() {
        isOpen = true
        let continuations = waiting.values
        waiting.removeAll()
        for continuation in continuations { continuation.resume() }
    }

    private func cancel(_ id: UUID) {
        guard let continuation = waiting.removeValue(forKey: id) else { return }
        cancellationCount += 1
        onCancellation()
        continuation.resume(throwing: CancellationError())
    }
}

private final class LeaseLifecycleRunner: SMBCommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private let liveMount: LiveSMBMount
    private var mounted: [String: String] = [:]
    private var mountCommands = 0
    private var unmountCommands = 0
    private var storedMountGate: LeaseCommandGate?
    private var storedVerificationGate: LeaseCommandGate?

    init(liveMount: LiveSMBMount) { self.liveMount = liveMount }

    var mountGate: LeaseCommandGate? {
        get { lock.withLock { storedMountGate } }
        set { lock.withLock { storedMountGate = newValue } }
    }

    var verificationGate: LeaseCommandGate? {
        get { lock.withLock { storedVerificationGate } }
        set { lock.withLock { storedVerificationGate = newValue } }
    }

    var mountCommandCount: Int { lock.withLock { mountCommands } }
    var unmountCommandCount: Int { lock.withLock { unmountCommands } }

    func removeMount(at url: URL) {
        _ = lock.withLock { mounted.removeValue(forKey: url.path) }
    }

    func inspect(_ url: URL) throws -> SMBMountStat {
        if url.standardizedFileURL == liveMount.mountPoint {
            return SMBMountStat(
                mountPoint: liveMount.mountPoint,
                mountedFrom: liveMount.source.rawValue,
                fileSystemType: "smbfs",
                fileSystemID: liveMount.fileSystemID,
                isReadOnly: false
            )
        }
        if lock.withLock({ mounted[url.path] != nil }) {
            return SMBMountStat(
                mountPoint: url.standardizedFileURL,
                mountedFrom: liveMount.source.rawValue,
                fileSystemType: "smbfs",
                fileSystemID: SMBFileSystemID(first: 33, second: 44),
                isReadOnly: true
            )
        }
        return try SMBSystemInspection.mountedFileSystem(containing: url)
    }

    func run(
        _ executable: SMBSystemExecutable,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> SMBCommandResult {
        var output = Data()
        switch executable {
        case .mount:
            lock.withLock { mountCommands += 1 }
            if let gate = mountGate { try await gate.wait() }
            try Task.checkCancellation()
            let token = arguments[3].split(separator: ",")
                .first { $0.hasPrefix("snapshot=") }!.dropFirst("snapshot=".count)
            lock.withLock { mounted[arguments.last!] = String(token) }
        case .smbutil:
            if let gate = verificationGate { try await gate.wait() }
            try Task.checkCancellation()
            guard let token = lock.withLock({ mounted[arguments[2]] }) else {
                return SMBCommandResult(
                    executable: executable,
                    arguments: arguments,
                    exitStatus: 1,
                    standardError: Data("Snapshot mount disappeared".utf8)
                )
            }
            output = try JSONSerialization.data(withJSONObject: [
                "SMB_VERSION": "SMB_3.1.1",
                "SNAPSHOT_MOUNT": true,
                "VOLUME_RDONLY": true,
                "SNAPSHOT_TIME": token,
            ])
        case .unmount:
            lock.withLock {
                unmountCommands += 1
                mounted.removeValue(forKey: arguments[0])
            }
        }
        return SMBCommandResult(
            executable: executable,
            arguments: arguments,
            exitStatus: 0,
            standardOutput: output
        )
    }
}
