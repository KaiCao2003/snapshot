import Foundation

public struct SMBFileSystemID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let first: Int32
    public let second: Int32

    public init(first: Int32, second: Int32) {
        self.first = first
        self.second = second
    }

    public var description: String { "\(first):\(second)" }
}

/// The live Finder-mounted SMB volume on which snapshots are enumerated.
public struct LiveSMBMount: Hashable, Codable, Sendable, Identifiable {
    public let mountPoint: URL
    public let fileSystemID: SMBFileSystemID
    public let source: SMBMountSource
    public let smbVersion: String?

    public init(
        mountPoint: URL,
        fileSystemID: SMBFileSystemID,
        source: SMBMountSource,
        smbVersion: String? = nil
    ) {
        self.mountPoint = mountPoint.standardizedFileURL
        self.fileSystemID = fileSystemID
        self.source = source
        self.smbVersion = smbVersion
    }

    /// Changes after a remount (FSID), a source/subpath change, or when the
    /// same remote source is mounted at a different local Finder location.
    public var id: String {
        "\(source.fingerprint):\(fileSystemID):\(mountPoint.path)"
    }
    public var sourceFingerprint: String { source.fingerprint }
    public var displayName: String {
        let name = mountPoint.lastPathComponent
        return name.isEmpty ? source.shareName : name
    }
}
