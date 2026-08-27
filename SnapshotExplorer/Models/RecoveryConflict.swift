import Foundation

public enum RecoveryFileKind: String, Codable, Hashable, Sendable {
    case regularFile
    case directory
    case package
    case symbolicLink
    case other

    public var displayName: String {
        switch self {
        case .regularFile: "File"
        case .directory: "Folder"
        case .package: "Package"
        case .symbolicLink: "Symbolic Link"
        case .other: "Item"
        }
    }
}

public enum RecoveryConflictChoice: String, Codable, CaseIterable, Hashable, Sendable {
    case keepBoth
    case replace
    case skip
}

public enum RecoveryConflictReason: String, Codable, Hashable, Sendable {
    case destinationExists
    case duplicateRequestDestination
}

public struct RecoveryConflict: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let itemID: UUID
    public let sourceURL: URL
    public let destinationURL: URL
    public let sourceKind: RecoveryFileKind
    public let destinationKind: RecoveryFileKind?
    public let reason: RecoveryConflictReason
    public let allowedChoices: Set<RecoveryConflictChoice>
    public let keepBothDestinationURL: URL

    public init(
        id: UUID = UUID(),
        itemID: UUID,
        sourceURL: URL,
        destinationURL: URL,
        sourceKind: RecoveryFileKind,
        destinationKind: RecoveryFileKind?,
        reason: RecoveryConflictReason,
        allowedChoices: Set<RecoveryConflictChoice>,
        keepBothDestinationURL: URL
    ) {
        self.id = id
        self.itemID = itemID
        self.sourceURL = sourceURL
        self.destinationURL = destinationURL
        self.sourceKind = sourceKind
        self.destinationKind = destinationKind
        self.reason = reason
        self.allowedChoices = allowedChoices
        self.keepBothDestinationURL = keepBothDestinationURL
    }
}

/// Decisions returned by the conflict/review sheet.
///
/// The sheet must set `confirmed` even when `RecoveryPreflight.conflicts` is
/// empty. A per-conflict choice overrides `applyToAll`.
public struct RecoveryConflictResolutions: Hashable, Sendable {
    public var confirmed: Bool
    public var perConflict: [UUID: RecoveryConflictChoice]
    public var applyToAll: RecoveryConflictChoice?

    public init(
        confirmed: Bool = false,
        perConflict: [UUID: RecoveryConflictChoice] = [:],
        applyToAll: RecoveryConflictChoice? = nil
    ) {
        self.confirmed = confirmed
        self.perConflict = perConflict
        self.applyToAll = applyToAll
    }

    public func choice(for conflict: RecoveryConflict) -> RecoveryConflictChoice? {
        perConflict[conflict.id] ?? applyToAll
    }
}

