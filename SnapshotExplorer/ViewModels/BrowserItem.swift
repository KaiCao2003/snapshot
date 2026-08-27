import Darwin
import Foundation

/// A value-only description of an item in the currently displayed directory.
/// Keeping this detached from `FileManager` makes it safe to pass back to the
/// main actor after directory metadata has been collected off the UI thread.
struct BrowserItem: Identifiable, Hashable, Sendable {
    enum ItemKind: String, Sendable {
        case folder
        case package
        case file
        case symbolicLink

        var displayName: String {
            switch self {
            case .folder: "Folder"
            case .package: "Application Package"
            case .file: "Document"
            case .symbolicLink: "Alias"
            }
        }
    }

    let id: URL
    let url: URL
    let relativePath: String
    let name: String
    let kind: ItemKind
    let contentTypeDescription: String
    let modifiedAt: Date
    let byteSize: Int64
    let isHidden: Bool

    var isDirectory: Bool { kind == .folder }
    var isPackage: Bool { kind == .package }
    var isSymbolicLink: Bool { kind == .symbolicLink }

    var kindDescription: String {
        contentTypeDescription.isEmpty ? kind.displayName : contentTypeDescription
    }

    var sizeDescription: String {
        guard !isDirectory else { return "--" }
        return ByteCountFormatter.string(fromByteCount: byteSize, countStyle: .file)
    }

    var iconSymbolName: String {
        switch kind {
        case .folder: "folder.fill"
        case .package: "shippingbox.fill"
        case .file: "doc.fill"
        case .symbolicLink: "doc.badge.arrow.up"
        }
    }
}

struct BrowserLocation: Hashable, Sendable {
    /// An empty path denotes the root of the selected share.
    let relativePath: String

    static let root = BrowserLocation(relativePath: "")

    var components: [String] {
        relativePath.split(separator: "/").map(String.init)
    }

    var displayName: String {
        components.last ?? "Share"
    }

    func appending(_ component: String) -> BrowserLocation {
        BrowserLocation(
            relativePath: components.appending(component).joined(separator: "/")
        )
    }

    func prefix(through index: Int) -> BrowserLocation {
        guard index >= 0 else { return .root }
        return BrowserLocation(
            relativePath: components.prefix(index + 1).joined(separator: "/")
        )
    }
}

private extension Array where Element == String {
    func appending(_ element: String) -> [String] {
        var copy = self
        copy.append(element)
        return copy
    }
}

actor BrowserFileService {
    enum BrowserError: LocalizedError {
        case pathEscapesShare
        case inaccessible(URL)

        var errorDescription: String? {
            switch self {
            case .pathEscapesShare:
                "The requested folder is outside the mounted share."
            case .inaccessible(let url):
                "The folder \(url.lastPathComponent) can’t be read."
            }
        }
    }

    private let resourceKeys: Set<URLResourceKey> = [
        .contentModificationDateKey,
        .contentTypeKey,
        .fileSizeKey,
        .isDirectoryKey,
        .isHiddenKey,
        .isPackageKey,
        .isSymbolicLinkKey,
        .localizedTypeDescriptionKey,
        .totalFileAllocatedSizeKey,
    ]

    func contents(
        of location: BrowserLocation,
        beneath rootURL: URL,
        includesHiddenFiles: Bool
    ) throws -> [BrowserItem] {
        guard let folderURL = try existingSafeDirectoryURL(for: location, beneath: rootURL) else {
            throw BrowserError.inaccessible(try containedURL(for: location, beneath: rootURL))
        }
        let options: FileManager.DirectoryEnumerationOptions = includesHiddenFiles ? [] : [.skipsHiddenFiles]

        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(
                at: folderURL,
                includingPropertiesForKeys: Array(resourceKeys),
                options: options
            )
        } catch {
            throw BrowserError.inaccessible(folderURL)
        }

        return urls.map { BrowserItem.fileSystemItem(at: $0, in: location, resourceKeys: resourceKeys) }
    }

    /// Creates a demand-driven cursor. Each `next()` reads at most `pageSize`
    /// direct children, so a folder with thousands of SMB entries never has
    /// to finish enumerating before its first rows become usable.
    func pageCursor(
        of location: BrowserLocation,
        beneath rootURL: URL,
        includesHiddenFiles: Bool,
        pageSize: Int = 64
    ) throws -> BrowserDirectoryPageCursor {
        guard let folderURL = try existingSafeDirectoryURL(for: location, beneath: rootURL) else {
            throw BrowserError.inaccessible(try containedURL(for: location, beneath: rootURL))
        }
        return BrowserDirectoryPageCursor(
            folderURL: folderURL,
            location: location,
            includesHiddenFiles: includesHiddenFiles,
            resourceKeys: resourceKeys,
            pageSize: max(16, pageSize)
        )
    }

    /// Finds the requested location or its nearest existing ancestor. This is
    /// used when a folder was created after the selected snapshot.
    func nearestExistingLocation(
        to requested: BrowserLocation,
        beneath rootURL: URL
    ) throws -> (location: BrowserLocation, exactMatch: Bool) {
        var components = requested.components
        while true {
            let candidate = BrowserLocation(relativePath: components.joined(separator: "/"))
            if try existingSafeDirectoryURL(for: candidate, beneath: rootURL) != nil {
                return (candidate, components.count == requested.components.count)
            }
            guard !components.isEmpty else {
                throw BrowserError.inaccessible(rootURL)
            }
            components.removeLast()
        }
    }

    private func containedURL(for location: BrowserLocation, beneath rootURL: URL) throws -> URL {
        guard location.components.allSatisfy({ $0 != "." && $0 != ".." && !$0.contains("/") }) else {
            throw BrowserError.pathEscapesShare
        }

        let root = rootURL.standardizedFileURL
        let candidate = location.components.reduce(root) { partial, component in
            partial.appendingPathComponent(component, isDirectory: true)
        }.standardizedFileURL
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard candidate == root || candidate.path.hasPrefix(rootPath) else {
            throw BrowserError.pathEscapesShare
        }
        return candidate
    }

    /// Resolves a browser location without following symbolic links in any
    /// ancestor component. A missing, non-directory, or symlink component is
    /// reported as absent so time travel can fall back to the nearest safe
    /// parent instead of escaping the selected snapshot mount.
    private func existingSafeDirectoryURL(
        for location: BrowserLocation,
        beneath rootURL: URL
    ) throws -> URL? {
        let root = rootURL.standardizedFileURL
        guard let rootStatus = try Self.lstatURL(root),
              rootStatus.st_mode & S_IFMT == S_IFDIR else {
            throw BrowserError.inaccessible(root)
        }

        var current = root
        for component in location.components {
            current.appendPathComponent(component, isDirectory: true)
            guard let status = try Self.lstatURL(current),
                  status.st_mode & S_IFMT == S_IFDIR else {
                return nil
            }
        }

        let candidate = try containedURL(for: location, beneath: root)
        guard candidate == current.standardizedFileURL else {
            throw BrowserError.pathEscapesShare
        }
        return candidate
    }

    private nonisolated static func lstatURL(_ url: URL) throws -> stat? {
        var information = stat()
        let result = url.withUnsafeFileSystemRepresentation { path in
            guard let path else {
                errno = EINVAL
                return -1
            }
            return Int(lstat(path, &information))
        }
        if result == 0 { return information }
        if errno == ENOENT || errno == ENOTDIR { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

actor BrowserDirectoryPageCursor {
    private let folderURL: URL
    private let location: BrowserLocation
    private let includesHiddenFiles: Bool
    private let resourceKeys: Set<URLResourceKey>
    private let pageSize: Int
    private var enumerator: FileManager.DirectoryEnumerator?
    private var reachedEnd = false

    init(
        folderURL: URL,
        location: BrowserLocation,
        includesHiddenFiles: Bool,
        resourceKeys: Set<URLResourceKey>,
        pageSize: Int
    ) {
        self.folderURL = folderURL
        self.location = location
        self.includesHiddenFiles = includesHiddenFiles
        self.resourceKeys = resourceKeys
        self.pageSize = pageSize
    }

    func next() throws -> [BrowserItem]? {
        try Task.checkCancellation()
        guard !reachedEnd else { return nil }

        if enumerator == nil {
            var options: FileManager.DirectoryEnumerationOptions = [.skipsSubdirectoryDescendants]
            if !includesHiddenFiles { options.insert(.skipsHiddenFiles) }
            guard let created = FileManager.default.enumerator(
                at: folderURL,
                includingPropertiesForKeys: Array(resourceKeys),
                options: options
            ) else {
                throw BrowserFileService.BrowserError.inaccessible(folderURL)
            }
            enumerator = created
        }

        var page: [BrowserItem] = []
        page.reserveCapacity(pageSize)
        while page.count < pageSize {
            try Task.checkCancellation()
            guard let object = enumerator?.nextObject() else {
                reachedEnd = true
                enumerator = nil
                break
            }
            guard let url = object as? URL else { continue }
            page.append(BrowserItem.fileSystemItem(at: url, in: location, resourceKeys: resourceKeys))
        }
        return page.isEmpty ? nil : page
    }
}

private extension BrowserItem {
    static func fileSystemItem(
        at url: URL,
        in location: BrowserLocation,
        resourceKeys: Set<URLResourceKey>
    ) -> BrowserItem {
        let values = try? url.resourceValues(forKeys: resourceKeys)
        var status = stat()
        let statusResult = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return -1 }
            return Int(lstat(path, &status))
        }
        let mode = statusResult == 0 ? status.st_mode : 0
        let fileType = mode & S_IFMT
        let isDirectory = fileType == S_IFDIR || values?.isDirectory == true
        let isPackage = values?.isPackage == true
        let isSymbolicLink = fileType == S_IFLNK || values?.isSymbolicLink == true
        let kind: ItemKind
        if isSymbolicLink {
            kind = .symbolicLink
        } else if isPackage {
            kind = .package
        } else if isDirectory {
            kind = .folder
        } else {
            kind = .file
        }

        return BrowserItem(
            id: url,
            url: url,
            relativePath: location.appending(url.lastPathComponent).relativePath,
            name: url.lastPathComponent,
            kind: kind,
            contentTypeDescription: values?.localizedTypeDescription ?? "",
            modifiedAt: values?.contentModificationDate ?? .distantPast,
            byteSize: Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0),
            isHidden: values?.isHidden == true || url.lastPathComponent.hasPrefix(".")
        )
    }
}
