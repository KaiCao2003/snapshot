import Darwin
import XCTest
@testable import SnapshotExplorer

final class SMBCommandRunnerTests: XCTestCase {
    func testPipeOutputCannotGrowPastSharedBudget() throws {
        var descriptors = [Int32](repeating: -1, count: 2)
        XCTAssertEqual(pipe(&descriptors), 0)
        defer { close(descriptors[0]) }
        let bytes = [UInt8](repeating: 65, count: 128)
        XCTAssertEqual(bytes.withUnsafeBytes { write(descriptors[1], $0.baseAddress, $0.count) }, bytes.count)
        close(descriptors[1])
        var output = Data([1, 2, 3])
        var isOpen = true
        XCTAssertThrowsError(try POSIXCommandRunner.drain(
            descriptors[0], into: &output, isOpen: &isOpen, remainingBytes: 64
        )) { error in
            guard case SMBCommandRunnerError.outputLimitExceeded = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertEqual(output, Data([1, 2, 3]))
    }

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
