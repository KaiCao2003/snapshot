import Foundation
import Testing
@testable import SnapshotExplorer

@MainActor
struct AppModelVersionTests {
    @Test func foregroundSelectionJoinsPrefetchWithoutBlockingTheLiveFolder() async throws {
        let fixture = try VersionFixture()
        defer { fixture.remove() }
        let gate = VersionMountGate()
        fixture.runner.hold(fixture.tokens[0], at: gate)
        let model = try await fixture.openModel(enableSnapshotPrefetch: true)
        try await waitForVersionFixture { await gate.hasArrived }

        #expect(model.catalogState == .ready)
        #expect(model.contentState == .ready)
        #expect(model.items.map(\.name) == ["present.txt"])
        #expect(!model.isLoadingDirectory && !model.isChangingVersion)
        #expect(model.displayedSnapshot == nil)
        model.selectSnapshot(id: fixture.tokens[0])
        try await waitForVersionFixture { await fixture.manager.pendingLeaseCount == 2 }
        #expect(model.items.map(\.name) == ["present.txt"])

        await gate.open()
        try await waitForVersionFixture { !model.isChangingVersion }
        #expect(model.displayedSnapshot?.id == fixture.tokens[0])
        #expect(model.items.map(\.name) == ["historical-0.txt"])
        #expect(fixture.runner.requestedTokens.filter { $0 == fixture.tokens[0] }.count == 1)
        #expect(model.presentedIssue == nil)
        await model.shutdown()
    }

    @Test func foregroundSelectionCancelsUnrelatedPrefetchWhenTheCacheIsFull() async throws {
        let fixture = try VersionFixture(additionalTokens: ["@GMT-2026.09.25-12.00.00"])
        defer { fixture.remove() }
        let gate = VersionMountGate(opensOnCancellation: true)
        fixture.runner.hold(fixture.tokens[2], at: gate)
        let model = try await fixture.openModel(enableSnapshotPrefetch: true)
        let finderLease = try await fixture.manager.lease(snapshot: model.snapshots[0], on: fixture.mount)
        model.selectSnapshot(id: fixture.tokens[1])
        try await waitForVersionFixture {
            let prefetchStarted = await gate.hasArrived
            return !model.isChangingVersion && prefetchStarted
        }
        #expect(model.displayedSnapshot?.id == fixture.tokens[1])
        #expect(await fixture.manager.activeLeaseCount == 2)
        #expect(await fixture.manager.cachedMountCount == 2)
        #expect(await fixture.manager.pendingLeaseCount == 1)

        model.selectSnapshot(id: fixture.tokens[3])
        try await waitForVersionFixture { !model.isChangingVersion }
        #expect(model.displayedSnapshot?.id == fixture.tokens[3])
        #expect(model.items.map(\.name) == ["historical-3.txt"])
        #expect(model.presentedIssue == nil)
        #expect(fixture.runner.unmountedTokens.contains(fixture.tokens[2]))
        #expect(fixture.runner.requestedTokens.filter { $0 == fixture.tokens[3] }.count == 1)
        #expect(await fixture.manager.activeLeaseCount == 2)

        await gate.open()
        await finderLease.release()
        await model.shutdown()
    }

    @Test func navigationAndHiddenFilesRemainUsableDuringAVersionMount() async throws {
        let fixture = try VersionFixture(includesNestedFolder: true)
        defer { fixture.remove() }
        let model = try await fixture.openModel()
        let gate = VersionMountGate()
        fixture.runner.hold(fixture.tokens[0], at: gate)
        model.selectSnapshot(id: fixture.tokens[0])
        try await waitForVersionFixture { await gate.hasArrived }

        model.navigate(to: BrowserLocation(relativePath: "Documents"))
        try await waitForVersionFixture { model.items.map(\.name) == ["live-note.txt"] && !model.isLoadingDirectory }
        #expect(model.isChangingVersion)
        #expect(model.displayedSnapshot == nil)
        model.toggleHiddenFiles()
        try await waitForVersionFixture {
            Set(model.items.map(\.name)) == ["live-note.txt", ".hidden-live.txt"] && !model.isLoadingDirectory
        }
        #expect(model.isChangingVersion)

        await gate.open()
        try await waitForVersionFixture { !model.isChangingVersion && !model.isLoadingDirectory }
        #expect(model.displayedSnapshot?.id == fixture.tokens[0])
        #expect(model.location == BrowserLocation(relativePath: "Documents"))
        #expect(Set(model.items.map(\.name)) == ["historical-note.txt", ".hidden-history.txt"])
        #expect(fixture.runner.requestedTokens == [fixture.tokens[0]])
        #expect(model.presentedIssue == nil)
        await model.shutdown()
    }

    @Test func catalogFilteredHistoryHasCorrectArrowBoundaries() async throws {
        let fixture = try VersionFixture(missing: [1])
        defer { fixture.remove() }
        let model = try await fixture.openModel()
        #expect(model.snapshots.map(\.id) == [fixture.tokens[0], fixture.tokens[2]])
        #expect(model.canStepSnapshot(older: true))
        #expect(!model.canStepSnapshot(older: false))

        model.selectSnapshot(id: fixture.tokens[1])
        #expect(!model.isChangingVersion)
        #expect(fixture.runner.mountCommandCount == 0)
        model.stepSnapshot(older: true)
        try await waitForVersionFixture { !model.isChangingVersion }
        #expect(model.displayedSnapshot?.id == fixture.tokens[0])
        model.stepSnapshot(older: true)
        try await waitForVersionFixture { !model.isChangingVersion }
        #expect(model.displayedSnapshot?.id == fixture.tokens[2])
        #expect(!model.canStepSnapshot(older: true))
        #expect(model.canStepSnapshot(older: false))

        model.stepSnapshot(older: false)
        try await waitForVersionFixture { !model.isChangingVersion }
        #expect(model.displayedSnapshot?.id == fixture.tokens[0])
        model.stepSnapshot(older: false)
        try await waitForVersionFixture { !model.isChangingVersion }
        #expect(model.displayedSnapshot == nil && model.selectedSnapshotID == nil)
        #expect(model.items.map(\.name) == ["present.txt"])
        #expect(!model.canStepSnapshot(older: false))
        #expect(fixture.runner.requestedTokens == [fixture.tokens[0], fixture.tokens[2]])
        #expect(fixture.runner.mountCommandCount == 2)
        #expect(model.presentedIssue == nil)
        await model.shutdown()
    }

    @Test func directSelectionMountsOnlyTheChosenSnapshot() async throws {
        let fixture = try VersionFixture()
        defer { fixture.remove() }
        let model = try await fixture.openModel()
        model.selectSnapshot(id: fixture.tokens[2])

        try await waitForVersionFixture { !model.isChangingVersion }
        #expect(model.displayedSnapshot?.id == fixture.tokens[2])
        #expect(model.selectedSnapshotID == fixture.tokens[2])
        #expect(model.items.map(\.name) == ["historical-2.txt"])
        #expect(fixture.runner.requestedTokens == [fixture.tokens[2]])
        #expect(fixture.runner.mountCommandCount == 1)
        #expect(model.presentedIssue == nil)
        await model.shutdown()
    }

    @Test func emptyCatalogDisablesBothArrowsWithoutMounting() async throws {
        let fixture = try VersionFixture(missing: [0, 1, 2])
        defer { fixture.remove() }
        let model = try await fixture.openModel()
        #expect(model.snapshots.isEmpty)
        #expect(!model.canStepSnapshot(older: true))
        #expect(!model.canStepSnapshot(older: false))
        model.stepSnapshot(older: true)
        model.stepSnapshot(older: false)
        #expect(!model.isChangingVersion)
        #expect(fixture.runner.mountCommandCount == 0)
        #expect(model.items.map(\.name) == ["present.txt"])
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
    let tokens: [String]
    let mount: LiveSMBMount
    let runner: VersionCommandRunner
    let manager: SnapshotMountManager

    init(missing: Set<Int> = [], includesNestedFolder: Bool = false, additionalTokens: [String] = []) throws {
        tokens = [
            "@GMT-2026.09.28-12.00.00",
            "@GMT-2026.09.27-12.00.00",
            "@GMT-2026.09.26-12.00.00",
        ] + additionalTokens
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppModelVersionTests-\(UUID().uuidString)", isDirectory: true)
        let live = root.appendingPathComponent("live", isDirectory: true)
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        try Data("present".utf8).write(to: live.appendingPathComponent("present.txt"))
        if includesNestedFolder {
            let documents = live.appendingPathComponent("Documents", isDirectory: true)
            try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: false)
            try Data("live".utf8).write(to: documents.appendingPathComponent("live-note.txt"))
            try Data("hidden".utf8).write(to: documents.appendingPathComponent(".hidden-live.txt"))
        }
        mount = LiveSMBMount(
            mountPoint: live,
            fileSystemID: SMBFileSystemID(first: 11, second: 22),
            source: try SMBMountSource(validating: "//fixture@server.example/share/project")
        )
        let runner = VersionCommandRunner(mount: mount, tokens: tokens, missing: missing,
                                          includesNestedFolder: includesNestedFolder)
        self.runner = runner
        manager = SnapshotMountManager(
            commandRunner: runner,
            mountRoot: root.appendingPathComponent("mounts", isDirectory: true),
            inspectFileSystem: { try runner.inspect($0) }
        )
    }

    @MainActor
    func openModel(enableSnapshotPrefetch: Bool = false) async throws -> AppModel {
        let model = AppModel(
            resolver: LiveSMBMountResolver(commandRunner: runner),
            catalog: SnapshotCatalog(commandRunner: runner),
            mountManager: manager,
            recoveryEngine: RecoveryEngine(),
            enableSnapshotPrefetch: enableSnapshotPrefetch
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
    private let opensOnCancellation: Bool

    init(opensOnCancellation: Bool = false) {
        self.opensOnCancellation = opensOnCancellation
    }

    func wait() async {
        hasArrived = true
        if isOpen { return }
        // Model a system mount completing after its caller has cancelled.
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation = $0 }
        } onCancel: { [opensOnCancellation] in
            if opensOnCancellation { Task { await self.open() } }
        }
    }

    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

private final class VersionCommandRunner: SMBCommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private let mount: LiveSMBMount
    private let tokens: [String]
    private let missing: Set<Int>
    private let includesNestedFolder: Bool
    private var mounted: [String: String] = [:]
    private var gates: [String: VersionMountGate] = [:]
    private var mountCommands: [String] = []
    private var unmounted: [String] = []

    init(mount: LiveSMBMount, tokens: [String], missing: Set<Int>, includesNestedFolder: Bool) {
        self.mount = mount
        self.tokens = tokens
        self.missing = missing
        self.includesNestedFolder = includesNestedFolder
    }

    var requestedTokens: [String] { lock.withLock { mountCommands } }
    var mountCommandCount: Int { lock.withLock { mountCommands.count } }
    var unmountedTokens: [String] { lock.withLock { unmounted } }

    func hold(_ token: String, at gate: VersionMountGate) {
        lock.withLock { gates[token] = gate }
    }

    func inspect(_ url: URL) throws -> SMBMountStat {
        if url.standardizedFileURL == mount.mountPoint {
            return SMBMountStat(mountPoint: mount.mountPoint, mountedFrom: mount.source.rawValue,
                                fileSystemType: "smbfs", fileSystemID: mount.fileSystemID, isReadOnly: false)
        }
        if lock.withLock({ mounted[url.path] != nil }) {
            return SMBMountStat(mountPoint: url.standardizedFileURL, mountedFrom: mount.source.rawValue,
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
            #expect(arguments[arguments.count - 2] == mount.source.rawValue)
            #expect(arguments[3].split(separator: ",").contains("rdonly"))
            let destination = URL(fileURLWithPath: arguments.last!, isDirectory: true)
            let gate = lock.withLock { () -> VersionMountGate? in
                mountCommands.append(token)
                return gates.removeValue(forKey: token)
            }
            if let gate { await gate.wait() }
            let index = tokens.firstIndex(of: token)!
            #expect(!missing.contains(index))
            try Data(token.utf8).write(to: destination.appendingPathComponent("historical-\(index).txt"))
            if includesNestedFolder {
                let documents = destination.appendingPathComponent("Documents", isDirectory: true)
                try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: false)
                try Data(token.utf8).write(to: documents.appendingPathComponent("historical-note.txt"))
                try Data(token.utf8).write(to: documents.appendingPathComponent(".hidden-history.txt"))
            }
            lock.withLock { mounted[destination.path] = token }
        case .smbutil:
            if arguments[0] == "snapshot" {
                let available = tokens.enumerated().filter { !missing.contains($0.offset) }.map(\.element)
                var catalog: [String: Any] = ["NumberOfSnapshots": available.count, "NumberOfSnapshotsReturned": available.count]
                for (index, token) in available.enumerated() { catalog[String(index)] = ["GMT": token] }
                output = try JSONSerialization.data(withJSONObject: catalog)
            } else {
                let token = lock.withLock { mounted[arguments[2]]! }
                output = try JSONSerialization.data(withJSONObject: [
                    "SMB_VERSION": "SMB_3.1.1", "SNAPSHOT_MOUNT": true,
                    "VOLUME_RDONLY": true, "SNAPSHOT_TIME": token,
                ])
            }
        case .unmount:
            let destination = URL(fileURLWithPath: arguments[0], isDirectory: true)
            for child in try FileManager.default.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil) {
                try FileManager.default.removeItem(at: child)
            }
            lock.withLock {
                if let token = mounted.removeValue(forKey: destination.path) {
                    unmounted.append(token)
                }
            }
        }
        return SMBCommandResult(executable: executable, arguments: arguments, exitStatus: 0, standardOutput: output)
    }
}
