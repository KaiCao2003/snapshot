import Darwin
import Foundation

/// The callback context is retained by the synchronous copy operation. All
/// state is protected because libcopyfile may call it from implementation-
/// controlled threads.
private final class CopyfileContext: @unchecked Sendable {
    private let mutex = NSLock()
    private var _cancelled = false
    private var _lastBytes: Int64 = 0
    private var _warnings: [String] = []
    private let onProgress: @Sendable (Int64) -> Void

    init(onProgress: @escaping @Sendable (Int64) -> Void) {
        self.onProgress = onProgress
    }

    func progress(_ bytes: Int64) {
        mutex.lock()
        _lastBytes = max(_lastBytes, bytes)
        let value = _lastBytes
        mutex.unlock()
        onProgress(value)
    }

    func advance(by bytes: Int64) {
        mutex.lock()
        _lastBytes += max(0, bytes)
        let value = _lastBytes
        mutex.unlock()
        onProgress(value)
    }

    func cancel() {
        mutex.lock()
        _cancelled = true
        mutex.unlock()
    }

    var isCancelled: Bool {
        mutex.lock()
        defer { mutex.unlock() }
        return _cancelled
    }

    func addWarning(_ warning: String) {
        mutex.lock()
        _warnings.append(warning)
        mutex.unlock()
    }

    var warnings: [String] {
        mutex.lock()
        defer { mutex.unlock() }
        return _warnings
    }
}

private let recoveryCopyfileCallback: copyfile_callback_t = { what, stage, state, _, _, rawContext in
    guard let rawContext else { return Int32(COPYFILE_QUIT) }
    let context = Unmanaged<CopyfileContext>.fromOpaque(rawContext).takeUnretainedValue()
    if context.isCancelled {
        errno = ECANCELED
        return Int32(COPYFILE_QUIT)
    }
    if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS, let state {
        var copied: off_t = 0
        if copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied) == 0 {
            context.progress(Int64(copied))
        }
    }
    return Int32(COPYFILE_CONTINUE)
}

enum RecoveryCopyfile {
    /// Copies one complete item relative to already-pinned source and
    /// destination parent descriptors. No pathname lookup can escape those
    /// directories after validation, and source symlinks are recreated as
    /// link objects rather than followed.
    static func copy(
        from source: RecoveryFileSystem.PinnedLocation,
        to destination: RecoveryFileSystem.PinnedLocation,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) async throws -> [String] {
        try await performAttempt(
            from: source,
            to: destination,
            includeMetadata: true,
            onProgress: onProgress
        )
    }

    private static func performAttempt(
        from source: RecoveryFileSystem.PinnedLocation,
        to destination: RecoveryFileSystem.PinnedLocation,
        includeMetadata: Bool,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) async throws -> [String] {
        let context = CopyfileContext(onProgress: onProgress)
        do {
            return try await withTaskCancellationHandler {
                try await Task.detached(priority: .userInitiated) {
                    try performCopy(
                        from: source,
                        to: destination,
                        includeMetadata: includeMetadata,
                        context: context
                    )
                    return context.warnings
                }.value
            } onCancel: {
                context.cancel()
            }
        } catch let error as POSIXError
            where includeMetadata && Self.isUnsupportedMetadata(error.code) {
            // Some SMB and other destination filesystems reject timestamps or
            // extended attributes even though their data fork is writable.
            // Discard the uncommitted stage and retry data-only.
            try? RecoveryFileSystem.removeIfPresent(at: destination)
            var warnings = try await performAttempt(
                from: source,
                to: destination,
                includeMetadata: false,
                onProgress: onProgress
            )
            warnings.append("The destination does not support all source timestamps or extended attributes; file data was recovered without them.")
            return warnings
        }
    }

    private static func performCopy(
        from source: RecoveryFileSystem.PinnedLocation,
        to destination: RecoveryFileSystem.PinnedLocation,
        includeMetadata: Bool,
        context: CopyfileContext
    ) throws {
        try copyItem(
            sourceParent: source.parent.rawValue,
            sourceName: source.name,
            destinationParent: destination.parent.rawValue,
            destinationName: destination.name,
            includeMetadata: includeMetadata,
            context: context
        )
    }

    private static func copyItem(
        sourceParent: Int32,
        sourceName: String,
        destinationParent: Int32,
        destinationName: String,
        includeMetadata: Bool,
        context: CopyfileContext
    ) throws {
        try checkCancellation(context)
        guard let information = try RecoveryFileSystem.stat(at: sourceParent, name: sourceName) else {
            throw RecoveryError.sourceMissing(sourceName)
        }

        switch information.st_mode & S_IFMT {
        case S_IFREG:
            try copyRegularFile(
                sourceParent: sourceParent,
                sourceName: sourceName,
                destinationParent: destinationParent,
                destinationName: destinationName,
                includeMetadata: includeMetadata,
                context: context
            )
        case S_IFDIR:
            try copyDirectory(
                sourceParent: sourceParent,
                sourceName: sourceName,
                destinationParent: destinationParent,
                destinationName: destinationName,
                includeMetadata: includeMetadata,
                context: context
            )
        case S_IFLNK:
            try copySymbolicLink(
                sourceParent: sourceParent,
                sourceName: sourceName,
                destinationParent: destinationParent,
                destinationName: destinationName,
                includeMetadata: includeMetadata,
                context: context
            )
        default:
            throw RecoveryError.unsupportedSourceType(sourceName)
        }
    }

    private static func copyRegularFile(
        sourceParent: Int32,
        sourceName: String,
        destinationParent: Int32,
        destinationName: String,
        includeMetadata: Bool,
        context: CopyfileContext
    ) throws {
        let source = RecoveryFileSystem.openItem(
            at: sourceParent,
            name: sourceName,
            flags: O_RDONLY | O_NOFOLLOW | O_CLOEXEC
        )
        guard source >= 0 else { throw RecoveryFileSystem.posixError() }
        defer { Darwin.close(source) }

        let destination = RecoveryFileSystem.openItem(
            at: destinationParent,
            name: destinationName,
            flags: O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            mode: mode_t(0o600)
        )
        guard destination >= 0 else { throw RecoveryFileSystem.posixError() }
        defer { Darwin.close(destination) }

        var buffer = [UInt8](repeating: 0, count: 1_048_576)
        while true {
            try checkCancellation(context)
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(source, $0.baseAddress, $0.count)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw RecoveryFileSystem.posixError()
            }

            var written = 0
            while written < count {
                try checkCancellation(context)
                let result = buffer.withUnsafeBytes { bytes in
                    Darwin.write(
                        destination,
                        bytes.baseAddress!.advanced(by: written),
                        count - written
                    )
                }
                if result < 0 {
                    if errno == EINTR { continue }
                    throw RecoveryFileSystem.posixError()
                }
                written += result
            }
            context.advance(by: Int64(count))
        }

        if includeMetadata {
            try copyMetadata(from: source, to: destination, context: context)
        }
    }

    private static func copyDirectory(
        sourceParent: Int32,
        sourceName: String,
        destinationParent: Int32,
        destinationName: String,
        includeMetadata: Bool,
        context: CopyfileContext
    ) throws {
        try RecoveryFileSystem.createDirectory(
            at: destinationParent,
            name: destinationName,
            mode: mode_t(0o700)
        )

        let source = RecoveryFileSystem.openDirectory(at: sourceParent, name: sourceName)
        guard source >= 0 else { throw RecoveryFileSystem.posixError() }
        let sourceDescriptor = RecoveryFileSystem.DirectoryDescriptor(taking: source)
        let destination = RecoveryFileSystem.openDirectory(at: destinationParent, name: destinationName)
        guard destination >= 0 else { throw RecoveryFileSystem.posixError() }
        let destinationDescriptor = RecoveryFileSystem.DirectoryDescriptor(taking: destination)

        for childName in try RecoveryFileSystem.childNames(of: sourceDescriptor.rawValue) {
            try copyItem(
                sourceParent: sourceDescriptor.rawValue,
                sourceName: childName,
                destinationParent: destinationDescriptor.rawValue,
                destinationName: childName,
                includeMetadata: includeMetadata,
                context: context
            )
        }

        if includeMetadata {
            try copyMetadata(
                from: sourceDescriptor.rawValue,
                to: destinationDescriptor.rawValue,
                context: context
            )
        }
    }

    private static func copySymbolicLink(
        sourceParent: Int32,
        sourceName: String,
        destinationParent: Int32,
        destinationName: String,
        includeMetadata: Bool,
        context: CopyfileContext
    ) throws {
        let target = try RecoveryFileSystem.symbolicLinkTarget(at: sourceParent, name: sourceName)
        try RecoveryFileSystem.createSymbolicLink(target, at: destinationParent, name: destinationName)
        guard includeMetadata else { return }

        // On Darwin `O_SYMLINK` opens the link vnode itself. Combining it
        // with `O_NOFOLLOW` rejects that same leaf with ELOOP.
        let flags = O_RDONLY | O_SYMLINK | O_CLOEXEC
        let source = RecoveryFileSystem.openItem(at: sourceParent, name: sourceName, flags: flags)
        guard source >= 0 else { throw RecoveryFileSystem.posixError() }
        defer { Darwin.close(source) }
        let destination = RecoveryFileSystem.openItem(at: destinationParent, name: destinationName, flags: flags)
        guard destination >= 0 else { throw RecoveryFileSystem.posixError() }
        defer { Darwin.close(destination) }
        try copyMetadata(from: source, to: destination, context: context)
    }

    /// Uses libcopyfile for timestamps, mode and extended attributes, but not
    /// ACLs. Both vnodes were opened with `openat`, so metadata application is
    /// descriptor-relative and cannot follow a swapped pathname.
    private static func copyMetadata(
        from source: Int32,
        to destination: Int32,
        context: CopyfileContext
    ) throws {
        try checkCancellation(context)
        guard let state = copyfile_state_alloc() else {
            throw POSIXError(.ENOMEM)
        }
        defer { copyfile_state_free(state) }

        // Unlike scalar state values, STATUS_CB stores the function pointer
        // passed in `src` directly. Passing `&callback` gives libcopyfile the
        // address of a stack local; it later attempts to execute that stack
        // address when reporting progress and crashes with SIGBUS.
        let callbackPointer = unsafeBitCast(recoveryCopyfileCallback, to: UnsafeRawPointer.self)
        guard copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), callbackPointer) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let retained = Unmanaged.passRetained(context)
        defer { retained.release() }
        // STATUS_CTX likewise takes the opaque context pointer itself. Passing
        // `&contextPointer` would leave libcopyfile with a dangling address to
        // a stack local.
        guard copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), retained.toOpaque()) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        var forbidSymlinks: UInt32 = 1
        guard copyfile_state_set(
            state,
            UInt32(COPYFILE_STATE_FORBID_DST_EXISTING_SYMLINKS),
            &forbidSymlinks
        ) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        let flags = copyfile_flags_t(COPYFILE_STAT | COPYFILE_XATTR)
        let status = Int(Darwin.fcopyfile(source, destination, state, flags))
        guard status == 0 else {
            let code = errno
            if code == ECANCELED || context.isCancelled {
                throw CancellationError()
            }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    private static func checkCancellation(_ context: CopyfileContext) throws {
        if context.isCancelled || Task.isCancelled { throw CancellationError() }
    }

    private static func isUnsupportedMetadata(_ code: POSIXErrorCode) -> Bool {
        code == .ENOTSUP || code == .EPERM || code == .EACCES
    }
}
