import Foundation

public actor LiveSMBMountResolver {
    private let commandRunner: any SMBCommandRunning

    public init(commandRunner: any SMBCommandRunning = POSIXCommandRunner()) {
        self.commandRunner = commandRunner
    }

    public func resolve(selectedURL: URL) async throws -> LiveSMBMount {
        let mountStat: SMBMountStat
        do {
            mountStat = try SMBSystemInspection.mountedFileSystem(containing: selectedURL)
        } catch {
            throw LiveSMBMountResolverError.cannotInspect(error.localizedDescription)
        }
        guard mountStat.fileSystemType == "smbfs" else {
            throw LiveSMBMountResolverError.notSMBVolume
        }

        let source: SMBMountSource
        do {
            source = try SMBMountSource(validating: mountStat.mountedFrom)
        } catch {
            throw LiveSMBMountResolverError.invalidMountSource(error.localizedDescription)
        }

        let result: SMBCommandResult
        do {
            result = try await commandRunner.run(
                .smbutil,
                arguments: ["statshares", "-m", mountStat.mountPoint.path, "-f", "JSON"],
                timeout: 20
            )
        } catch {
            throw LiveSMBMountResolverError.statusUnavailable(error.localizedDescription)
        }
        guard result.succeeded else {
            throw LiveSMBMountResolverError.statusCommandFailed(
                result.exitStatus,
                result.standardErrorString.smbTrimmedDiagnostic
            )
        }

        let status: SMBStatShareInfo
        do {
            status = try SMBStatSharesParser.parse(result.standardOutput)
        } catch {
            throw LiveSMBMountResolverError.invalidStatus(error.localizedDescription)
        }
        guard !status.isSnapshotMount else {
            throw LiveSMBMountResolverError.snapshotSelectedInsteadOfLiveShare
        }
        if let reportedShare = status.shareName,
           reportedShare.caseInsensitiveCompare(source.shareName) != .orderedSame {
            throw LiveSMBMountResolverError.shareMismatch(
                expected: source.shareName,
                reported: reportedShare
            )
        }

        return LiveSMBMount(
            mountPoint: mountStat.mountPoint,
            fileSystemID: mountStat.fileSystemID,
            source: source,
            smbVersion: status.smbVersion
        )
    }
}

public enum LiveSMBMountResolverError: Error, Equatable, LocalizedError, Sendable {
    case cannotInspect(String)
    case notSMBVolume
    case invalidMountSource(String)
    case statusUnavailable(String)
    case statusCommandFailed(Int32, String)
    case invalidStatus(String)
    case snapshotSelectedInsteadOfLiveShare
    case shareMismatch(expected: String, reported: String)

    public var errorDescription: String? {
        switch self {
        case let .cannotInspect(detail): "The selected folder could not be inspected. \(detail)"
        case .notSMBVolume: "Choose a folder on an SMB share that is already connected in Finder."
        case let .invalidMountSource(detail): "The SMB connection information is invalid. \(detail)"
        case let .statusUnavailable(detail):
            "The SMB connection could not be checked. Reconnect the share in Finder and try again. \(detail)"
        case let .statusCommandFailed(_, detail):
            "The SMB connection could not be checked. Reconnect the share in Finder and try again. \(detail)"
        case let .invalidStatus(detail): "macOS returned invalid SMB connection details. \(detail)"
        case .snapshotSelectedInsteadOfLiveShare: "Choose the live SMB share, not a mounted historical version."
        case let .shareMismatch(expected, reported):
            "The mounted SMB source names share “\(expected)”, but macOS reported “\(reported)”."
        }
    }
}
