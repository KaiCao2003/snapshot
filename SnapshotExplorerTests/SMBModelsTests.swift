import XCTest
@testable import SnapshotExplorer

final class SMBModelsTests: XCTestCase {
    func testDecodingCannotBypassCredentialValidation() throws {
        let source = try SMBMountSource(validating: "//user@server.example/share/folder")
        let encoded = try JSONEncoder().encode(source)
        XCTAssertEqual(try JSONDecoder().decode(SMBMountSource.self, from: encoded), source)
        let unsafe = try JSONSerialization.data(withJSONObject: [
            "rawValue": "//user:password@server.example/share",
            "fingerprint": source.fingerprint,
        ])
        XCTAssertThrowsError(try JSONDecoder().decode(SMBMountSource.self, from: unsafe))
        XCTAssertFalse(String(describing: source).contains("user@"))
        XCTAssertFalse(String(describing: source).contains("server.example"))
        XCTAssertFalse(String(describing: source).contains("folder"))
    }

    func testMountSourcePreservesOneFSSubpathAndHasStableFingerprint() throws {
        let raw = "//user@files.example.edu/research/Department/Team/Project"
        let source = try SMBMountSource(validating: raw)

        XCTAssertEqual(source.rawValue, raw)
        XCTAssertEqual(source.shareRootRawValue, "//user@files.example.edu/research")
        XCTAssertEqual(source.user, "user")
        XCTAssertEqual(source.server, "files.example.edu")
        XCTAssertEqual(source.shareName, "research")
        XCTAssertEqual(source.subpathComponents, ["Department", "Team", "Project"])
        XCTAssertEqual(source.fingerprint, try SMBMountSource(validating: raw).fingerprint)
        XCTAssertEqual(source.fingerprint.count, 64)
    }

    func testMountSourceAcceptsPasswordlessGuestNotation() throws {
        let source = try SMBMountSource(validating: "//guest:@server.example/share")
        XCTAssertEqual(source.user, "guest")
        XCTAssertEqual(source.rawValue, "//guest:@server.example/share")
        XCTAssertEqual(source.shareRootRawValue, "//guest:@server.example/share")
    }

    func testLiveMountIdentityIncludesLocalMountPoint() throws {
        let source = try SMBMountSource(validating: "//user@server.example/share/folder")
        let fileSystemID = SMBFileSystemID(first: 12, second: 34)
        let first = LiveSMBMount(
            mountPoint: URL(fileURLWithPath: "/Volumes/Share"),
            fileSystemID: fileSystemID,
            source: source
        )
        let second = LiveSMBMount(
            mountPoint: URL(fileURLWithPath: "/Volumes/Share-1"),
            fileSystemID: fileSystemID,
            source: source
        )

        XCTAssertNotEqual(first.id, second.id)
    }

    func testShareRootPreservesSafePercentEncoding() throws {
        let source = try SMBMountSource(
            validating: "//user@server.example/Research%20Data/Team%20A/Folder"
        )

        XCTAssertEqual(source.shareName, "Research Data")
        XCTAssertEqual(source.subpathComponents, ["Team A", "Folder"])
        XCTAssertEqual(
            source.shareRootRawValue,
            "//user@server.example/Research%20Data"
        )
    }

    func testMountSourceRejectsCredentialTraversalAndControlInput() {
        XCTAssertThrowsError(try SMBMountSource(validating: "//user:secret@server/share"))
        XCTAssertThrowsError(try SMBMountSource(validating: "//user%3Asecret@server/share"))
        XCTAssertThrowsError(try SMBMountSource(validating: "//user@server%3A445/share"))
        XCTAssertThrowsError(try SMBMountSource(validating: "//user@server/share/../private"))
        XCTAssertThrowsError(try SMBMountSource(validating: "//user@server/share\n/surprise"))
        XCTAssertThrowsError(try SMBMountSource(validating: "//user@server/share/%2Fprivate"))
    }

    func testGMTTokenParsesStrictlyInUTC() throws {
        let snapshot = try SnapshotDescriptor(validating: "@GMT-2024.02.29-23.05.07")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: snapshot.date
        )
        XCTAssertEqual(components.year, 2024)
        XCTAssertEqual(components.month, 2)
        XCTAssertEqual(components.day, 29)
        XCTAssertEqual(components.hour, 23)
        XCTAssertEqual(components.minute, 5)
        XCTAssertEqual(components.second, 7)
    }

    func testGMTTokenRejectsImpossibleOrOptionInjectionInput() {
        XCTAssertThrowsError(try SnapshotDescriptor(validating: "@GMT-2023.02.29-12.00.00"))
        XCTAssertThrowsError(try SnapshotDescriptor(validating: "@GMT-2026.08.13-21.00.08,noexec"))
        XCTAssertThrowsError(try SnapshotDescriptor(validating: "@GMT-2026.08.13-21.00.08\n"))
    }
}
