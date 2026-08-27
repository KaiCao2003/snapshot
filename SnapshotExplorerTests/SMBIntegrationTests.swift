import Foundation
import XCTest
@testable import SnapshotExplorer

final class SMBIntegrationTests: XCTestCase {
    func testEnumeratesMountsBrowsesCopiesAndEjectsConfiguredShare() async throws {
        guard let configuration = try Self.configuration() else {
            throw XCTSkip("Create .snapshot-explorer-integration.json beside the project to opt in to SMB integration tests.")
        }
        let path = configuration.mountPath

        let mount = try await LiveSMBMountResolver().resolve(
            selectedURL: URL(fileURLWithPath: path, isDirectory: true)
        )
        let snapshots = try await SnapshotCatalog().snapshots(for: mount)
        XCTAssertEqual(snapshots, snapshots.sorted(by: >))
        XCTAssertEqual(Set(snapshots.map(\.token)).count, snapshots.count)
        let snapshot = try XCTUnwrap(snapshots.first, "The configured share did not report a previous version.")

        let workRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnapshotExplorerIntegration-\(UUID().uuidString)", isDirectory: true)
        let mountRoot = workRoot.appendingPathComponent("mounts", isDirectory: true)
        let recoveryRoot = workRoot.appendingPathComponent("recovered", isDirectory: true)
        try FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: recoveryRoot, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: workRoot) }

        let manager = SnapshotMountManager(mountRoot: mountRoot, idleLifetime: 90)
        let launchIssues = await manager.prepareForLaunch()
        XCTAssertTrue(launchIssues.isEmpty)
        let lease = try await manager.lease(snapshot: snapshot, on: mount)

        var operationError: Error?
        do {
            let mounted = try SMBSystemInspection.mountedFileSystem(containing: lease.rootURL)
            XCTAssertEqual(mounted.mountPoint, lease.mountPointURL.standardizedFileURL)
            XCTAssertEqual(mounted.fileSystemType, "smbfs")
            XCTAssertTrue(mounted.isReadOnly)
            _ = try FileManager.default.contentsOfDirectory(
                at: lease.rootURL,
                includingPropertiesForKeys: nil
            )

            if let relativePath = configuration.testItem, !relativePath.isEmpty {
                let source = relativePath.split(separator: "/").reduce(lease.rootURL) {
                    $0.appendingPathComponent(String($1))
                }
                let engine = RecoveryEngine()
                let preflight = try await engine.preflight(RecoveryRequest(
                    sourceRootURL: lease.rootURL,
                    items: [RecoverySourceItem(sourceURL: source, relativePath: relativePath)],
                    destination: .copyTo(directory: recoveryRoot)
                ))
                let outcome = try await engine.recover(
                    preflight,
                    resolutions: .init(confirmed: true)
                )
                XCTAssertEqual(outcome.copiedCount, 1)
                XCTAssertEqual(outcome.failedCount, 0)
            }
        } catch {
            operationError = error
        }

        await lease.release()
        let ejectionIssues = await manager.ejectUnused()
        XCTAssertTrue(ejectionIssues.isEmpty)
        XCTAssertFalse(SMBSystemInspection.isExactMountPoint(lease.mountPointURL))
        if let operationError { throw operationError }
    }

    private static func configuration() throws -> SMBIntegrationConfiguration? {
        let environment = ProcessInfo.processInfo.environment
        if let mountPath = environment["SNAPSHOT_EXPLORER_SMB_MOUNT"], !mountPath.isEmpty {
            return SMBIntegrationConfiguration(
                mountPath: mountPath,
                testItem: environment["SNAPSHOT_EXPLORER_SMB_TEST_ITEM"]
            )
        }

        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let configURL = projectRoot.appendingPathComponent(".snapshot-explorer-integration.json")
        guard FileManager.default.fileExists(atPath: configURL.path) else { return nil }
        return try JSONDecoder().decode(
            SMBIntegrationConfiguration.self,
            from: Data(contentsOf: configURL)
        )
    }
}

private struct SMBIntegrationConfiguration: Codable {
    let mountPath: String
    let testItem: String?
}
