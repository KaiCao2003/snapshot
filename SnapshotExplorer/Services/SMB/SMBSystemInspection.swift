import Darwin
import Foundation

struct SMBMountStat: Sendable {
    let mountPoint: URL
    let mountedFrom: String
    let fileSystemType: String
    let fileSystemID: SMBFileSystemID
    let isReadOnly: Bool
}

enum SMBSystemInspection {
    static func mountedFileSystem(containing url: URL) throws -> SMBMountStat {
        guard url.isFileURL, url.path.hasPrefix("/") else {
            throw SMBSystemInspectionError.invalidFileURL
        }
        var information = statfs()
        let status = url.path.withCString { statfs($0, &information) }
        guard status == 0 else {
            throw SMBSystemInspectionError.statFailed(url, errno)
        }
        return Self.mountStat(from: information)
    }

    static func shareStatus(at mountPoint: URL, using runner: any SMBCommandRunning) async throws -> SMBCommandResult {
        try Task.checkCancellation()
        // The first directory read can wait for macOS Network Volumes consent.
        // Attribute that read to the app before starting the short-lived helper's deadline.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let directory = Darwin.opendir(mountPoint.path) else {
                    continuation.resume(throwing: SMBSystemInspectionError.directoryAccess(errno))
                    return
                }
                errno = 0
                let entry = Darwin.readdir(directory)
                let readError = entry == nil ? errno : 0
                Darwin.closedir(directory)
                if readError != 0 {
                    continuation.resume(throwing: SMBSystemInspectionError.directoryAccess(readError))
                } else {
                    continuation.resume()
                }
            }
        }
        try Task.checkCancellation()
        return try await runner.run(
            .smbutil, arguments: ["statshares", "-m", mountPoint.path, "-f", "JSON"], timeout: 20
        )
    }

    static func mountedFileSystems() throws -> [SMBMountStat] {
        var capacity = getfsstat(nil, 0, MNT_NOWAIT)
        guard capacity >= 0 else {
            throw SMBSystemInspectionError.mountTableFailed(errno)
        }
        capacity = max(capacity + 8, 16)
        for _ in 0..<4 {
            let empty = statfs()
            var values = Array(repeating: empty, count: Int(capacity))
            let count = values.withUnsafeMutableBufferPointer {
                getfsstat(
                    $0.baseAddress,
                    Int32($0.count * MemoryLayout<statfs>.stride),
                    MNT_NOWAIT
                )
            }
            guard count >= 0 else {
                throw SMBSystemInspectionError.mountTableFailed(errno)
            }
            if count < capacity {
                return values.prefix(Int(count)).map(Self.mountStat(from:))
            }
            capacity = min(capacity * 2, 16_384)
        }
        throw SMBSystemInspectionError.mountTableChanged
    }

    private static func mountStat(from information: statfs) -> SMBMountStat {
        SMBMountStat(
            mountPoint: URL(
                fileURLWithPath: Self.string(from: information.f_mntonname),
                isDirectory: true
            ).standardizedFileURL,
            mountedFrom: Self.string(from: information.f_mntfromname),
            fileSystemType: Self.string(from: information.f_fstypename),
            fileSystemID: SMBFileSystemID(
                first: information.f_fsid.val.0,
                second: information.f_fsid.val.1
            ),
            isReadOnly: (information.f_flags & UInt32(MNT_RDONLY)) != 0
        )
    }

    static func isExactMountPoint(_ url: URL, requiringFileSystem type: String? = nil) -> Bool {
        guard let information = try? mountedFileSystem(containing: url),
              information.mountPoint.standardizedFileURL.path == url.standardizedFileURL.path else {
            return false
        }
        return type == nil || information.fileSystemType == type
    }

    static func isOwnedDirectory(_ url: URL, requireEmpty: Bool) -> Bool {
        var information = stat()
        let result = url.path.withCString { Darwin.lstat($0, &information) }
        guard result == 0,
              (information.st_mode & S_IFMT) == S_IFDIR,
              information.st_uid == geteuid() else { return false }
        if requireEmpty {
            guard let contents = try? FileManager.default.contentsOfDirectory(atPath: url.path),
                  contents.isEmpty else { return false }
        }
        return true
    }

    static func isContained(_ candidate: URL, by root: URL) -> Bool {
        let rootPath = root.standardizedFileURL.path
        let candidatePath = candidate.standardizedFileURL.path
        return candidatePath == rootPath || candidatePath.hasPrefix(rootPath + "/")
    }

    private static func string<T>(from tuple: T) -> String {
        var copy = tuple
        return withUnsafePointer(to: &copy) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) {
                String(cString: $0)
            }
        }
    }
}

enum SMBSystemInspectionError: Error, LocalizedError {
    case invalidFileURL
    case statFailed(URL, Int32)
    case mountTableFailed(Int32)
    case directoryAccess(Int32)
    case mountTableChanged

    var errorDescription: String? {
        switch self {
        case .invalidFileURL: "The selected location is not a local file URL."
        case let .statFailed(url, code):
            "Could not inspect \(url.path): \(String(cString: strerror(code)))"
        case let .mountTableFailed(code):
            "Could not inspect mounted volumes: \(String(cString: strerror(code)))"
        case .directoryAccess(EPERM):
            "macOS blocked directory access. Check Network Volumes for Snapshot Explorer in System Settings > Privacy & Security > Files & Folders."
        case let .directoryAccess(code):
            "Could not read the SMB directory: \(String(cString: strerror(code)))"
        case .mountTableChanged: "The mounted volume list changed too quickly to inspect safely."
        }
    }
}

struct SMBStatShareInfo: Sendable {
    let smbVersion: String
    let serverName: String?
    let shareName: String?
    let isSnapshotMount: Bool
    let isReadOnly: Bool
    let snapshotTime: String?
}

enum SMBStatSharesParser {
    static func parse(_ data: Data) throws -> SMBStatShareInfo {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw SMBStatSharesParserError.invalidJSON
        }
        guard let record = findRecord(in: object),
              let smbVersion = record["SMB_VERSION"] as? String,
              !smbVersion.isEmpty,
              let snapshot = bool(record["SNAPSHOT_MOUNT"]),
              let readOnly = bool(record["VOLUME_RDONLY"]) else {
            throw SMBStatSharesParserError.missingRequiredFields
        }
        return SMBStatShareInfo(
            smbVersion: smbVersion,
            serverName: record["SERVER_NAME"] as? String,
            shareName: record["share_name"] as? String,
            isSnapshotMount: snapshot,
            isReadOnly: readOnly,
            snapshotTime: record["SNAPSHOT_TIME"] as? String
        )
    }

    private static func findRecord(in object: Any) -> [String: Any]? {
        if let dictionary = object as? [String: Any] {
            if dictionary["SMB_VERSION"] != nil || dictionary["SNAPSHOT_MOUNT"] != nil {
                return dictionary
            }
            for key in dictionary.keys.sorted() {
                if let record = findRecord(in: dictionary[key] as Any) { return record }
            }
        } else if let array = object as? [Any] {
            for value in array {
                if let record = findRecord(in: value) { return record }
            }
        }
        return nil
    }

    private static func bool(_ value: Any?) -> Bool? {
        if let value = value as? Bool { return value }
        if let value = value as? NSNumber { return value.boolValue }
        if let value = value as? String {
            switch value.lowercased() {
            case "true", "yes", "1": return true
            case "false", "no", "0": return false
            default: return nil
            }
        }
        return nil
    }
}

enum SMBStatSharesParserError: Error, LocalizedError {
    case invalidJSON
    case missingRequiredFields

    var errorDescription: String? {
        switch self {
        case .invalidJSON: "macOS returned malformed SMB status data."
        case .missingRequiredFields: "macOS did not report the required SMB mount properties."
        }
    }
}

extension String {
    var smbTrimmedDiagnostic: String {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= 1_024 { return trimmed }
        return String(trimmed.prefix(1_024)) + "…"
    }
}
