import XCTest
@testable import SnapshotExplorer

final class SMBCommandRunnerTests: XCTestCase {
    func testRunnerRejectsNULBeforeSpawning() async {
        do {
            _ = try await POSIXCommandRunner().run(
                .smbutil,
                arguments: ["help\0unexpected"],
                timeout: 2
            )
            XCTFail("Expected null-byte validation to fail")
        } catch let error as SMBCommandRunnerError {
            guard case .nulInArgument = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testRunnerCapturesAppleExecutableOutputWithoutAShell() async throws {
        let result = try await POSIXCommandRunner().run(
            .smbutil,
            arguments: ["help"],
            timeout: 5
        )
        XCTAssertEqual(result.executable, .smbutil)
        XCTAssertFalse(result.standardOutput.isEmpty && result.standardError.isEmpty)
    }
}
