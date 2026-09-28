import Combine
import Foundation
import Testing
@testable import SnapshotExplorer

@MainActor
struct AppModelBrowsingTests {
    @Test func newerCatalogRefreshWinsWhenOlderCommandFinishesLast() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = DelayedCatalogRunner()
        let model = makeModel(root: root, runner: runner)
        let mount = try share(at: root)
        model.addOrReplace(mount)
        model.selectShare(mount.id)
        try await eventually { await runner.requestCount == 1 }
        model.reloadSnapshots()
        try await eventually { await runner.requestCount == 2 }
        await runner.finish(1, token: "@GMT-2026.09.02-12.00.00")
        try await eventually { model.catalogState == .ready }
        await runner.finish(0, token: "@GMT-2026.09.01-12.00.00")
        await model.shutdown()
        #expect(model.snapshots.map(\.token) == ["@GMT-2026.09.02-12.00.00"])
    }

    @Test func leavingShareDiscardsInFlightCatalogAndFileResults() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<160 {
            try Data([1]).write(to: root.appendingPathComponent("item-\(index).txt"))
        }
        let runner = DelayedCatalogRunner()
        let model = makeModel(root: root, runner: runner)
        let mount = try share(at: root)
        model.addOrReplace(mount)
        model.selectShare(mount.id)
        try await eventually { await runner.requestCount == 1 }
        model.forgetShare(mount.id)
        await runner.finish(0, token: "@GMT-2026.09.01-12.00.00")
        await model.shutdown()
        #expect(model.contentState == .noShare)
        #expect(model.catalogState == .idle)
        #expect(model.items.isEmpty && model.visibleItems.isEmpty)
        #expect(model.snapshots.isEmpty && model.selectedItemIDs.isEmpty)
        #expect(!model.canGoBack && !model.isLoadingDirectory)
    }

    @Test func changingSearchClearsHiddenSelection() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1]).write(to: root.appendingPathComponent("visible.txt"))
        let runner = DelayedCatalogRunner()
        let model = makeModel(root: root, runner: runner)
        let mount = try share(at: root)
        model.addOrReplace(mount)
        model.selectShare(mount.id)
        try await eventually { model.visibleItems.count == 1 }
        model.selectedItemIDs = Set(model.visibleItems.map(\.id))
        model.searchText = "no matching files"
        #expect(model.selectedItemIDs.isEmpty)
        try await eventually { !model.isUpdatingVisibleItems }
        #expect(model.visibleItems.isEmpty)
        try await eventually { await runner.requestCount == 1 }
        await runner.finish(0, token: "@GMT-2026.09.01-12.00.00")
        await model.shutdown()
    }

    @Test(arguments: [true, false])
    func unsuccessfulVersionChangeKeepsReadingCurrentFolder(cancel: Bool) async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let itemCount = 160
        for index in 0..<itemCount {
            try Data().write(to: root.appendingPathComponent("item-\(index).txt"))
        }
        let runner = DelayedCatalogRunner()
        let model = makeModel(root: root, runner: runner)
        let mount = try share(at: root)
        model.addOrReplace(mount)
        model.selectShare(mount.id)
        try await eventually { await runner.requestCount == 1 }
        let token = "@GMT-2026.09.01-12.00.00"
        await runner.finish(0, token: token)
        try await eventually { model.catalogState == .ready && !model.isLoadingDirectory }

        var changedVersion = false
        let publication = model.$items.dropFirst().sink { items in
            guard !changedVersion, !items.isEmpty else { return }
            changedVersion = true
            model.selectSnapshot(id: token)
            #expect(model.isLoadingDirectory)
            if cancel {
                model.cancelVersionChange()
                #expect(!model.isChangingVersion)
            }
        }
        defer { publication.cancel() }
        model.refreshFolder()
        // A local fixture is intentionally not a real SMB mount, so the
        // uncancelled request fails while the current folder remains usable.
        try await eventually { changedVersion && !model.isChangingVersion && !model.isLoadingDirectory }
        #expect(model.contentState == .ready)
        #expect(model.items.count == itemCount)
        #expect(model.displayedSnapshot == nil && model.selectedSnapshotID == nil)
        #expect(cancel ? model.presentedIssue == nil : model.presentedIssue != nil)
        await model.shutdown()
    }

    private func makeModel(root: URL, runner: DelayedCatalogRunner) -> AppModel {
        AppModel(resolver: LiveSMBMountResolver(commandRunner: runner),
                 catalog: SnapshotCatalog(commandRunner: runner),
                 mountManager: SnapshotMountManager(commandRunner: runner, mountRoot: root.appendingPathComponent(".mounts")),
                 recoveryEngine: RecoveryEngine(), enableSnapshotPrefetch: false)
    }

    private func share(at root: URL) throws -> LiveSMBMount {
        LiveSMBMount(mountPoint: root, fileSystemID: SMBFileSystemID(first: 1, second: 2),
                     source: try SMBMountSource(validating: "//fixture@server.example/share"))
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AppModelTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func eventually(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                throw NSError(domain: "AppModelTests.Timeout", code: 1)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private actor DelayedCatalogRunner: SMBCommandRunning {
    private var requests: [CheckedContinuation<SMBCommandResult, any Error>?] = []
    var requestCount: Int { requests.count }

    func run(_ executable: SMBSystemExecutable, arguments: [String], timeout: TimeInterval) async throws -> SMBCommandResult {
        // Deliberately ignores cancellation to reproduce a late system reply.
        try await withCheckedThrowingContinuation { requests.append($0) }
    }

    func finish(_ index: Int, token: String) {
        let json = """
        {"0":{"GMT":"\(token)"},"NumberOfSnapshots":1,"NumberOfSnapshotsReturned":1}
        """
        requests[index]?.resume(returning: SMBCommandResult(
            executable: .smbutil, arguments: [], exitStatus: 0, standardOutput: Data(json.utf8)
        ))
        requests[index] = nil
    }
}
