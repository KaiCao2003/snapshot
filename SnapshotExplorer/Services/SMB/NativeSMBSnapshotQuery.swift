import Darwin
import Foundation

enum NativeSMBSnapshotQuery {
    private typealias OpenServer = @convention(c) (
        UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?, UInt64
    ) -> UInt32
    private typealias ListSnapshots = @convention(c) (
        UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<Int>?
    ) -> UInt32
    private typealias ReleaseServer = @convention(c) (UnsafeMutableRawPointer?) -> UInt32

    static func snapshots(for mount: LiveSMBMount) async throws -> [SnapshotDescriptor] {
        try Task.checkCancellation()
        let snapshots = try await Task.detached(priority: .userInitiated) {
            try query(mount)
        }.value
        try Task.checkCancellation()
        return snapshots
    }

    static func shareRelativePath(for mount: LiveSMBMount) -> String {
        mount.source.subpathComponents.joined(separator: "/")
    }

    private static func query(_ mount: LiveSMBMount) throws -> [SnapshotDescriptor] {
        let path = "/System/Library/PrivateFrameworks/SMBClient.framework/SMBClient"
        guard let library = dlopen(path, RTLD_LAZY | RTLD_LOCAL) else {
            throw NativeSMBSnapshotQueryError.unavailable
        }
        defer { dlclose(library) }
        guard let openSymbol = dlsym(library, "SMBOpenServerWithMountPoint"),
              let listSymbol = dlsym(library, "SMBListSnapshots"),
              let releaseSymbol = dlsym(library, "SMBReleaseServer") else {
            throw NativeSMBSnapshotQueryError.unavailable
        }
        let openServer = unsafeBitCast(openSymbol, to: OpenServer.self)
        let listSnapshots = unsafeBitCast(listSymbol, to: ListSnapshots.self)
        let releaseServer = unsafeBitCast(releaseSymbol, to: ReleaseServer.self)

        // Reuse Finder's authenticated session, but query the full server-side
        // path. smbutil drops this submount prefix and enumerates sibling trees.
        var connection: UnsafeMutableRawPointer?
        let openStatus = mount.mountPoint.path.withCString { mountPath in
            mount.source.shareName.withCString { share in
                openServer(mountPath, share, &connection, 0)
            }
        }
        guard openStatus == 0, let connection else {
            throw NativeSMBSnapshotQueryError.connectionFailed(openStatus)
        }
        defer { _ = releaseServer(connection) }

        var response = Data(count: 64 * 1_024)
        var bytesRead = 0
        let status = shareRelativePath(for: mount).withCString { relativePath in
            response.withUnsafeMutableBytes { buffer in
                listSnapshots(connection, relativePath, buffer.baseAddress, buffer.count, &bytesRead)
            }
        }
        guard status == 0 else { throw NativeSMBSnapshotQueryError.queryFailed(status) }
        guard bytesRead >= 0, bytesRead <= response.count else {
            throw NativeSMBSnapshotQueryError.invalidResponse
        }
        return try parse(response.prefix(bytesRead))
    }

    static func parse(_ data: Data) throws -> [SnapshotDescriptor] {
        // FSCTL_SRV_ENUMERATE_SNAPSHOTS: three little-endian UInt32 fields,
        // followed by the UTF-16LE, null-terminated @GMT string array.
        guard data.count >= 12 else { throw NativeSMBSnapshotQueryError.invalidResponse }
        let fields = data.withUnsafeBytes { bytes in
            (0..<3).map { Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))) }
        }
        let (total, returned, arraySize) = (fields[0], fields[1], fields[2])
        guard total >= returned else { throw SnapshotCatalogError.invalidCounts }
        guard total == returned else {
            throw SnapshotCatalogError.incompleteResponse(total: total, returned: returned)
        }
        guard arraySize <= data.count - 12, arraySize.isMultiple(of: 2),
              let strings = String(data: data.subdata(in: 12..<(12 + arraySize)), encoding: .utf16LittleEndian),
              returned == 0 || strings.hasSuffix("\0") else {
            throw NativeSMBSnapshotQueryError.invalidResponse
        }
        let tokens = strings.split(separator: "\0").map(String.init)
        guard tokens.count == returned else {
            throw SnapshotCatalogError.countMismatch(expected: returned, actual: tokens.count)
        }
        let snapshots = try tokens.map { token in
            do { return try SnapshotDescriptor(validating: token) }
            catch { throw SnapshotCatalogError.invalidSnapshotToken(token) }
        }
        return Array(Set(snapshots)).sorted(by: >)
    }
}

enum NativeSMBSnapshotQueryError: Error, Equatable, LocalizedError, Sendable {
    case unavailable
    case connectionFailed(UInt32)
    case queryFailed(UInt32)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .unavailable:
            "This macOS version cannot query previous versions for a mounted SMB subfolder."
        case let .connectionFailed(status):
            "The existing SMB session could not be opened (\(String(format: "0x%08X", status))). Reconnect the share in Finder."
        case let .queryFailed(status):
            "Previous versions could not be requested for this folder (\(String(format: "0x%08X", status)))."
        case .invalidResponse:
            "The server returned malformed snapshot data."
        }
    }
}
