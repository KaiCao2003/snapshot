import Darwin
import Foundation

/// Low-level, descriptor-based filesystem helpers for recovery.
///
/// Every path component below a trusted root is checked with `lstat` so an
/// existing symbolic link cannot redirect recovery outside that root.
enum RecoveryFileSystem {
    static var fileManager: FileManager { .default }

    /// Owns a directory descriptor so all descendant operations can remain
    /// relative to the vnode that was actually reviewed. A pathname rename or
    /// symlink swap cannot redirect an `openat`/`renameatx_np` operation that
    /// uses this descriptor.
    final class DirectoryDescriptor: @unchecked Sendable {
        let rawValue: Int32

        init(taking rawValue: Int32) {
            self.rawValue = rawValue
        }

        deinit {
            Darwin.close(rawValue)
        }

        func duplicate() throws -> DirectoryDescriptor {
            let descriptor = Darwin.dup(rawValue)
            guard descriptor >= 0 else { throw posixError() }
            return DirectoryDescriptor(taking: descriptor)
        }
    }

    struct PinnedLocation: @unchecked Sendable {
        let rootURL: URL
        let displayURL: URL
        let root: DirectoryDescriptor
        let parent: DirectoryDescriptor
        let rootIdentity: RecoveryFileIdentity
        let parentIdentity: RecoveryFileIdentity
        let name: String

        func replacingName(_ name: String) -> PinnedLocation {
            PinnedLocation(
                rootURL: rootURL,
                displayURL: displayURL.deletingLastPathComponent().appendingPathComponent(name),
                root: root,
                parent: parent,
                rootIdentity: rootIdentity,
                parentIdentity: parentIdentity,
                name: name
            )
        }
    }

    struct TreeMetrics: Hashable, Sendable {
        var itemCount = 0
        var byteCount: Int64 = 0

        var publicValue: RecoveryMetrics {
            RecoveryMetrics(itemCount: itemCount, byteCount: byteCount)
        }
    }

    static func pathComponents(validating relativePath: String) throws -> [String] {
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              relativePath.utf8.count <= 16_384,
              !relativePath.unicodeScalars.contains(where: {
                  $0.value == 0 || CharacterSet.controlCharacters.contains($0)
              }) else {
            throw RecoveryError.invalidRelativePath(relativePath)
        }

        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty,
              !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw RecoveryError.invalidRelativePath(relativePath)
        }
        return components
    }

    static func append(_ components: [String], to root: URL) -> URL {
        components.reduce(root.standardizedFileURL) { partial, component in
            partial.appendingPathComponent(component, isDirectory: false)
        }
    }

    /// Ensures no intermediate source component is a symbolic link. The leaf
    /// may itself be a symlink because recovery preserves link objects without
    /// following them.
    static func validateSourcePath(components: [String], below root: URL) throws {
        let root = root.standardizedFileURL
        guard let rootInfo = try lstatURL(root), rootInfo.st_mode & S_IFMT == S_IFDIR else {
            throw RecoveryError.sourceMissing(root.path)
        }

        var current = root
        for component in components.dropLast() {
            current.appendPathComponent(component, isDirectory: true)
            guard let info = try lstatURL(current), info.st_mode & S_IFMT == S_IFDIR else {
                throw RecoveryError.unsafePath(current.path)
            }
        }
    }

    static func lstatURL(_ url: URL) throws -> stat? {
        try withFileSystemRepresentation(of: url) { path in
            var info = Darwin.stat()
            if Darwin.lstat(path, &info) == 0 { return info }
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func identity(of url: URL) throws -> RecoveryFileIdentity? {
        guard let info = try lstatURL(url) else { return nil }
        return identity(from: info)
    }

    static func identity(from info: stat) -> RecoveryFileIdentity {
        RecoveryFileIdentity(
            device: UInt64(bitPattern: Int64(info.st_dev)),
            inode: info.st_ino,
            mode: info.st_mode,
            size: info.st_size,
            modificationSeconds: Int64(info.st_mtimespec.tv_sec),
            modificationNanoseconds: Int64(info.st_mtimespec.tv_nsec)
        )
    }

    /// Opens the destination's root and every parent component without
    /// following symbolic links. Missing parents are created only when the
    /// caller has already obtained explicit recovery confirmation.
    static func pin(
        _ itemURL: URL,
        below rootURL: URL,
        createMissingParents: Bool
    ) throws -> PinnedLocation {
        let rootURL = rootURL.standardizedFileURL
        let itemURL = itemURL.standardizedFileURL
        let rootComponents = rootURL.pathComponents
        let parentComponents = itemURL.deletingLastPathComponent().pathComponents
        guard itemURL.isFileURL,
              itemURL.path.hasPrefix("/"),
              parentComponents.starts(with: rootComponents),
              !itemURL.lastPathComponent.isEmpty else {
            throw RecoveryError.unsafePath(itemURL.path)
        }

        let rootDescriptor = try openDirectory(path: rootURL.path, diagnosticPath: rootURL.path)
        let rootIdentity = try identity(of: rootDescriptor)
        var current = try rootDescriptor.duplicate()
        var diagnostic = rootURL

        for component in parentComponents.dropFirst(rootComponents.count) {
            try Task.checkCancellation()
            diagnostic.appendPathComponent(component, isDirectory: true)
            var descriptor = openDirectory(at: current.rawValue, name: component)
            if descriptor < 0, errno == ENOENT, createMissingParents {
                let created = component.withCString {
                    Darwin.mkdirat(current.rawValue, $0, mode_t(0o777))
                }
                if created != 0, errno != EEXIST { throw posixError() }
                descriptor = openDirectory(at: current.rawValue, name: component)
            }
            guard descriptor >= 0 else {
                if errno == ELOOP || errno == ENOTDIR || errno == ENOENT {
                    throw RecoveryError.unsafePath(diagnostic.path)
                }
                throw posixError()
            }
            current = DirectoryDescriptor(taking: descriptor)
        }

        return PinnedLocation(
            rootURL: rootURL,
            displayURL: itemURL,
            root: rootDescriptor,
            parent: current,
            rootIdentity: rootIdentity,
            parentIdentity: try identity(of: current),
            name: itemURL.lastPathComponent
        )
    }

    /// Reopens the visible pathname and proves it still reaches the same root
    /// and parent vnodes held by `location`.
    static func verifyStillNamed(_ location: PinnedLocation) throws {
        let reopened = try pin(
            location.displayURL,
            below: location.rootURL,
            createMissingParents: false
        )
        // Creating and removing the private stage legitimately changes a
        // directory's size and timestamps. For directory name stability we
        // care about vnode identity, not mutable metadata.
        guard sameNode(reopened.rootIdentity, location.rootIdentity),
              sameNode(reopened.parentIdentity, location.parentIdentity) else {
            throw RecoveryError.stalePreflight(location.displayURL.path)
        }
    }

    private static func sameNode(
        _ first: RecoveryFileIdentity,
        _ second: RecoveryFileIdentity
    ) -> Bool {
        first.device == second.device
            && first.inode == second.inode
            && first.mode & mode_t(S_IFMT) == second.mode & mode_t(S_IFMT)
    }

    static func stat(at location: PinnedLocation) throws -> stat? {
        try stat(at: location.parent.rawValue, name: location.name)
    }

    static func identity(at location: PinnedLocation) throws -> RecoveryFileIdentity? {
        try stat(at: location).map(identity(from:))
    }

    static func metrics(at location: PinnedLocation) throws -> TreeMetrics {
        var result = TreeMetrics()
        try walk(at: location.parent.rawValue, name: location.name) { info in
            result.itemCount += 1
            if info.st_mode & S_IFMT == S_IFREG {
                result.byteCount += max(0, info.st_size)
            }
        }
        return result
    }

    static func verifyTree(at location: PinnedLocation, expected: RecoveryMetrics) throws {
        let actual = try metrics(at: location).publicValue
        guard actual == expected else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [
                NSFilePathErrorKey: location.displayURL.path,
                NSLocalizedDescriptionKey: "The staged copy did not match the selected source."
            ])
        }
    }

    static func removeIfPresent(at location: PinnedLocation) throws {
        try remove(at: location.parent.rawValue, name: location.name)
    }

    static func isDirectoryWritable(_ descriptor: DirectoryDescriptor) -> Bool {
        Darwin.faccessat(descriptor.rawValue, ".", W_OK, 0) == 0
    }

    static func childNames(of descriptor: Int32) throws -> [String] {
        let duplicate = Darwin.dup(descriptor)
        guard duplicate >= 0 else { throw posixError() }
        guard let directory = Darwin.fdopendir(duplicate) else {
            Darwin.close(duplicate)
            throw posixError()
        }
        defer { Darwin.closedir(directory) }

        var names: [String] = []
        while let entry = Darwin.readdir(directory) {
            var tuple = entry.pointee.d_name
            let capacity = MemoryLayout.size(ofValue: tuple)
            let name = withUnsafePointer(to: &tuple) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: capacity) {
                    String(cString: $0)
                }
            }
            if name != ".", name != ".." { names.append(name) }
        }
        return names.sorted()
    }

    static func openDirectory(at parent: Int32, name: String) -> Int32 {
        name.withCString {
            Darwin.openat(parent, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
    }

    static func openItem(at parent: Int32, name: String, flags: Int32, mode: mode_t = 0) -> Int32 {
        name.withCString { Darwin.openat(parent, $0, flags, mode) }
    }

    static func stat(at parent: Int32, name: String) throws -> stat? {
        var information = Darwin.stat()
        let result = name.withCString {
            Darwin.fstatat(parent, $0, &information, AT_SYMLINK_NOFOLLOW)
        }
        if result == 0 { return information }
        if errno == ENOENT || errno == ENOTDIR { return nil }
        throw posixError()
    }

    static func createDirectory(at parent: Int32, name: String, mode: mode_t = 0o700) throws {
        let result = name.withCString { Darwin.mkdirat(parent, $0, mode) }
        guard result == 0 else { throw posixError() }
    }

    static func createSymbolicLink(_ target: String, at parent: Int32, name: String) throws {
        let result = target.withCString { targetPath in
            name.withCString { namePath in
                Darwin.symlinkat(targetPath, parent, namePath)
            }
        }
        guard result == 0 else { throw posixError() }
    }

    static func symbolicLinkTarget(at parent: Int32, name: String) throws -> String {
        var capacity = 1_024
        while capacity <= 1_048_576 {
            var buffer = [CChar](repeating: 0, count: capacity)
            let count = name.withCString {
                Darwin.readlinkat(parent, $0, &buffer, buffer.count)
            }
            guard count >= 0 else { throw posixError() }
            if count < buffer.count {
                return String(decoding: buffer.prefix(count).map(UInt8.init(bitPattern:)), as: UTF8.self)
            }
            capacity *= 2
        }
        throw POSIXError(.ENAMETOOLONG)
    }

    static func remove(at parent: Int32, name: String) throws {
        guard let information = try stat(at: parent, name: name) else { return }
        if information.st_mode & S_IFMT == S_IFDIR {
            let child = openDirectory(at: parent, name: name)
            guard child >= 0 else { throw posixError() }
            let childDescriptor = DirectoryDescriptor(taking: child)
            for childName in try childNames(of: childDescriptor.rawValue) {
                try Task.checkCancellation()
                try remove(at: childDescriptor.rawValue, name: childName)
            }
            let result = name.withCString { Darwin.unlinkat(parent, $0, AT_REMOVEDIR) }
            guard result == 0 else { throw posixError() }
        } else {
            let result = name.withCString { Darwin.unlinkat(parent, $0, 0) }
            guard result == 0 else { throw posixError() }
        }
    }

    static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func openDirectory(path: String, diagnosticPath: String) throws -> DirectoryDescriptor {
        let descriptor = path.withCString {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else {
            if errno == ELOOP || errno == ENOTDIR {
                throw RecoveryError.unsafePath(diagnosticPath)
            }
            throw posixError()
        }
        return DirectoryDescriptor(taking: descriptor)
    }

    private static func identity(of descriptor: DirectoryDescriptor) throws -> RecoveryFileIdentity {
        var information = Darwin.stat()
        guard Darwin.fstat(descriptor.rawValue, &information) == 0 else { throw posixError() }
        return identity(from: information)
    }

    private static func walk(
        at parent: Int32,
        name: String,
        visit: (stat) throws -> Void
    ) throws {
        try Task.checkCancellation()
        guard let information = try stat(at: parent, name: name) else {
            throw RecoveryError.sourceMissing(name)
        }
        try visit(information)
        guard information.st_mode & S_IFMT == S_IFDIR else { return }

        let child = openDirectory(at: parent, name: name)
        guard child >= 0 else { throw posixError() }
        let childDescriptor = DirectoryDescriptor(taking: child)
        for childName in try childNames(of: childDescriptor.rawValue) {
            try walk(at: childDescriptor.rawValue, name: childName, visit: visit)
        }
    }

    static func kind(of url: URL, stat info: stat? = nil) throws -> RecoveryFileKind? {
        guard let info = try info ?? lstatURL(url) else { return nil }
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            let values = try? url.resourceValues(forKeys: [.isPackageKey])
            return values?.isPackage == true ? .package : .regularFile
        case S_IFDIR:
            let values = try? url.resourceValues(forKeys: [.isPackageKey])
            return values?.isPackage == true ? .package : .directory
        case S_IFLNK:
            return .symbolicLink
        default:
            return .other
        }
    }

    static func metrics(of root: URL) throws -> TreeMetrics {
        var result = TreeMetrics()
        try walkTree(at: root) { _, info in
            result.itemCount += 1
            if info.st_mode & S_IFMT == S_IFREG {
                result.byteCount += max(0, info.st_size)
            }
        }
        return result
    }

    static func verifyTree(at root: URL, expected: RecoveryMetrics) throws {
        let actual = try metrics(of: root).publicValue
        guard actual == expected else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [
                NSFilePathErrorKey: root.path,
                NSLocalizedDescriptionKey: "The staged copy did not match the selected source."
            ])
        }
    }

    static func walkTree(
        at root: URL,
        visit: (URL, stat) throws -> Void
    ) throws {
        try Task.checkCancellation()
        guard let rootInfo = try lstatURL(root) else {
            throw RecoveryError.sourceMissing(root.path)
        }
        try visit(root, rootInfo)
        guard rootInfo.st_mode & S_IFMT == S_IFDIR else { return }

        let keys: [URLResourceKey] = [.isSymbolicLinkKey]
        let children = try fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: keys,
            options: []
        ).sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        for child in children {
            try Task.checkCancellation()
            guard let childInfo = try lstatURL(child) else {
                throw RecoveryError.sourceMissing(child.path)
            }
            try visit(child, childInfo)
            if childInfo.st_mode & S_IFMT == S_IFDIR {
                try walkChildren(at: child, visit: visit)
            }
        }
    }

    private static func walkChildren(
        at directory: URL,
        visit: (URL, stat) throws -> Void
    ) throws {
        let children = try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: []
        ).sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        for child in children {
            try Task.checkCancellation()
            guard let childInfo = try lstatURL(child) else {
                throw RecoveryError.sourceMissing(child.path)
            }
            try visit(child, childInfo)
            if childInfo.st_mode & S_IFMT == S_IFDIR {
                try walkChildren(at: child, visit: visit)
            }
        }
    }

    /// Validates every existing component below `root` and optionally creates
    /// missing directories. Existing symlinks and non-directories are refused.
    static func ensureSafeDirectory(
        root: URL,
        components: ArraySlice<String>,
        createMissing: Bool
    ) throws -> URL {
        let root = root.standardizedFileURL
        guard let rootInfo = try lstatURL(root), rootInfo.st_mode & S_IFMT == S_IFDIR else {
            throw RecoveryError.destinationNotDirectory(root.path)
        }

        var current = root
        for component in components {
            current.appendPathComponent(component, isDirectory: true)
            if let info = try lstatURL(current) {
                guard info.st_mode & S_IFMT == S_IFDIR else {
                    throw RecoveryError.unsafePath(current.path)
                }
            } else if createMissing {
                try fileManager.createDirectory(at: current, withIntermediateDirectories: false)
                guard let info = try lstatURL(current), info.st_mode & S_IFMT == S_IFDIR else {
                    throw RecoveryError.unsafePath(current.path)
                }
            } else {
                break
            }
        }
        return current
    }

    static func existingSafeParent(of destination: URL, below root: URL) throws -> URL {
        let rootComponents = root.standardizedFileURL.pathComponents
        let parentComponents = destination.deletingLastPathComponent().standardizedFileURL.pathComponents
        guard parentComponents.starts(with: rootComponents) else {
            throw RecoveryError.unsafePath(destination.path)
        }
        let relative = parentComponents.dropFirst(rootComponents.count)
        return try ensureSafeDirectory(root: root, components: relative[...], createMissing: false)
    }

    static func createSafeParent(of destination: URL, below root: URL) throws {
        let rootComponents = root.standardizedFileURL.pathComponents
        let parentComponents = destination.deletingLastPathComponent().standardizedFileURL.pathComponents
        guard parentComponents.starts(with: rootComponents) else {
            throw RecoveryError.unsafePath(destination.path)
        }
        let relative = parentComponents.dropFirst(rootComponents.count)
        _ = try ensureSafeDirectory(root: root, components: relative[...], createMissing: true)
    }

    static func isWritableDirectory(_ url: URL) -> Bool {
        let info: stat?
        do {
            info = try lstatURL(url)
        } catch {
            return false
        }
        guard let info, info.st_mode & S_IFMT == S_IFDIR else { return false }
        return fileManager.isWritableFile(atPath: url.path)
    }

    static func keepBothURL(for destination: URL, occupied: inout Set<String>) throws -> URL {
        let parent = destination.deletingLastPathComponent()
        let name = destination.deletingPathExtension().lastPathComponent
        let ext = destination.pathExtension

        for index in 1...10_000 {
            let suffix = index == 1 ? " copy" : " copy \(index)"
            let fileName = ext.isEmpty ? "\(name)\(suffix)" : "\(name)\(suffix).\(ext)"
            let candidate = parent.appendingPathComponent(fileName)
            let key = candidate.standardizedFileURL.path
            if !occupied.contains(key), try lstatURL(candidate) == nil {
                occupied.insert(key)
                return candidate
            }
        }
        throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: destination.path])
    }

    static func removeIfPresent(_ url: URL) throws {
        if try lstatURL(url) != nil {
            try fileManager.removeItem(at: url)
        }
    }

    private static func withFileSystemRepresentation<T>(
        of url: URL,
        _ body: (UnsafePointer<CChar>) throws -> T
    ) throws -> T {
        var caught: Error?
        var result: T?
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else {
                caught = CocoaError(.fileReadInvalidFileName, userInfo: [NSFilePathErrorKey: url.path])
                return
            }
            do { result = try body(path) } catch { caught = error }
        }
        if let caught { throw caught }
        guard let result else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        return result
    }
}

private extension Collection where Element: Equatable {
    func starts(with prefix: some Collection<Element>) -> Bool {
        guard prefix.count <= count else { return false }
        return zip(self, prefix).allSatisfy(==)
    }
}
