import Darwin
import Foundation
import Testing
@testable import SnapshotExplorer

@Suite(.serialized)
struct RecoveryEngineTests {
    @Test func preflightAlwaysRequiresExplicitConfirmation() async throws {
        try await withTemporaryDirectory { root in
            let source = root.appendingPathComponent("source/report.txt")
            let destination = root.appendingPathComponent("destination")
            try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            try Data("report".utf8).write(to: source)

            let engine = RecoveryEngine()
            let preflight = try await engine.preflight(RecoveryRequest(
                sourceRootURL: source.deletingLastPathComponent(),
                items: [RecoverySourceItem(sourceURL: source, relativePath: "report.txt")],
                destination: .copyTo(directory: destination)
            ))
            #expect(preflight.requiresConfirmation)
            #expect(preflight.conflicts.isEmpty)
            await #expect(throws: RecoveryError.confirmationRequired) {
                _ = try await engine.recover(preflight, resolutions: .init())
            }
            #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("report.txt").path))
        }
    }

    @Test func copiesAndVerifiesAFileThroughStaging() async throws {
        try await withTemporaryDirectory { root in
            let source = root.appendingPathComponent("source/report.txt")
            let destination = root.appendingPathComponent("destination")
            try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            let expected = Data(repeating: 0x5A, count: 128 * 1024)
            try expected.write(to: source)

            let engine = RecoveryEngine()
            let request = RecoveryRequest(
                sourceRootURL: source.deletingLastPathComponent(),
                items: [RecoverySourceItem(sourceURL: source, relativePath: "report.txt")],
                destination: .copyTo(directory: destination)
            )
            let preflight = try await engine.preflight(request)
            let outcome = try await engine.recover(
                preflight,
                resolutions: .init(confirmed: true)
            )

            #expect(outcome.copiedCount == 1)
            #expect(outcome.failedCount == 0)
            #expect(try Data(contentsOf: destination.appendingPathComponent("report.txt")) == expected)
            #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).allSatisfy {
                !$0.hasPrefix(".snapshot-explorer-stage-")
            })
        }
    }

    @Test func existingFilesSupportAllThreePolicies() async throws {
        try await withTemporaryDirectory { root in
            let source = root.appendingPathComponent("source/report.txt")
            try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("new".utf8).write(to: source)

            for choice in RecoveryConflictChoice.allCases {
                let destination = root.appendingPathComponent("destination-\(choice.rawValue)")
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                let original = destination.appendingPathComponent("report.txt")
                try Data("old".utf8).write(to: original)

                let engine = RecoveryEngine()
                let preflight = try await engine.preflight(RecoveryRequest(
                    sourceRootURL: source.deletingLastPathComponent(),
                    items: [RecoverySourceItem(sourceURL: source, relativePath: "report.txt")],
                    destination: .copyTo(directory: destination)
                ))
                let conflict = try #require(preflight.conflicts.first)
                #expect(conflict.allowedChoices.contains(choice))
                let outcome = try await engine.recover(
                    preflight,
                    resolutions: .init(
                        confirmed: true,
                        perConflict: [conflict.id: choice]
                    )
                )

                switch choice {
                case .skip:
                    #expect(outcome.skippedCount == 1)
                    #expect(try String(contentsOf: original, encoding: .utf8) == "old")
                case .replace:
                    #expect(outcome.copiedCount == 1)
                    #expect(try String(contentsOf: original, encoding: .utf8) == "new")
                case .keepBoth:
                    #expect(outcome.copiedCount == 1)
                    #expect(try String(contentsOf: original, encoding: .utf8) == "old")
                    #expect(try String(contentsOf: conflict.keepBothDestinationURL, encoding: .utf8) == "new")
                }
            }
        }
    }

    @Test func directoryConflictCannotReplaceOrMerge() async throws {
        try await withTemporaryDirectory { root in
            let source = root.appendingPathComponent("source/folder")
            let destination = root.appendingPathComponent("destination")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try Data("source".utf8).write(to: source.appendingPathComponent("source.txt"))
            try FileManager.default.createDirectory(at: destination.appendingPathComponent("folder"), withIntermediateDirectories: true)
            try Data("live".utf8).write(to: destination.appendingPathComponent("folder/live.txt"))

            let engine = RecoveryEngine()
            let preflight = try await engine.preflight(RecoveryRequest(
                sourceRootURL: source.deletingLastPathComponent(),
                items: [RecoverySourceItem(sourceURL: source, relativePath: "folder")],
                destination: .copyTo(directory: destination)
            ))
            let conflict = try #require(preflight.conflicts.first)
            #expect(conflict.allowedChoices == [.keepBoth, .skip])
            await #expect(throws: RecoveryError.choiceNotAllowed(conflictID: conflict.id, choice: .replace)) {
                _ = try await engine.recover(
                    preflight,
                    resolutions: .init(confirmed: true, applyToAll: .replace)
                )
            }
            #expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent("folder/live.txt").path))
            #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("folder/source.txt").path))
        }
    }

    @Test func sourceSymlinkIsCopiedWithoutFollowingIt() async throws {
        try await withTemporaryDirectory { root in
            let sourceDirectory = root.appendingPathComponent("source")
            let destination = root.appendingPathComponent("destination")
            try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            try Data("secret".utf8).write(to: sourceDirectory.appendingPathComponent("target.txt"))
            let link = sourceDirectory.appendingPathComponent("link.txt")
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "target.txt")

            let engine = RecoveryEngine()
            let preflight = try await engine.preflight(RecoveryRequest(
                sourceRootURL: sourceDirectory,
                items: [RecoverySourceItem(sourceURL: link, relativePath: "link.txt")],
                destination: .copyTo(directory: destination)
            ))
            let outcome = try await engine.recover(preflight, resolutions: .init(confirmed: true))
            #expect(outcome.copiedCount == 1)

            let copied = destination.appendingPathComponent("link.txt")
            let copiedStat = try #require(try RecoveryFileSystem.lstatURL(copied))
            #expect(copiedStat.st_mode & S_IFMT == S_IFLNK)
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: copied.path) == "target.txt")
        }
    }

    @Test func staleDestinationFailsWithoutReplacingIt() async throws {
        try await withTemporaryDirectory { root in
            let source = root.appendingPathComponent("source/file.txt")
            let destination = root.appendingPathComponent("destination")
            try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            try Data("snapshot".utf8).write(to: source)

            let engine = RecoveryEngine()
            let preflight = try await engine.preflight(RecoveryRequest(
                sourceRootURL: source.deletingLastPathComponent(),
                items: [RecoverySourceItem(sourceURL: source, relativePath: "file.txt")],
                destination: .copyTo(directory: destination)
            ))
            try Data("appeared later".utf8).write(to: destination.appendingPathComponent("file.txt"))
            let outcome = try await engine.recover(preflight, resolutions: .init(confirmed: true))

            #expect(outcome.failedCount == 1)
            #expect(try String(contentsOf: destination.appendingPathComponent("file.txt"), encoding: .utf8) == "appeared later")
        }
    }

    @Test func swappedIntermediateDestinationParentCannotRedirectRecovery() async throws {
        try await withTemporaryDirectory { root in
            let sourceRoot = root.appendingPathComponent("source")
            let sourceParent = sourceRoot.appendingPathComponent("approved")
            let destinationRoot = root.appendingPathComponent("destination")
            let destinationParent = destinationRoot.appendingPathComponent("approved")
            let movedParent = destinationRoot.appendingPathComponent("approved-before-swap")
            let outside = root.appendingPathComponent("outside")
            try FileManager.default.createDirectory(at: sourceParent, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: destinationParent, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            let source = sourceParent.appendingPathComponent("report.txt")
            try Data("snapshot data".utf8).write(to: source)

            let engine = RecoveryEngine()
            let preflight = try await engine.preflight(RecoveryRequest(
                sourceRootURL: sourceRoot,
                items: [RecoverySourceItem(sourceURL: source, relativePath: "approved/report.txt")],
                destination: .restoreOriginal(liveMountRoot: destinationRoot)
            ))
            let mutation = OneShotMutation()
            let outcome = try await engine.recover(
                preflight,
                resolutions: .init(confirmed: true)
            ) { progress in
                // This callback is awaited after the pathname-only
                // revalidation and before recovery pins the parent. It makes
                // the race deterministic instead of relying on timing.
                if progress.phase == .copying, progress.completedBytes == 0 {
                    await mutation.run {
                        try FileManager.default.moveItem(at: destinationParent, to: movedParent)
                        try FileManager.default.createSymbolicLink(
                            atPath: destinationParent.path,
                            withDestinationPath: outside.path
                        )
                    }
                }
            }

            let mutationState = await mutation.state
            #expect(mutationState.didRun)
            #expect(mutationState.failure == nil)
            #expect(outcome.failedCount == 1)
            #expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("report.txt").path))
            #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).allSatisfy {
                !$0.hasPrefix(".snapshot-explorer-stage-")
            })
            #expect(try FileManager.default.contentsOfDirectory(atPath: movedParent.path).allSatisfy {
                !$0.hasPrefix(".snapshot-explorer-stage-")
            })
        }
    }

    @Test func replaceDoesNotDeleteDestinationSwappedAfterReview() async throws {
        try await withTemporaryDirectory { root in
            let sourceRoot = root.appendingPathComponent("source")
            let destinationRoot = root.appendingPathComponent("destination")
            try FileManager.default.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: destinationRoot, withIntermediateDirectories: true)
            let source = sourceRoot.appendingPathComponent("report.txt")
            let destination = destinationRoot.appendingPathComponent("report.txt")
            try Data("snapshot data".utf8).write(to: source)
            try Data("reviewed live data".utf8).write(to: destination)

            let engine = RecoveryEngine()
            let preflight = try await engine.preflight(RecoveryRequest(
                sourceRootURL: sourceRoot,
                items: [RecoverySourceItem(sourceURL: source, relativePath: "report.txt")],
                destination: .copyTo(directory: destinationRoot)
            ))
            let conflict = try #require(preflight.conflicts.first)
            let mutation = OneShotMutation()
            let replacement = destinationRoot.appendingPathComponent("third-party-replacement.tmp")
            let outcome = try await engine.recover(
                preflight,
                resolutions: .init(confirmed: true, perConflict: [conflict.id: .replace])
            ) { progress in
                // Recovery has finished staging and verification at this
                // point, but has not entered its descriptor-relative commit.
                if progress.phase == .committing {
                    await mutation.run {
                        try Data("third-party data".utf8).write(to: replacement)
                        let result = replacement.path.withCString { sourcePath in
                            destination.path.withCString { destinationPath in
                                Darwin.rename(sourcePath, destinationPath)
                            }
                        }
                        guard result == 0 else {
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                    }
                }
            }

            let mutationState = await mutation.state
            #expect(mutationState.didRun)
            #expect(mutationState.failure == nil)
            #expect(outcome.failedCount == 1)
            #expect(try String(contentsOf: destination, encoding: .utf8) == "third-party data")
            #expect(try FileManager.default.contentsOfDirectory(atPath: destinationRoot.path).allSatisfy {
                !$0.hasPrefix(".snapshot-explorer-stage-")
            })
        }
    }

    @Test func sourceMustExactlyMatchTrustedRootAndRelativePath() async throws {
        try await withTemporaryDirectory { root in
            let trusted = root.appendingPathComponent("trusted")
            let outside = root.appendingPathComponent("outside")
            let destination = root.appendingPathComponent("destination")
            try FileManager.default.createDirectory(at: trusted, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            let outsideFile = outside.appendingPathComponent("same-name.txt")
            try Data("outside".utf8).write(to: outsideFile)

            let engine = RecoveryEngine()
            await #expect(throws: RecoveryError.sourcePathMismatch("same-name.txt")) {
                _ = try await engine.preflight(RecoveryRequest(
                    sourceRootURL: trusted,
                    items: [RecoverySourceItem(sourceURL: outsideFile, relativePath: "same-name.txt")],
                    destination: .copyTo(directory: destination)
                ))
            }
        }
    }

    @Test func intermediateSourceSymlinkIsRejected() async throws {
        try await withTemporaryDirectory { root in
            let trusted = root.appendingPathComponent("trusted")
            let outside = root.appendingPathComponent("outside")
            let destination = root.appendingPathComponent("destination")
            try FileManager.default.createDirectory(at: trusted, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            try Data("outside".utf8).write(to: outside.appendingPathComponent("file.txt"))
            try FileManager.default.createSymbolicLink(
                atPath: trusted.appendingPathComponent("redirect").path,
                withDestinationPath: outside.path
            )

            let source = trusted.appendingPathComponent("redirect/file.txt")
            let engine = RecoveryEngine()
            await #expect(throws: RecoveryError.unsafePath(trusted.appendingPathComponent("redirect").path)) {
                _ = try await engine.preflight(RecoveryRequest(
                    sourceRootURL: trusted,
                    items: [RecoverySourceItem(sourceURL: source, relativePath: "redirect/file.txt")],
                    destination: .copyTo(directory: destination)
                ))
            }
        }
    }

    @Test func duplicateRequestDestinationsCanBothKeepBoth() async throws {
        try await withTemporaryDirectory { root in
            let sourceRoot = root.appendingPathComponent("source")
            let firstDirectory = sourceRoot.appendingPathComponent("one")
            let secondDirectory = sourceRoot.appendingPathComponent("two")
            let destination = root.appendingPathComponent("destination")
            try FileManager.default.createDirectory(at: firstDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: secondDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            let first = firstDirectory.appendingPathComponent("same.txt")
            let second = secondDirectory.appendingPathComponent("same.txt")
            try Data("first".utf8).write(to: first)
            try Data("second".utf8).write(to: second)

            let engine = RecoveryEngine()
            let preflight = try await engine.preflight(RecoveryRequest(
                sourceRootURL: sourceRoot,
                items: [
                    RecoverySourceItem(sourceURL: first, relativePath: "one/same.txt"),
                    RecoverySourceItem(sourceURL: second, relativePath: "two/same.txt")
                ],
                destination: .copyTo(directory: destination)
            ))
            let duplicateConflict = try #require(preflight.conflicts.first)
            #expect(duplicateConflict.reason == .duplicateRequestDestination)
            let outcome = try await engine.recover(
                preflight,
                resolutions: .init(confirmed: true, applyToAll: .keepBoth)
            )

            #expect(outcome.copiedCount == 2)
            #expect(try String(contentsOf: destination.appendingPathComponent("same.txt"), encoding: .utf8) == "first")
            #expect(try String(contentsOf: duplicateConflict.keepBothDestinationURL, encoding: .utf8) == "second")
        }
    }

    @Test func copyReportsByteProgressBeforeFinishing() async throws {
        try await withTemporaryDirectory { root in
            let sourceRoot = root.appendingPathComponent("source")
            let destination = root.appendingPathComponent("destination")
            try FileManager.default.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            let source = sourceRoot.appendingPathComponent("large.bin")
            try Data(repeating: 0x42, count: 16 * 1024 * 1024).write(to: source)

            let recorder = ProgressRecorder()
            let engine = RecoveryEngine()
            let preflight = try await engine.preflight(RecoveryRequest(
                sourceRootURL: sourceRoot,
                items: [RecoverySourceItem(sourceURL: source, relativePath: "large.bin")],
                destination: .copyTo(directory: destination)
            ))
            _ = try await engine.recover(
                preflight,
                resolutions: .init(confirmed: true)
            ) { value in
                await recorder.record(value)
            }
            let values = await recorder.values
            #expect(values.contains { $0.phase == .copying && $0.completedBytes > 0 })
        }
    }

    private func withTemporaryDirectory<T: Sendable>(
        _ body: (URL) async throws -> T
    ) async throws -> T {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SnapshotExplorerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        return try await body(root)
    }
}

private actor ProgressRecorder {
    private(set) var values: [RecoveryProgress] = []
    func record(_ value: RecoveryProgress) { values.append(value) }
}

private actor OneShotMutation {
    private var didRun = false
    private var failure: String?

    func run(_ operation: @Sendable () throws -> Void) {
        guard !didRun else { return }
        didRun = true
        do {
            try operation()
        } catch {
            failure = String(describing: error)
        }
    }

    var state: (didRun: Bool, failure: String?) {
        (didRun, failure)
    }
}
