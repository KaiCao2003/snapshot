import Foundation

/// An item selected in a live or historical browser.
///
/// `relativePath` is the item's location relative to the root of the selected
/// SMB view. It is used to safely reconstruct the original location without
/// accepting an arbitrary destination URL from the caller.
public struct RecoverySourceItem: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let sourceURL: URL
    public let relativePath: String

    public init(
        id: UUID = UUID(),
        sourceURL: URL,
        relativePath: String
    ) {
        self.id = id
        self.sourceURL = sourceURL.standardizedFileURL
        self.relativePath = relativePath
    }
}

public enum RecoveryDestinationMode: Hashable, Sendable {
    /// Copy each selected item directly into this directory.
    case copyTo(directory: URL)

    /// Reconstruct each selected relative path below the live share root.
    case restoreOriginal(liveMountRoot: URL)

    public var rootURL: URL {
        switch self {
        case let .copyTo(directory): directory.standardizedFileURL
        case let .restoreOriginal(liveMountRoot): liveMountRoot.standardizedFileURL
        }
    }
}

/// A recovery request is inert until it has been preflighted and explicitly
/// confirmed. Preflighting never creates directories or changes destination
/// data.
public struct RecoveryRequest: Identifiable, Hashable, Sendable {
    public let id: UUID
    /// Trusted root of the live or leased historical view containing every
    /// selected `sourceURL`.
    public let sourceRootURL: URL
    public let items: [RecoverySourceItem]
    public let destination: RecoveryDestinationMode

    public init(
        id: UUID = UUID(),
        sourceRootURL: URL,
        items: [RecoverySourceItem],
        destination: RecoveryDestinationMode
    ) {
        self.id = id
        self.sourceRootURL = sourceRootURL.standardizedFileURL
        self.items = items
        self.destination = destination
    }
}
