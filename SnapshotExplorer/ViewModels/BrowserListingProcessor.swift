import Foundation

/// Keeps sorting and searching off the main actor. Searching reuses the most
/// recent ordering; selection changes and animations never sort the directory.
actor BrowserListingProcessor {
    private var revision: Int?
    private var sortOrder: [KeyPathComparator<BrowserItem>] = []
    private var sortedItems: [BrowserItem] = []

    func results(
        for items: [BrowserItem],
        revision: Int,
        sortOrder: [KeyPathComparator<BrowserItem>],
        searchText: String
    ) throws -> [BrowserItem] {
        try Task.checkCancellation()
        if self.revision != revision || self.sortOrder != sortOrder {
            let sorted = items.sorted(using: sortOrder)
            try Task.checkCancellation()
            sortedItems = sorted
            self.revision = revision
            self.sortOrder = sortOrder
        }
        guard !searchText.isEmpty else { return sortedItems }
        return try sortedItems.filter {
            try Task.checkCancellation()
            return $0.name.localizedStandardContains(searchText)
                || $0.kindDescription.localizedStandardContains(searchText)
        }
    }
}

/// Publish the first page immediately, then at most ten times per second.
/// SMB metadata collection remains demand driven between publications.
struct BrowserPublicationThrottle {
    private var lastPublication: ContinuousClock.Instant?

    mutating func shouldPublish(now: ContinuousClock.Instant = .now) -> Bool {
        guard let lastPublication,
              lastPublication.duration(to: now) < .milliseconds(100) else {
            self.lastPublication = now
            return true
        }
        return false
    }
}
