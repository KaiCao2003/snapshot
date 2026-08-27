import XCTest
@testable import SnapshotExplorer

final class SMBSnapshotCatalogTests: XCTestCase {
    func testParsesRealSmbutilShapeDeduplicatesAndSortsNewestFirst() throws {
        let json = #"""
        {
          "/Volumes/ExampleShare" : {
            "0" : { "GMT" : "@GMT-2026.08.12-21.00.08", "Local" : "ignored" },
            "1" : { "GMT" : "@GMT-2026.08.13-21.00.08", "Local" : "ignored" },
            "2" : { "GMT" : "@GMT-2026.08.13-21.00.08", "Local" : "ignored" },
            "NumberOfSnapshots" : 3,
            "NumberOfSnapshotsReturned" : 3,
            "SnapShotArraySize" : 144
          }
        }
        """#.data(using: .utf8)!

        let values = try SnapshotCatalog.parse(
            json,
            mountPoint: URL(fileURLWithPath: "/Volumes/ExampleShare")
        )
        XCTAssertEqual(values.map(\.token), [
            "@GMT-2026.08.13-21.00.08",
            "@GMT-2026.08.12-21.00.08",
        ])
    }

    func testRejectsMismatchedCounts() throws {
        let json = #"""
        {
          "/Volumes/Share" : {
            "0" : { "GMT" : "@GMT-2026.08.13-21.00.08" },
            "NumberOfSnapshots" : 2,
            "NumberOfSnapshotsReturned" : 2
          }
        }
        """#.data(using: .utf8)!

        XCTAssertThrowsError(try SnapshotCatalog.parse(
            json,
            mountPoint: URL(fileURLWithPath: "/Volumes/Share")
        )) { error in
            XCTAssertEqual(
                error as? SnapshotCatalogError,
                .countMismatch(expected: 2, actual: 1)
            )
        }
    }

    func testRejectsMalformedJSONAndTokens() {
        XCTAssertThrowsError(try SnapshotCatalog.parse(
            Data("not-json".utf8),
            mountPoint: URL(fileURLWithPath: "/Volumes/Share")
        ))

        let json = #"""
        {
          "/Volumes/Share" : {
            "0" : { "GMT" : "@GMT-2026.99.99-21.00.08" },
            "NumberOfSnapshots" : 1,
            "NumberOfSnapshotsReturned" : 1
          }
        }
        """#.data(using: .utf8)!
        XCTAssertThrowsError(try SnapshotCatalog.parse(
            json,
            mountPoint: URL(fileURLWithPath: "/Volumes/Share")
        ))
    }

    func testRejectsIncompleteEnumeration() {
        let json = #"""
        {
          "/Volumes/Share" : {
            "0" : { "GMT" : "@GMT-2026.08.13-21.00.08" },
            "NumberOfSnapshots" : 82,
            "NumberOfSnapshotsReturned" : 1
          }
        }
        """#.data(using: .utf8)!

        XCTAssertThrowsError(try SnapshotCatalog.parse(
            json,
            mountPoint: URL(fileURLWithPath: "/Volumes/Share")
        )) { error in
            XCTAssertEqual(
                error as? SnapshotCatalogError,
                .incompleteResponse(total: 82, returned: 1)
            )
        }
    }
}
