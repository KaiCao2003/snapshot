import Darwin
import Foundation

/// Safely copies selected items out of a snapshot or live SMB view.
///
/// This actor serializes a given engine instance's recovery work. Blocking
/// filesystem and libcopyfile operations run in detached tasks, never on the
/// main actor.
public actor RecoveryEngine {
    public typealias ProgressHandler = @Sendable (RecoveryProgress) async -> Void

    public init() {}

    /// Inspects every source and destination without mutating either one.
    public func preflight(_ request: RecoveryRequest) async throws -> RecoveryPreflight {
        let operation = Task.detached(priority: .userInitiated) {
            try Self.performPreflight(request)
        }
        return try await withTaskCancellationHandler {
            try await operation.value
        } onCancel: {
            operation.cancel()
        }
    }

    /// Executes a reviewed preflight. `confirmed` is required even when there
    /// are no destination conflicts, so the app always presents its review
    /// sheet before creating folders or copying data.
    public func recover(
        _ preflight: RecoveryPreflight,
        resolutions: RecoveryConflictResolutions,
        progress: @escaping ProgressHandler = { _ in }
    ) async throws -> RecoveryOutcome {
        guard resolutions.confirmed else { throw RecoveryError.confirmationRequired }
        let choices = try Self.validate(resolutions: resolutions, for: preflight.conflicts)
        let startedAt = Date()
        var results: [RecoveryItemResult] = []
        var completedItems = 0
        var committedBytes: Int64 = 0
        var wasCancelled = false

        await progress(Self.progress(
            preflight: preflight,
            item: nil,
            phase: .preparing,
            completedItems: completedItems,
            completedBytes: committedBytes
        ))

        for prepared in preflight.items {
            if Task.isCancelled {
                wasCancelled = true
                results.append(contentsOf: Self.cancelledResults(
                    for: preflight.items.dropFirst(results.count)
                ))
                break
            }

            let conflict = preflight.conflicts.first { $0.itemID == prepared.item.id }
            let choice = conflict.flatMap { choices[$0.id] }
            if choice == .skip {
                results.append(RecoveryItemResult(
                    itemID: prepared.item.id,
                    relativePath: prepared.item.relativePath,
                    status: .skipped(reason: .userChoice)
                ))
                completedItems += 1
                await progress(Self.progress(
                    preflight: preflight,
                    item: prepared,
                    phase: .finished,
                    completedItems: completedItems,
                    completedBytes: committedBytes
                ))
                continue
            }

            var finalDestination = prepared.destinationURL
            if choice == .keepBoth, let conflict {
                finalDestination = conflict.keepBothDestinationURL
            }

            do {
                let itemResult = try await recoverOne(
                    prepared,
                    conflict: conflict,
                    choice: choice,
                    finalDestination: finalDestination,
                    preflight: preflight,
                    baseCompletedItems: completedItems,
                    baseCompletedBytes: committedBytes,
                    progress: progress
                )
                results.append(itemResult)
                if case .copied = itemResult.status {
                    committedBytes += prepared.metrics.byteCount
                }
                completedItems += 1
            } catch is CancellationError {
                wasCancelled = true
                results.append(RecoveryItemResult(
                    itemID: prepared.item.id,
                    relativePath: prepared.item.relativePath,
                    status: .cancelled
                ))
                results.append(contentsOf: Self.cancelledResults(
                    for: preflight.items.dropFirst(results.count)
                ))
                break
            } catch {
                results.append(RecoveryItemResult(
                    itemID: prepared.item.id,
                    relativePath: prepared.item.relativePath,
                    status: .failed(message: Self.describe(error))
                ))
                completedItems += 1
            }
        }

        let outcome = RecoveryOutcome(
            requestID: preflight.request.id,
            results: results,
            startedAt: startedAt,
            finishedAt: Date(),
            wasCancelled: wasCancelled
        )
        await progress(Self.progress(
            preflight: preflight,
            item: nil,
            phase: .finished,
            completedItems: results.count,
            completedBytes: committedBytes
        ))
        return outcome
    }

    private func recoverOne(
        _ prepared: RecoveryPreparedItem,
        conflict: RecoveryConflict?,
        choice: RecoveryConflictChoice?,
        finalDestination: URL,
        preflight: RecoveryPreflight,
        baseCompletedItems: Int,
        baseCompletedBytes: Int64,
        progress: @escaping ProgressHandler
    ) async throws -> RecoveryItemResult {
        try await Task.detached(priority: .userInitiated) {
            try Self.revalidate(
                prepared,
                conflict: conflict,
                choice: choice,
                finalDestination: finalDestination,
                root: preflight.request.destination.rootURL
            )
        }.value

        await progress(Self.progress(
            preflight: preflight,
            item: prepared,
            phase: .copying,
            completedItems: baseCompletedItems,
            completedBytes: baseCompletedBytes
        ))

        let stageName = ".snapshot-explorer-stage-\(UUID().uuidString)"
        let pinned = try await Task.detached(priority: .userInitiated) {
            let source = try RecoveryFileSystem.pin(
                prepared.item.sourceURL,
                below: preflight.request.sourceRootURL,
                createMissingParents: false
            )
            let destination = try RecoveryFileSystem.pin(
                finalDestination,
                below: preflight.request.destination.rootURL,
                createMissingParents: true
            )
            guard finalDestination.deletingLastPathComponent().standardizedFileURL
                == prepared.destinationURL.deletingLastPathComponent().standardizedFileURL else {
                throw RecoveryError.unsafePath(finalDestination.path)
            }
            let originalDestination = destination.replacingName(prepared.destinationURL.lastPathComponent)
            try Self.revalidatePinned(
                prepared,
                conflict: conflict,
                choice: choice,
                finalDestination: destination,
                originalDestination: originalDestination,
                source: source
            )
            guard RecoveryFileSystem.isDirectoryWritable(destination.parent) else {
                throw RecoveryError.destinationNotWritable(finalDestination.deletingLastPathComponent().path)
            }
            let stage = destination.replacingName(stageName)
            guard try RecoveryFileSystem.stat(at: stage) == nil else {
                throw RecoveryError.unsafePath(stage.displayURL.path)
            }
            return PinnedRecoveryPaths(source: source, destination: destination, stage: stage)
        }.value
        var warnings: [String] = []
        do {
            let itemBytes = prepared.metrics.byteCount
            let latestBytes = LockedProgressValue()
            let copyTask = Task {
                try await RecoveryCopyfile.copy(
                    from: pinned.source,
                    to: pinned.stage
                ) { copied in
                    latestBytes.set(min(max(0, copied), itemBytes))
                }
            }
            let progressTask = Task {
                while !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(100))
                    await progress(Self.progress(
                        preflight: preflight,
                        item: prepared,
                        phase: .copying,
                        completedItems: baseCompletedItems,
                        completedBytes: baseCompletedBytes + latestBytes.value
                    ))
                }
            }
            do {
                warnings = try await withTaskCancellationHandler {
                    try await copyTask.value
                } onCancel: {
                    copyTask.cancel()
                }
                progressTask.cancel()
            } catch {
                progressTask.cancel()
                copyTask.cancel()
                throw error
            }

            await progress(Self.progress(
                preflight: preflight,
                item: prepared,
                phase: .copying,
                completedItems: baseCompletedItems,
                completedBytes: baseCompletedBytes + latestBytes.value
            ))
            try Task.checkCancellation()

            await progress(Self.progress(
                preflight: preflight,
                item: prepared,
                phase: .verifying,
                completedItems: baseCompletedItems,
                completedBytes: baseCompletedBytes + itemBytes
            ))
            try await Task.detached(priority: .userInitiated) {
                try RecoveryFileSystem.verifyTree(at: pinned.stage, expected: prepared.metrics)
            }.value
            try Task.checkCancellation()

            await progress(Self.progress(
                preflight: preflight,
                item: prepared,
                phase: .committing,
                completedItems: baseCompletedItems,
                completedBytes: baseCompletedBytes + itemBytes
            ))
            warnings.append(contentsOf: try await Task.detached(priority: .userInitiated) {
                try RecoveryFileSystem.verifyStillNamed(pinned.destination)
                return try Self.commit(
                    stage: pinned.stage,
                    destination: pinned.destination,
                    expectedDestinationIdentity: prepared.destinationIdentity,
                    expectedDestinationKind: conflict?.destinationKind,
                    replacing: choice == .replace
                )
            }.value)
        } catch {
            await progress(Self.progress(
                preflight: preflight,
                item: prepared,
                phase: .cleaningUp,
                completedItems: baseCompletedItems,
                completedBytes: baseCompletedBytes
            ))
            if !(error is RecoveryCommitError) {
                do {
                    try await Task.detached(priority: .utility) {
                        try RecoveryFileSystem.removeIfPresent(at: pinned.stage)
                    }.value
                } catch {
                    warnings.append("A partial staged copy remains at \(pinned.stage.displayURL.path).")
                }
            }
            if error is CancellationError { throw CancellationError() }
            throw error
        }

        await progress(Self.progress(
            preflight: preflight,
            item: prepared,
            phase: .finished,
            completedItems: baseCompletedItems + 1,
            completedBytes: baseCompletedBytes + prepared.metrics.byteCount
        ))
        return RecoveryItemResult(
            itemID: prepared.item.id,
            relativePath: prepared.item.relativePath,
            status: .copied(destination: finalDestination),
            metadataWarnings: warnings
        )
    }

    private nonisolated static func performPreflight(_ request: RecoveryRequest) throws -> RecoveryPreflight {
        guard !request.items.isEmpty else { throw RecoveryError.emptyRequest }
        var seenIDs = Set<UUID>()
        for item in request.items where !seenIDs.insert(item.id).inserted {
            throw RecoveryError.duplicateItemID(item.id)
        }

        let destinationRoot = request.destination.rootURL
        guard let rootInfo = try RecoveryFileSystem.lstatURL(destinationRoot) else {
            throw RecoveryError.destinationUnavailable(destinationRoot.path)
        }
        guard rootInfo.st_mode & S_IFMT == S_IFDIR else {
            throw RecoveryError.destinationNotDirectory(destinationRoot.path)
        }
        guard RecoveryFileSystem.isWritableDirectory(destinationRoot) else {
            throw RecoveryError.destinationNotWritable(destinationRoot.path)
        }

        var prepared: [RecoveryPreparedItem] = []
        var conflicts: [RecoveryConflict] = []
        var occupied = Set<String>()
        var claimedDestinations = Set<String>()
        var metrics = RecoveryMetrics.zero

        for item in request.items {
            try Task.checkCancellation()
            let components = try RecoveryFileSystem.pathComponents(validating: item.relativePath)
            let expectedSource = RecoveryFileSystem.append(components, to: request.sourceRootURL)
            guard expectedSource.standardizedFileURL == item.sourceURL.standardizedFileURL else {
                throw RecoveryError.sourcePathMismatch(item.relativePath)
            }
            try RecoveryFileSystem.validateSourcePath(
                components: components,
                below: request.sourceRootURL
            )
            guard let sourceInfo = try RecoveryFileSystem.lstatURL(item.sourceURL),
                  let sourceIdentity = try RecoveryFileSystem.identity(of: item.sourceURL),
                  let sourceKind = try RecoveryFileSystem.kind(of: item.sourceURL, stat: sourceInfo) else {
                throw RecoveryError.sourceMissing(item.sourceURL.path)
            }
            guard sourceKind != .other else {
                throw RecoveryError.unsupportedSourceType(item.sourceURL.path)
            }
            let destination: URL
            switch request.destination {
            case let .copyTo(directory):
                destination = directory.appendingPathComponent(components.last!, isDirectory: sourceKind == .directory)
            case let .restoreOriginal(liveMountRoot):
                destination = RecoveryFileSystem.append(components, to: liveMountRoot)
            }

            // This also rejects an existing symlink in any parent component.
            _ = try RecoveryFileSystem.existingSafeParent(of: destination, below: destinationRoot)
            let itemMetrics = try RecoveryFileSystem.metrics(of: item.sourceURL).publicValue
            let destinationInfo = try RecoveryFileSystem.lstatURL(destination)
            let destinationIdentity = try RecoveryFileSystem.identity(of: destination)
            let destinationKind = try RecoveryFileSystem.kind(of: destination, stat: destinationInfo)
            let pathKey = destination.standardizedFileURL.path
            let duplicateDestination = !claimedDestinations.insert(pathKey).inserted
            occupied.insert(pathKey)

            let preparedItem = RecoveryPreparedItem(
                item: item,
                sourceKind: sourceKind,
                destinationURL: destination,
                metrics: itemMetrics,
                sourceIdentity: sourceIdentity,
                destinationIdentity: destinationIdentity
            )
            prepared.append(preparedItem)
            metrics = RecoveryMetrics(
                itemCount: metrics.itemCount + itemMetrics.itemCount,
                byteCount: metrics.byteCount + itemMetrics.byteCount
            )

            if destinationInfo != nil || duplicateDestination {
                let allowed: Set<RecoveryConflictChoice>
                if sourceKind == .directory || destinationKind == .directory || duplicateDestination {
                    allowed = [.keepBoth, .skip]
                } else {
                    allowed = [.keepBoth, .replace, .skip]
                }
                let keepBoth = try RecoveryFileSystem.keepBothURL(for: destination, occupied: &occupied)
                conflicts.append(RecoveryConflict(
                    itemID: item.id,
                    sourceURL: item.sourceURL,
                    destinationURL: destination,
                    sourceKind: sourceKind,
                    destinationKind: destinationKind,
                    reason: duplicateDestination ? .duplicateRequestDestination : .destinationExists,
                    allowedChoices: allowed,
                    keepBothDestinationURL: keepBoth
                ))
            }
        }

        return RecoveryPreflight(
            request: request,
            items: prepared,
            conflicts: conflicts,
            metrics: metrics
        )
    }

    private nonisolated static func validate(
        resolutions: RecoveryConflictResolutions,
        for conflicts: [RecoveryConflict]
    ) throws -> [UUID: RecoveryConflictChoice] {
        var result: [UUID: RecoveryConflictChoice] = [:]
        for conflict in conflicts {
            guard let choice = resolutions.choice(for: conflict) else {
                throw RecoveryError.unresolvedConflict(conflict.id)
            }
            guard conflict.allowedChoices.contains(choice) else {
                throw RecoveryError.choiceNotAllowed(conflictID: conflict.id, choice: choice)
            }
            result[conflict.id] = choice
        }
        return result
    }

    private nonisolated static func revalidate(
        _ prepared: RecoveryPreparedItem,
        conflict: RecoveryConflict?,
        choice: RecoveryConflictChoice?,
        finalDestination: URL,
        root: URL
    ) throws {
        guard try RecoveryFileSystem.identity(of: prepared.item.sourceURL) == prepared.sourceIdentity else {
            throw RecoveryError.stalePreflight(prepared.item.sourceURL.path)
        }
        _ = try RecoveryFileSystem.existingSafeParent(of: finalDestination, below: root)

        let currentDestination = try RecoveryFileSystem.identity(of: prepared.destinationURL)
        if conflict?.reason != .duplicateRequestDestination {
            guard currentDestination == prepared.destinationIdentity else {
                throw RecoveryError.stalePreflight(prepared.destinationURL.path)
            }
        }
        if choice == .keepBoth, try RecoveryFileSystem.lstatURL(finalDestination) != nil {
            throw RecoveryError.stalePreflight(finalDestination.path)
        }
        if conflict == nil, currentDestination != nil {
            throw RecoveryError.stalePreflight(prepared.destinationURL.path)
        }
    }

    private nonisolated static func revalidatePinned(
        _ prepared: RecoveryPreparedItem,
        conflict: RecoveryConflict?,
        choice: RecoveryConflictChoice?,
        finalDestination: RecoveryFileSystem.PinnedLocation,
        originalDestination: RecoveryFileSystem.PinnedLocation,
        source: RecoveryFileSystem.PinnedLocation
    ) throws {
        guard try RecoveryFileSystem.identity(at: source) == prepared.sourceIdentity else {
            throw RecoveryError.stalePreflight(prepared.item.sourceURL.path)
        }

        let currentDestination = try RecoveryFileSystem.identity(at: originalDestination)
        if conflict?.reason != .duplicateRequestDestination {
            guard currentDestination == prepared.destinationIdentity else {
                throw RecoveryError.stalePreflight(prepared.destinationURL.path)
            }
        }
        if choice == .keepBoth, try RecoveryFileSystem.stat(at: finalDestination) != nil {
            throw RecoveryError.stalePreflight(finalDestination.displayURL.path)
        }
        if conflict == nil, currentDestination != nil {
            throw RecoveryError.stalePreflight(prepared.destinationURL.path)
        }
    }

    private nonisolated static func commit(
        stage: RecoveryFileSystem.PinnedLocation,
        destination: RecoveryFileSystem.PinnedLocation,
        expectedDestinationIdentity: RecoveryFileIdentity?,
        expectedDestinationKind: RecoveryFileKind?,
        replacing: Bool
    ) throws -> [String] {
        guard stage.parent.rawValue == destination.parent.rawValue else {
            throw RecoveryError.unsafePath(destination.displayURL.path)
        }

        if replacing {
            guard let expectedDestinationIdentity,
                  let currentInformation = try RecoveryFileSystem.stat(at: destination),
                  RecoveryFileSystem.identity(from: currentInformation) == expectedDestinationIdentity,
                  currentInformation.st_mode & S_IFMT == S_IFREG
                    || (expectedDestinationKind == .package && currentInformation.st_mode & S_IFMT == S_IFDIR) else {
                throw RecoveryError.stalePreflight(destination.displayURL.path)
            }

            let status = rename(
                from: stage.name,
                to: destination.name,
                in: destination.parent.rawValue,
                flags: UInt32(RENAME_SWAP)
            )
            guard status == 0 else { throw RecoveryFileSystem.posixError() }

            // `stage` now names the displaced live item. Compare after the
            // atomic exchange, closing the final lstat-to-rename race. A
            // mismatched item is immediately swapped back and never deleted.
            guard try RecoveryFileSystem.identity(at: stage) == expectedDestinationIdentity else {
                let rollback = rename(
                    from: stage.name,
                    to: destination.name,
                    in: destination.parent.rawValue,
                    flags: UInt32(RENAME_SWAP)
                )
                guard rollback == 0 else {
                    throw RecoveryCommitError.preservedForReconciliation(
                        "The destination changed during commit. Both items were preserved at \(destination.displayURL.path) and \(stage.displayURL.path)."
                    )
                }
                throw RecoveryError.stalePreflight(destination.displayURL.path)
            }

            do {
                try RecoveryFileSystem.removeIfPresent(at: stage)
                return []
            } catch {
                return ["The replaced item remains recoverable at \(stage.displayURL.path)."]
            }
        }

        let status = rename(
            from: stage.name,
            to: destination.name,
            in: destination.parent.rawValue,
            flags: UInt32(RENAME_EXCL)
        )
        guard status == 0 else {
            if errno == EEXIST {
                throw RecoveryError.stalePreflight(destination.displayURL.path)
            }
            throw RecoveryFileSystem.posixError()
        }
        return []
    }

    private nonisolated static func rename(
        from source: String,
        to destination: String,
        in parent: Int32,
        flags: UInt32
    ) -> Int32 {
        source.withCString { sourcePath in
            destination.withCString { destinationPath in
                renameatx_np(parent, sourcePath, parent, destinationPath, flags)
            }
        }
    }

    private nonisolated static func progress(
        preflight: RecoveryPreflight,
        item: RecoveryPreparedItem?,
        phase: RecoveryProgressPhase,
        completedItems: Int,
        completedBytes: Int64
    ) -> RecoveryProgress {
        RecoveryProgress(
            requestID: preflight.request.id,
            itemID: item?.id,
            relativePath: item?.item.relativePath,
            phase: phase,
            completedItems: completedItems,
            totalItems: preflight.items.count,
            completedBytes: completedBytes,
            totalBytes: preflight.metrics.byteCount
        )
    }

    private nonisolated static func cancelledResults(
        for items: ArraySlice<RecoveryPreparedItem>
    ) -> [RecoveryItemResult] {
        items.map {
            RecoveryItemResult(
                itemID: $0.item.id,
                relativePath: $0.item.relativePath,
                status: .cancelled
            )
        }
    }

    private nonisolated static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }
}

private struct PinnedRecoveryPaths: @unchecked Sendable {
    let source: RecoveryFileSystem.PinnedLocation
    let destination: RecoveryFileSystem.PinnedLocation
    let stage: RecoveryFileSystem.PinnedLocation
}

private enum RecoveryCommitError: Error, LocalizedError, Sendable {
    case preservedForReconciliation(String)

    var errorDescription: String? {
        switch self {
        case let .preservedForReconciliation(message): message
        }
    }
}

private final class LockedProgressValue: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Int64 = 0

    func set(_ value: Int64) {
        lock.lock()
        storage = max(storage, value)
        lock.unlock()
    }

    var value: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
