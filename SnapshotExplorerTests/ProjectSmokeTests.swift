import XCTest
@testable import SnapshotExplorer

final class ProjectSmokeTests: XCTestCase {
    func testApplicationModuleLoads() throws {
        XCTAssertEqual(try SnapshotDescriptor(validating: "@GMT-2026.08.13-19.00.04").token,
                       "@GMT-2026.08.13-19.00.04")
    }
}
