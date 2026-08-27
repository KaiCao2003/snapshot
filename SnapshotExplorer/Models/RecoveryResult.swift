import Foundation

public struct RecoveryMetrics: Hashable, Codable, Sendable {
    public let itemCount: Int
    public let byteCount: Int64

    public init(itemCount: Int = 0, byteCount: Int64 = 0) {
        self.itemCount = itemCount
        self.byteCount = byteCount
    }

    public static let zero = RecoveryMetrics()
}

public struct RecoveryPreparedItem: Identifiable, Hashable, Sendable {
    public let item: RecoverySourceItem
    public let sourceKind: RecoveryFileKind
    public let destinationURL: URL
    public let metrics: RecoveryMetrics

    public var id: UUID { item.id }

    // These identities make a preflight a meaningful safety boundary. They
    // are deliberately internal; callers choose policy, not filesystem race
    // handling.
    let sourceIdentity: RecoveryFileIdentity
    let destinationIdentity: RecoveryFileIdentity?

    init(
        item: RecoverySourceItem,
        sourceKind: RecoveryFileKind,
        destinationURL: URL,
        metrics: RecoveryMetrics,
        sourceIdentity: RecoveryFileIdentity,
        destinationIdentity: RecoveryFileIdentity?
    ) {
        self.item = item
        self.sourceKind = sourceKind
        self.destinationURL = destinationURL
        self.metrics = metrics
        self.sourceIdentity = sourceIdentity
        self.destinationIdentity = destinationIdentity
    }
}

public struct RecoveryPreflight: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let request: RecoveryRequest
    public let items: [RecoveryPreparedItem]
    public let conflicts: [RecoveryConflict]
    public let metrics: RecoveryMetrics
    public let createdAt: Date

    /// Recovery always requires a review/confirmation sheet, including when
    /// no name conflicts were found.
    public let requiresConfirmation = true

    public init(
        id: UUID = UUID(),
        request: RecoveryRequest,
        items: [RecoveryPreparedItem],
        conflicts: [RecoveryConflict],
        metrics: RecoveryMetrics,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.request = request
        self.items = items
        self.conflicts = conflicts
        self.metrics = metrics
        self.createdAt = createdAt
    }
}

public enum RecoveryProgressPhase: String, Codable, Hashable, Sendable {
    case preparing
    case copying
    case verifying
    case committing
    case cleaningUp
    case finished
}

public struct RecoveryProgress: Hashable, Sendable {
    public let requestID: UUID
    public let itemID: UUID?
    public let relativePath: String?
    public let phase: RecoveryProgressPhase
    public let completedItems: Int
    public let totalItems: Int
    public let completedBytes: Int64
    public let totalBytes: Int64

    public init(
        requestID: UUID,
        itemID: UUID?,
        relativePath: String?,
        phase: RecoveryProgressPhase,
        completedItems: Int,
        totalItems: Int,
        completedBytes: Int64,
        totalBytes: Int64
    ) {
        self.requestID = requestID
        self.itemID = itemID
        self.relativePath = relativePath
        self.phase = phase
        self.completedItems = completedItems
        self.totalItems = totalItems
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
    }

    public var itemName: String {
        relativePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Recovery"
    }
}

public enum RecoverySkipReason: String, Codable, Hashable, Sendable {
    case userChoice
}

public enum RecoveryItemStatus: Hashable, Sendable {
    case copied(destination: URL)
    case skipped(reason: RecoverySkipReason)
    case failed(message: String)
    case cancelled
}

public struct RecoveryItemResult: Identifiable, Hashable, Sendable {
    public let itemID: UUID
    public let relativePath: String
    public let status: RecoveryItemStatus
    public let metadataWarnings: [String]

    public var id: UUID { itemID }

    public init(
        itemID: UUID,
        relativePath: String,
        status: RecoveryItemStatus,
        metadataWarnings: [String] = []
    ) {
        self.itemID = itemID
        self.relativePath = relativePath
        self.status = status
        self.metadataWarnings = metadataWarnings
    }
}

public struct RecoveryOutcome: Hashable, Sendable {
    public let requestID: UUID
    public let results: [RecoveryItemResult]
    public let startedAt: Date
    public let finishedAt: Date
    public let wasCancelled: Bool

    public init(
        requestID: UUID,
        results: [RecoveryItemResult],
        startedAt: Date,
        finishedAt: Date,
        wasCancelled: Bool
    ) {
        self.requestID = requestID
        self.results = results
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.wasCancelled = wasCancelled
    }

    public var copiedCount: Int {
        results.reduce(into: 0) { count, result in
            if case .copied = result.status { count += 1 }
        }
    }

    public var skippedCount: Int {
        results.reduce(into: 0) { count, result in
            if case .skipped = result.status { count += 1 }
        }
    }

    public var failedCount: Int {
        results.reduce(into: 0) { count, result in
            if case .failed = result.status { count += 1 }
        }
    }
}

/// A compact `lstat` identity used to detect destination and source changes
/// after the confirmation sheet was shown.
struct RecoveryFileIdentity: Hashable, Sendable {
    let device: UInt64
    let inode: UInt64
    let mode: UInt16
    let size: Int64
    let modificationSeconds: Int64
    let modificationNanoseconds: Int64
}

public enum RecoveryError: Error, Equatable, LocalizedError, Sendable {
    case emptyRequest
    case duplicateItemID(UUID)
    case invalidRelativePath(String)
    case sourcePathMismatch(String)
    case sourceMissing(String)
    case unsupportedSourceType(String)
    case destinationUnavailable(String)
    case destinationNotDirectory(String)
    case destinationNotWritable(String)
    case confirmationRequired
    case unresolvedConflict(UUID)
    case choiceNotAllowed(conflictID: UUID, choice: RecoveryConflictChoice)
    case stalePreflight(String)
    case unsafePath(String)

    public var errorDescription: String? {
        switch self {
        case .emptyRequest:
            "Select at least one item to recover."
        case let .duplicateItemID(id):
            "The recovery request contains the duplicate item ID \(id)."
        case let .invalidRelativePath(path):
            "The relative path is invalid: \(path)"
        case let .sourcePathMismatch(path):
            "The selected source does not match its relative path: \(path)"
        case let .sourceMissing(path):
            "The source item is no longer available: \(path)"
        case let .unsupportedSourceType(path):
            "The source item type is not supported: \(path)"
        case let .destinationUnavailable(path):
            "The destination is unavailable: \(path)"
        case let .destinationNotDirectory(path):
            "The destination is not a folder: \(path)"
        case let .destinationNotWritable(path):
            "The destination is not writable: \(path)"
        case .confirmationRequired:
            "Review and confirm the recovery before copying."
        case let .unresolvedConflict(id):
            "A recovery conflict has no decision: \(id)."
        case let .choiceNotAllowed(id, choice):
            "The choice \(choice.rawValue) is not allowed for conflict \(id)."
        case let .stalePreflight(path):
            "An item changed after review. Review the recovery again: \(path)"
        case let .unsafePath(path):
            "Recovery stopped at an unsafe path: \(path)"
        }
    }
}
