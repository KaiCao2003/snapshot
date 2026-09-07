import Foundation
import XCTest
@testable import SnapshotExplorer

final class SMBMountManagerTests: XCTestCase {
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
