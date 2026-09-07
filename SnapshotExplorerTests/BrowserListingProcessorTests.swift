import Foundation
import Testing
@testable import SnapshotExplorer

struct BrowserListingProcessorTests {
    @Test func naturalOrderingSearchAndRevisionChanges() async throws {
        let processor = BrowserListingProcessor()
        let items = [item("Report 10.txt"), item("Report 2.txt"), item("Résumé.txt")]
        let order = [KeyPathComparator(\BrowserItem.name, comparator: .localizedStandard)]
        let ordered = try await processor.results(for: items, revision: 1, sortOrder: order, searchText: "")
        #expect(ordered.map(\.name) == ["Report 2.txt", "Report 10.txt", "Résumé.txt"])
        let searched = try await processor.results(for: items, revision: 1, sortOrder: order, searchText: "resume")
        #expect(searched.map(\.name) == ["Résumé.txt"])
        let byKind = try await processor.results(for: items, revision: 1, sortOrder: order, searchText: "plain text")
        #expect(byKind.count == 3)
        let descending = [KeyPathComparator(\BrowserItem.name, comparator: .localizedStandard, order: .reverse)]
        let reversed = try await processor.results(for: items, revision: 1, sortOrder: descending, searchText: "Report")
        #expect(reversed.map(\.name) == ["Report 10.txt", "Report 2.txt"])
        let replaced = try await processor.results(for: [item("New.txt")], revision: 2, sortOrder: order, searchText: "")
        #expect(replaced.map(\.name) == ["New.txt"])
    }

    @Test func cancelledSearchDoesNotPublishResults() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await BrowserListingProcessor().results(
                for: [item("Report.txt")], revision: 1,
                sortOrder: [KeyPathComparator(\BrowserItem.name)], searchText: ""
            )
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test func pagesPublishImmediatelyThenAtMostTenTimesPerSecond() {
        var throttle = BrowserPublicationThrottle()
        let start = ContinuousClock.now
        let first = throttle.shouldPublish(now: start)
        #expect(first)
        for index in 1..<100 {
            let intermediate = throttle.shouldPublish(now: start.advanced(by: .milliseconds(index)))
            #expect(!intermediate)
        }
        let next = throttle.shouldPublish(now: start.advanced(by: .milliseconds(100)))
        #expect(next)
    }

    private func item(_ name: String) -> BrowserItem {
        let url = URL(fileURLWithPath: "/example/\(name)")
        return BrowserItem(id: url, url: url, relativePath: name, name: name,
                           kind: .file, contentTypeDescription: "Plain text",
                           modifiedAt: .distantPast, byteSize: 3, isHidden: false)
    }
}
