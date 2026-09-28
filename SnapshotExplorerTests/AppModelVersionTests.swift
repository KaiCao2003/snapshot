import Foundation
import Testing
@testable import SnapshotExplorer

@MainActor
struct AppModelVersionTests {
    @Test(arguments: [true, false])
    func olderSelectionSkipsSnapshotsMissingTheShareFolder(usingArrow: Bool) async throws {
        let fixture = try VersionFixture(missing: [0, 1])
        defer { fixture.remove() }
        let model = try await fixture.openModel()

        if usingArrow {
            model.stepSnapshot(older: true)
        } else {
            model.selectSnapshot(id: fixture.tokens[0])
        }

        try await waitForVersionFixture { !model.isChangingVersion }
        #expect(model.displayedSnapshot?.id == fixture.tokens[2])
        #expect(model.selectedSnapshotID == fixture.tokens[2])
        #expect(model.items.map(\.name) == ["historical-2.txt"])
        #expect(model.unavailableSnapshotIDs == Set(fixture.tokens.prefix(2)))
        #expect(fixture.runner.probedTokens == fixture.tokens)
        #expect(model.presentedIssue == nil)
        await model.shutdown()
    }

    @Test(arguments: [true, false])
    func newerSelectionSkipsMissingSnapshotInTheRequestedDirection(usingArrow: Bool) async throws {
        let fixture = try VersionFixture(missing: [1])
        defer { fixture.remove() }
        let model = try await fixture.openModel()
        model.selectSnapshot(id: fixture.tokens[2])
        try await waitForVersionFixture { !model.isChangingVersion }
        #expect(model.displayedSnapshot?.id == fixture.tokens[2])

        if usingArrow {
            model.stepSnapshot(older: false)
        } else {
            model.selectSnapshot(id: fixture.tokens[1])
        }

        try await waitForVersionFixture { !model.isChangingVersion }
        #expect(model.displayedSnapshot?.id == fixture.tokens[0])
        #expect(model.selectedSnapshotID == fixture.tokens[0])
        #expect(model.items.map(\.name) == ["historical-0.txt"])
        #expect(model.unavailableSnapshotIDs == [fixture.tokens[1]])
        #expect(fixture.runner.probedTokens == [fixture.tokens[2], fixture.tokens[1], fixture.tokens[0]])
        #expect(model.presentedIssue == nil)
        await model.shutdown()
    }

    @Test func exhaustingOlderSnapshotsLeavesThePresentFolderUsable() async throws {
        let fixture = try VersionFixture(missing: [0, 1, 2])
        defer { fixture.remove() }
        let model = try await fixture.openModel()
        model.stepSnapshot(older: true)

        try await waitForVersionFixture { !model.isChangingVersion }
        #expect(model.displayedSnapshot == nil && model.selectedSnapshotID == nil)
        #expect(model.items.map(\.name) == ["present.txt"])
        #expect(model.contentState == .ready)
        #expect(model.unavailableSnapshotIDs == Set(fixture.tokens))
        #expect(fixture.runner.probedTokens == fixture.tokens)
        #expect(model.versionNotice != nil)
        #expect(model.presentedIssue == nil)
        await model.shutdown()
    }

    @Test func newerArrowReturnsToPresentWhenAllNewerSnapshotsAreUnavailable() async throws {
        let fixture = try VersionFixture(missing: [0, 1])
        defer { fixture.remove() }
        let model = try await fixture.openModel()
        model.selectSnapshot(id: fixture.tokens[2])
        try await waitForVersionFixture { !model.isChangingVersion }
        #expect(model.displayedSnapshot?.id == fixture.tokens[2])
        model.stepSnapshot(older: false)

        try await waitForVersionFixture { !model.isChangingVersion }
        #expect(model.displayedSnapshot == nil && model.selectedSnapshotID == nil)
        #expect(model.items.map(\.name) == ["present.txt"])
        #expect(model.unavailableSnapshotIDs == Set(fixture.tokens.prefix(2)))
        #expect(model.presentedIssue == nil)
        await model.shutdown()
    }

    @Test func lateMountCannotReplaceTheLastSelectedVersion() async throws {
        let fixture = try VersionFixture()
        defer { fixture.remove() }
        let model = try await fixture.openModel()
        let gate = VersionMountGate()
        fixture.runner.hold(fixture.tokens[2], at: gate)

        model.selectSnapshot(id: fixture.tokens[2])
        try await waitForVersionFixture { await gate.hasArrived }
        #expect(model.items.map(\.name) == ["present.txt"])
        #expect(model.displayedSnapshot == nil)
        model.selectSnapshot(id: fixture.tokens[0])
        try await waitForVersionFixture { !model.isChangingVersion }
        #expect(model.displayedSnapshot?.id == fixture.tokens[0])

        await gate.open()
        try await waitForVersionFixture { fixture.runner.unmountedTokens.contains(fixture.tokens[2]) }
        #expect(model.displayedSnapshot?.id == fixture.tokens[0])
        #expect(model.selectedSnapshotID == fixture.tokens[0])
        #expect(model.items.map(\.name) == ["historical-0.txt"])
        #expect(model.presentedIssue == nil)
        #expect(await fixture.manager.activeLeaseCount == 1)
        await model.shutdown()
    }

    @Test func cancellingAMountKeepsTheDisplayedHistoricalVersion() async throws {
        let fixture = try VersionFixture()
        defer { fixture.remove() }
        let model = try await fixture.openModel()
        model.selectSnapshot(id: fixture.tokens[2])
        try await waitForVersionFixture { !model.isChangingVersion }
        let displayedItems = model.items
        let gate = VersionMountGate()
        fixture.runner.hold(fixture.tokens[1], at: gate)

        model.selectSnapshot(id: fixture.tokens[1])
        try await waitForVersionFixture { await gate.hasArrived }
        #expect(model.displayedSnapshot?.id == fixture.tokens[2])
        #expect(model.items == displayedItems)
        model.cancelVersionChange()
        #expect(!model.isChangingVersion)
        #expect(model.selectedSnapshotID == fixture.tokens[2])
        #expect(model.items == displayedItems)

        await gate.open()
        try await waitForVersionFixture { fixture.runner.unmountedTokens.contains(fixture.tokens[1]) }
        #expect(model.displayedSnapshot?.id == fixture.tokens[2])
        #expect(model.items == displayedItems)
        #expect(model.contentState == .ready)
        #expect(model.presentedIssue == nil)
        #expect(await fixture.manager.activeLeaseCount == 1)
        await model.shutdown()
    }
}

@MainActor
private func waitForVersionFixture(_ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !(await condition()) {
        guard ContinuousClock.now < deadline else {
            throw NSError(domain: "AppModelVersionTests.Timeout", code: 1)
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

private struct VersionFixture {
    let root: URL
    let tokens = [
        "@GMT-2026.09.28-12.00.00",
        "@GMT-2026.09.27-12.00.00",
        "@GMT-2026.09.26-12.00.00",
    ]
    let mount: LiveSMBMount
    let runner: VersionCommandRunner
    let manager: SnapshotMountManager

    init(missing: Set<Int> = []) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppModelVersionTests-\(UUID().uuidString)", isDirectory: true)
        let live = root.appendingPathComponent("live", isDirectory: true)
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        try Data("present".utf8).write(to: live.appendingPathComponent("present.txt"))
        mount = LiveSMBMount(
            mountPoint: live,
            fileSystemID: SMBFileSystemID(first: 11, second: 22),
            source: try SMBMountSource(validating: "//fixture@server.example/share/project")
        )
        let runner = VersionCommandRunner(mount: mount, tokens: tokens, missing: missing)
        self.runner = runner
        manager = SnapshotMountManager(
            commandRunner: runner,
            mountRoot: root.appendingPathComponent("mounts", isDirectory: true),
            inspectFileSystem: { try runner.inspect($0) }
        )
    }

    @MainActor
    func openModel() async throws -> AppModel {
        let model = AppModel(
            resolver: LiveSMBMountResolver(commandRunner: runner),
            catalog: SnapshotCatalog(commandRunner: runner),
            mountManager: manager,
            recoveryEngine: RecoveryEngine()
        )
        model.addOrReplace(mount)
        model.selectShare(mount.id)
        try await waitForVersionFixture {
            model.catalogState == .ready && model.contentState == .ready && !model.isLoadingDirectory
        }
        return model
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private actor VersionMountGate {
    private(set) var hasArrived = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func wait() async {
        hasArrived = true
        if isOpen { return }
        // Model a system mount completing after its caller has cancelled.
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

private final class VersionCommandRunner: SMBCommandRunning, @unchecked Sendable {
    private struct MountedVersion {
        let token: String
        let source: String
    }

    private let lock = NSLock()
    private let mount: LiveSMBMount
    private let tokens: [String]
    private let missing: Set<Int>
    private var mounted: [String: MountedVersion] = [:]
    private var gates: [String: VersionMountGate] = [:]
    private var probes: [String] = []
    private var unmounted: [String] = []

    init(mount: LiveSMBMount, tokens: [String], missing: Set<Int>) {
        self.mount = mount
        self.tokens = tokens
        self.missing = missing
    }

    var probedTokens: [String] { lock.withLock { probes } }
    var unmountedTokens: [String] { lock.withLock { unmounted } }

    func hold(_ token: String, at gate: VersionMountGate) {
        lock.withLock { gates[token] = gate }
    }

    func inspect(_ url: URL) throws -> SMBMountStat {
        if url.standardizedFileURL == mount.mountPoint {
            return SMBMountStat(mountPoint: mount.mountPoint, mountedFrom: mount.source.rawValue,
                                fileSystemType: "smbfs", fileSystemID: mount.fileSystemID, isReadOnly: false)
        }
        if let version = lock.withLock({ mounted[url.path] }) {
            return SMBMountStat(mountPoint: url.standardizedFileURL, mountedFrom: version.source,
                                fileSystemType: "smbfs", fileSystemID: SMBFileSystemID(first: 33, second: 44),
                                isReadOnly: true)
        }
        return try SMBSystemInspection.mountedFileSystem(containing: url)
    }

    func run(_ executable: SMBSystemExecutable, arguments: [String], timeout: TimeInterval) async throws -> SMBCommandResult {
        var output = Data()
        switch executable {
        case .mount:
            let token = String(arguments[3].split(separator: ",")
                .first { $0.hasPrefix("snapshot=") }!.dropFirst("snapshot=".count))
            let source = arguments[arguments.count - 2]
            let destination = URL(fileURLWithPath: arguments.last!, isDirectory: true)
            let isProbe = source == mount.source.shareRootRawValue
            let gate = lock.withLock { () -> VersionMountGate? in
                if isProbe { probes.append(token) }
                return gates.removeValue(forKey: token)
            }
            if let gate { await gate.wait() }
            let index = tokens.firstIndex(of: token)!
            if !missing.contains(index) {
                let folder = isProbe ? destination.appendingPathComponent("project", isDirectory: true) : destination
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data(token.utf8).write(to: folder.appendingPathComponent("historical-\(index).txt"))
            }
            lock.withLock { mounted[destination.path] = MountedVersion(token: token, source: source) }
        case .smbutil:
            if arguments[0] == "snapshot" {
                var catalog: [String: Any] = ["NumberOfSnapshots": tokens.count, "NumberOfSnapshotsReturned": tokens.count]
                for (index, token) in tokens.enumerated() { catalog[String(index)] = ["GMT": token] }
                output = try JSONSerialization.data(withJSONObject: catalog)
            } else {
                let version = lock.withLock { mounted[arguments[2]]! }
                output = try JSONSerialization.data(withJSONObject: [
                    "SMB_VERSION": "SMB_3.1.1", "SNAPSHOT_MOUNT": true,
                    "VOLUME_RDONLY": true, "SNAPSHOT_TIME": version.token,
                ])
            }
        case .unmount:
            let destination = URL(fileURLWithPath: arguments[0], isDirectory: true)
            for child in try FileManager.default.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil) {
                try FileManager.default.removeItem(at: child)
            }
            lock.withLock {
                if let version = mounted.removeValue(forKey: destination.path) {
                    unmounted.append(version.token)
                }
            }
        }
        return SMBCommandResult(executable: executable, arguments: arguments, exitStatus: 0, standardOutput: output)
    }
}
