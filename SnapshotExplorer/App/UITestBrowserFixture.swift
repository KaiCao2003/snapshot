#if DEBUG
import Foundation

/// Synthetic files keep GUI tests independent of real shares and credentials.
@MainActor
enum UITestBrowserFixture {
    private static var temporaryRoot: URL?

    static func makeShare() throws -> LiveSMBMount {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnapshotExplorerUITests-\(UUID().uuidString)")
        temporaryRoot = root
        let share = root.appendingPathComponent("Example Share")
        let folder = share.appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("Example document".utf8).write(to: folder.appendingPathComponent("Notes.txt"))
        for index in 1...145 {
            try Data("Sample report".utf8).write(to: share.appendingPathComponent("Report \(index).txt"))
        }
        return LiveSMBMount(
            mountPoint: share, fileSystemID: SMBFileSystemID(first: 1, second: 2),
            source: try SMBMountSource(validating: "//fixture@server.example/share")
        )
    }

    static func cleanUp() {
        if let temporaryRoot { try? FileManager.default.removeItem(at: temporaryRoot) }
        temporaryRoot = nil
    }
}

struct UITestSMBCommandRunner: SMBCommandRunning {
    func run(_ executable: SMBSystemExecutable, arguments: [String], timeout: TimeInterval) async throws -> SMBCommandResult {
        guard executable == .smbutil, arguments.first == "snapshot" else {
            throw SMBCommandRunnerError.executableUnavailable("Unavailable in UI tests")
        }
        if ProcessInfo.processInfo.arguments.contains("--ui-testing-catalog-failure") {
            return SMBCommandResult(
                executable: executable, arguments: arguments, exitStatus: 1,
                standardError: Data("Fixture snapshot discovery failed".utf8)
            )
        }
        if ProcessInfo.processInfo.arguments.contains("--ui-testing-snapshot-dates") {
            return SMBCommandResult(
                executable: executable, arguments: arguments, exitStatus: 0,
                standardOutput: Data(#"{"0":{"GMT":"@GMT-2026.09.28-00.00.00"},"1":{"GMT":"@GMT-2026.09.27-17.34.56"},"NumberOfSnapshots":2,"NumberOfSnapshotsReturned":2}"#.utf8)
            )
        }
        return SMBCommandResult(
            executable: executable, arguments: arguments, exitStatus: 0,
            standardOutput: Data(#"{"NumberOfSnapshots":0,"NumberOfSnapshotsReturned":0}"#.utf8)
        )
    }
}
#endif
