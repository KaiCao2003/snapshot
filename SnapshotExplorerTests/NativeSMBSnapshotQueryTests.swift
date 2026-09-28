import Foundation
import XCTest
@testable import SnapshotExplorer

final class NativeSMBSnapshotQueryTests: XCTestCase {
    func testUsesFullDecodedShareRelativeSubmountPath() throws {
        let mount = try makeMount(source: "//user@server.example/research/Department/Team%20A/Project")
        XCTAssertEqual(NativeSMBSnapshotQuery.shareRelativePath(for: mount), "Department/Team A/Project")
        XCTAssertEqual(NativeSMBSnapshotQuery.shareRelativePath(for: try makeMount()), "")
    }

    func testParsesNativeResponseDeduplicatesAndSorts() throws {
        let tokens = ["@GMT-2026.08.12-21.00.08", "@GMT-2026.08.13-21.00.08", "@GMT-2026.08.13-21.00.08"]
        let snapshots = try NativeSMBSnapshotQuery.parse(response(tokens))
        XCTAssertEqual(snapshots.map(\.token), [tokens[1], tokens[0]])
        XCTAssertEqual(try NativeSMBSnapshotQuery.parse(response([])), [])
    }

    func testRejectsIncompleteAndMalformedNativeResponses() {
        let token = "@GMT-2026.08.13-21.00.08"
        XCTAssertThrowsError(try NativeSMBSnapshotQuery.parse(response([token], total: 39))) { error in
            XCTAssertEqual(error as? SnapshotCatalogError, .incompleteResponse(total: 39, returned: 1))
        }
        XCTAssertThrowsError(try NativeSMBSnapshotQuery.parse(response([token]).dropLast())) { error in
            XCTAssertEqual(error as? NativeSMBSnapshotQueryError, .invalidResponse)
        }
        XCTAssertThrowsError(try NativeSMBSnapshotQuery.parse(response(["@GMT-2026.99.99-21.00.08"])))
        XCTAssertThrowsError(try NativeSMBSnapshotQuery.parse(Data(repeating: 0, count: 11)))
    }

    func testNativeSubfolderQueryDoesNotUseShareWideCommand() async throws {
        let runner = CountingSnapshotRunner()
        let mount = try makeMount(source: "//user@server.example/research/Department/Team")
        let snapshot = try SnapshotDescriptor(validating: "@GMT-2026.08.13-21.00.08")
        let catalog = SnapshotCatalog(commandRunner: runner) { queriedMount in
            XCTAssertEqual(NativeSMBSnapshotQuery.shareRelativePath(for: queriedMount), "Department/Team")
            return [snapshot]
        }
        let snapshots = try await catalog.snapshots(for: mount)
        XCTAssertEqual(snapshots, [snapshot])
        let commandCount = await runner.commandCount
        XCTAssertEqual(commandCount, 0)
    }

    func testUnavailableNativeQueryCannotFallBackForSubmount() async throws {
        let runner = CountingSnapshotRunner()
        let catalog = SnapshotCatalog(commandRunner: runner) { _ in
            throw NativeSMBSnapshotQueryError.unavailable
        }
        do {
            _ = try await catalog.snapshots(for: makeMount(source: "//user@server.example/research/Department"))
            XCTFail("A share-wide catalog must not replace a subfolder catalog")
        } catch let error as NativeSMBSnapshotQueryError {
            XCTAssertEqual(error, .unavailable)
        }
        let commandCount = await runner.commandCount
        XCTAssertEqual(commandCount, 0)
    }

    func testUnavailableNativeQueryCanFallBackAtShareRoot() async throws {
        let runner = CountingSnapshotRunner()
        let catalog = SnapshotCatalog(commandRunner: runner) { _ in
            throw NativeSMBSnapshotQueryError.unavailable
        }
        let snapshots = try await catalog.snapshots(for: makeMount())
        XCTAssertTrue(snapshots.isEmpty)
        let commandCount = await runner.commandCount
        XCTAssertEqual(commandCount, 1)
    }

    func testNativeServerErrorDoesNotFallBack() async throws {
        let runner = CountingSnapshotRunner()
        let catalog = SnapshotCatalog(commandRunner: runner) { _ in
            throw NativeSMBSnapshotQueryError.queryFailed(0xC0000034)
        }
        do {
            _ = try await catalog.snapshots(for: makeMount())
            XCTFail("A server error must not silently change the enumeration path")
        } catch let error as NativeSMBSnapshotQueryError {
            XCTAssertEqual(error, .queryFailed(0xC0000034))
        }
        let commandCount = await runner.commandCount
        XCTAssertEqual(commandCount, 0)
    }

    private func makeMount(source: String = "//user@server.example/research") throws -> LiveSMBMount {
        LiveSMBMount(
            mountPoint: URL(fileURLWithPath: "/Volumes/Research"),
            fileSystemID: SMBFileSystemID(first: 1, second: 2),
            source: try SMBMountSource(validating: source)
        )
    }

    private func response(_ tokens: [String], total: Int? = nil) -> Data {
        let strings = (tokens.joined(separator: "\0") + (tokens.isEmpty ? "\0" : "\0\0"))
            .data(using: .utf16LittleEndian)!
        var result = Data()
        for value in [total ?? tokens.count, tokens.count, strings.count] {
            var littleEndian = UInt32(value).littleEndian
            withUnsafeBytes(of: &littleEndian) { result.append(contentsOf: $0) }
        }
        result.append(strings)
        return result
    }
}

private actor CountingSnapshotRunner: SMBCommandRunning {
    private(set) var commandCount = 0

    func run(
        _ executable: SMBSystemExecutable,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> SMBCommandResult {
        commandCount += 1
        return SMBCommandResult(
            executable: executable,
            arguments: arguments,
            exitStatus: 0,
            standardOutput: Data(#"{"NumberOfSnapshots":0,"NumberOfSnapshotsReturned":0}"#.utf8)
        )
    }
}
