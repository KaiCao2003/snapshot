import Foundation

public actor SnapshotCatalog {
    typealias NativeQuery = @Sendable (LiveSMBMount) async throws -> [SnapshotDescriptor]

    private let commandRunner: any SMBCommandRunning
    private let nativeQuery: NativeQuery?

    public init() {
        commandRunner = POSIXCommandRunner()
        nativeQuery = NativeSMBSnapshotQuery.snapshots
    }

    public init(commandRunner: any SMBCommandRunning) {
        self.commandRunner = commandRunner
        nativeQuery = nil
    }

    init(commandRunner: any SMBCommandRunning, nativeQuery: @escaping NativeQuery) {
        self.commandRunner = commandRunner
        self.nativeQuery = nativeQuery
    }

    public func snapshots(for mount: LiveSMBMount) async throws -> [SnapshotDescriptor] {
        try Task.checkCancellation()
        if let nativeQuery {
            do {
                return try await nativeQuery(mount)
            } catch NativeSMBSnapshotQueryError.unavailable where mount.source.subpathComponents.isEmpty {
                // smbutil uses the right scope only for a share-root mount.
            }
        }
        let result: SMBCommandResult
        do {
            result = try await commandRunner.run(
                .smbutil,
                arguments: ["snapshot", "-m", mount.mountPoint.path, "-f", "JSON"],
                timeout: 45
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SnapshotCatalogError.enumerationUnavailable(error.localizedDescription)
        }
        guard result.succeeded else {
            throw SnapshotCatalogError.commandFailed(
                result.exitStatus,
                result.standardErrorString.smbTrimmedDiagnostic
            )
        }
        // Apple SMBClient has historically returned success for a subset of
        // server-side enumeration failures. Treat stderr as an error even when
        // the process exit code is zero.
        let diagnostic = result.standardErrorString.smbTrimmedDiagnostic
        guard diagnostic.isEmpty else {
            throw SnapshotCatalogError.commandReportedError(diagnostic)
        }
        return try Self.parse(result.standardOutput, mountPoint: mount.mountPoint)
    }

    /// Public to make captured `smbutil` output directly regression-testable.
    public nonisolated static func parse(_ data: Data, mountPoint: URL) throws -> [SnapshotDescriptor] {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw SnapshotCatalogError.invalidJSON
        }
        guard let payload = Self.payload(in: object, mountPoint: mountPoint) else {
            throw SnapshotCatalogError.missingMountPayload
        }

        guard let returnedCount = Self.integer(payload["NumberOfSnapshotsReturned"]),
              let totalCount = Self.integer(payload["NumberOfSnapshots"]),
              returnedCount >= 0,
              totalCount >= returnedCount else {
            throw SnapshotCatalogError.invalidCounts
        }
        guard totalCount == returnedCount else {
            throw SnapshotCatalogError.incompleteResponse(total: totalCount, returned: returnedCount)
        }

        var descriptors: [SnapshotDescriptor] = []
        var recordCount = 0
        for (key, value) in payload {
            guard Int(key) != nil else { continue }
            recordCount += 1
            guard let record = value as? [String: Any],
                  let token = record["GMT"] as? String else {
                throw SnapshotCatalogError.malformedSnapshotRecord(key)
            }
            do {
                descriptors.append(try SnapshotDescriptor(validating: token))
            } catch {
                throw SnapshotCatalogError.invalidSnapshotToken(token)
            }
        }
        guard recordCount == returnedCount else {
            throw SnapshotCatalogError.countMismatch(expected: returnedCount, actual: recordCount)
        }

        let unique = Dictionary(descriptors.map { ($0.token, $0) }, uniquingKeysWith: { first, _ in first })
        return unique.values.sorted(by: >)
    }

    private nonisolated static func payload(in object: Any, mountPoint: URL) -> [String: Any]? {
        guard let top = object as? [String: Any] else { return nil }
        if top["NumberOfSnapshotsReturned"] != nil { return top }

        let path = mountPoint.standardizedFileURL.path
        if let exact = top[path] as? [String: Any] { return exact }
        if let slash = top[path + "/"] as? [String: Any] { return slash }
        let candidates = top.values.compactMap { value -> [String: Any]? in
            guard let dictionary = value as? [String: Any],
                  dictionary["NumberOfSnapshotsReturned"] != nil else { return nil }
            return dictionary
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    private nonisolated static func integer(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) }
        return nil
    }
}

public enum SnapshotCatalogError: Error, Equatable, LocalizedError, Sendable {
    case enumerationUnavailable(String)
    case commandFailed(Int32, String)
    case commandReportedError(String)
    case invalidJSON
    case missingMountPayload
    case invalidCounts
    case incompleteResponse(total: Int, returned: Int)
    case malformedSnapshotRecord(String)
    case invalidSnapshotToken(String)
    case countMismatch(expected: Int, actual: Int)

    public var errorDescription: String? {
        switch self {
        case let .enumerationUnavailable(detail):
            "Snapshots could not be requested. Reconnect the share in Finder and try again. \(detail)"
        case let .commandFailed(_, detail): "Snapshot enumeration failed. \(detail)"
        case let .commandReportedError(detail): "Snapshot enumeration reported an error. \(detail)"
        case .invalidJSON: "macOS returned malformed snapshot data."
        case .missingMountPayload: "The snapshot response did not contain the selected share."
        case .invalidCounts: "The snapshot response has invalid item counts."
        case let .incompleteResponse(total, returned):
            "The server reported \(total) snapshots, but macOS returned only \(returned). Refresh to avoid browsing an incomplete history."
        case let .malformedSnapshotRecord(index): "Snapshot record \(index) is incomplete."
        case .invalidSnapshotToken: "The server returned a malformed snapshot identifier."
        case let .countMismatch(expected, actual):
            "The server reported \(expected) snapshots but returned \(actual)."
        }
    }
}
