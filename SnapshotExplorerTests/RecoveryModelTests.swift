import Foundation
import Testing
@testable import SnapshotExplorer

struct RecoveryModelTests {
    @Test func relativePathValidationRejectsTraversalAndAmbiguity() throws {
        let invalid = ["", "/absolute", "../secret", "a/../secret", "a//b", "./file", "a/./b"]
        for path in invalid {
            #expect(throws: RecoveryError.self) {
                _ = try RecoveryFileSystem.pathComponents(validating: path)
            }
        }
        #expect(try RecoveryFileSystem.pathComponents(validating: "folder/report.txt") == ["folder", "report.txt"])
    }

    @Test func conflictResolutionPrefersPerItemChoice() {
        let conflictID = UUID()
        let resolution = RecoveryConflictResolutions(
            confirmed: true,
            perConflict: [conflictID: .skip],
            applyToAll: .keepBoth
        )
        let conflict = RecoveryConflict(
            id: conflictID,
            itemID: UUID(),
            sourceURL: URL(fileURLWithPath: "/source"),
            destinationURL: URL(fileURLWithPath: "/destination"),
            sourceKind: .regularFile,
            destinationKind: .regularFile,
            reason: .destinationExists,
            allowedChoices: [.keepBoth, .replace, .skip],
            keepBothDestinationURL: URL(fileURLWithPath: "/destination copy")
        )
        #expect(resolution.choice(for: conflict) == .skip)
    }

    @Test func progressProvidesSafeItemName() {
        let progress = RecoveryProgress(
            requestID: UUID(),
            itemID: UUID(),
            relativePath: "reports/annual.pdf",
            phase: .copying,
            completedItems: 0,
            totalItems: 1,
            completedBytes: 5,
            totalBytes: 10
        )
        #expect(progress.itemName == "annual.pdf")
    }
}

