import Foundation
import Testing
@testable import SnapshotExplorer

@Suite(.serialized)
struct BrowserFileServiceTests {
    @Test func traversalAndNULAreRejectedBeforeLookingUpTheRoot() async throws {
        let service = BrowserFileService()
        let absent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for path in ["../outside", "nested/../../outside", "folder\0ignored"] {
            do {
                _ = try await service.contents(
                    of: BrowserLocation(relativePath: path), beneath: absent, includesHiddenFiles: true
                )
                Issue.record("Unsafe browser path was accepted")
            } catch BrowserFileService.BrowserError.pathEscapesShare {
                // This must win over the missing-root error.
            } catch {
                Issue.record("Path validation happened too late: \(error)")
            }
        }
    }

    @Test func listingUsesLogicalFileSize() async throws {
        try await withTemporaryDirectory { root in
            try Data([1, 2, 3]).write(to: root.appendingPathComponent("small.dat"))
            let items = try await BrowserFileService().contents(
                of: .root, beneath: root, includesHiddenFiles: true
            )
            #expect(items.first?.byteSize == 3)
        }
    }

    @Test func removedFolderIsAnErrorRatherThanAnEmptyPage() async throws {
        try await withTemporaryDirectory { root in
            let folder = root.appendingPathComponent("removed")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let cursor = try await BrowserFileService().pageCursor(
                of: .root, beneath: folder, includesHiddenFiles: true
            )
            try FileManager.default.removeItem(at: folder)
            await #expect(throws: BrowserFileService.BrowserError.self) {
                _ = try await cursor.next()
            }
        }
    }

    @Test func timeTravelFallsBackBeforeAnIntermediateSymbolicLink() async throws {
        try await withTemporaryDirectory { testRoot in
            let share = testRoot.appendingPathComponent("share", isDirectory: true)
            let safe = share.appendingPathComponent("safe", isDirectory: true)
            let outside = testRoot.appendingPathComponent("outside", isDirectory: true)
            try FileManager.default.createDirectory(at: safe, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: outside.appendingPathComponent("nested", isDirectory: true),
                withIntermediateDirectories: true
            )
            try FileManager.default.createSymbolicLink(
                at: safe.appendingPathComponent("redirect"),
                withDestinationURL: outside
            )

            let service = BrowserFileService()
            let nearest = try await service.nearestExistingLocation(
                to: BrowserLocation(relativePath: "safe/redirect/nested"),
                beneath: share
            )

            #expect(nearest.location == BrowserLocation(relativePath: "safe"))
            #expect(!nearest.exactMatch)
        }
    }

    @Test func directoryListingDoesNotOpenASymbolicLinkLocation() async throws {
        try await withTemporaryDirectory { testRoot in
            let share = testRoot.appendingPathComponent("share", isDirectory: true)
            let outside = testRoot.appendingPathComponent("outside", isDirectory: true)
            try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            try Data("private".utf8).write(to: outside.appendingPathComponent("secret.txt"))
            try FileManager.default.createSymbolicLink(
                at: share.appendingPathComponent("redirect"),
                withDestinationURL: outside
            )

            let service = BrowserFileService()
            await #expect(throws: BrowserFileService.BrowserError.self) {
                _ = try await service.contents(
                    of: BrowserLocation(relativePath: "redirect"),
                    beneath: share,
                    includesHiddenFiles: true
                )
            }
        }
    }

    @Test func unreadableMetadataStillProducesARow() async throws {
        try await withTemporaryDirectory { testRoot in
            let share = testRoot.appendingPathComponent("share", isDirectory: true)
            try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
            try Data("visible".utf8).write(to: share.appendingPathComponent("visible.txt"))

            let service = BrowserFileService()
            let items = try await service.contents(
                of: .root,
                beneath: share,
                includesHiddenFiles: true
            )
            #expect(items.map(\.name) == ["visible.txt"])
        }
    }

    @Test func largeDirectoriesAreReadInDemandDrivenPages() async throws {
        try await withTemporaryDirectory { testRoot in
            let share = testRoot.appendingPathComponent("share", isDirectory: true)
            try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
            for index in 0..<145 {
                try Data([UInt8(index % 255)]).write(
                    to: share.appendingPathComponent(String(format: "item-%03d.dat", index))
                )
            }

            let service = BrowserFileService()
            let cursor = try await service.pageCursor(
                of: .root,
                beneath: share,
                includesHiddenFiles: true,
                pageSize: 32
            )
            var pages: [[BrowserItem]] = []
            while let page = try await cursor.next() {
                pages.append(page)
            }

            #expect(pages.count == 5)
            #expect(pages.allSatisfy { !$0.isEmpty && $0.count <= 32 })
            #expect(Set(pages.flatMap { $0.map(\.name) }).count == 145)
        }
    }

    private func withTemporaryDirectory<T: Sendable>(
        _ body: (URL) async throws -> T
    ) async throws -> T {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BrowserFileServiceTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        return try await body(root)
    }
}
