import CryptoKit
import Foundation

/// A validated mount-from name reported by macOS for an SMB volume.
///
/// The original value is retained because `mount_smbfs` needs the complete
/// share-relative path (not just the server and share name) when the Finder
/// mount points at a OneFS subdirectory.
public struct SMBMountSource: Hashable, Codable, Sendable, Identifiable, CustomStringConvertible {
    public let rawValue: String
    /// The validated connection source truncated to the actual SMB share.
    ///
    /// OneFS enumerates shadow copies at share scope even when Finder mounted a
    /// deeper folder. Snapshot mounts therefore have to start at the share root
    /// and are scoped back to `subpathComponents` before anything is exposed to
    /// the browser.
    public let shareRootRawValue: String
    public let user: String?
    public let server: String
    public let shareName: String
    public let subpathComponents: [String]
    public let fingerprint: String

    public var id: String { fingerprint }
    public var description: String { "SMB source (\(fingerprint.prefix(12)))" }

    private enum CodingKeys: String, CodingKey { case rawValue }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(validating: container.decode(String.self, forKey: .rawValue))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(rawValue, forKey: .rawValue)
    }

    public init(validating rawValue: String) throws {
        guard !rawValue.isEmpty, rawValue.utf8.count <= 4_096 else {
            throw SMBMountSourceError.invalidLength
        }
        guard !rawValue.unicodeScalars.contains(where: { $0.value == 0 || CharacterSet.controlCharacters.contains($0) }) else {
            throw SMBMountSourceError.controlCharacter
        }
        guard rawValue.hasPrefix("//") else {
            throw SMBMountSourceError.invalidPrefix
        }

        let remainder = rawValue.dropFirst(2)
        guard let firstSlash = remainder.firstIndex(of: "/") else {
            throw SMBMountSourceError.missingShare
        }

        let authority = String(remainder[..<firstSlash])
        let path = String(remainder[remainder.index(after: firstSlash)...])
        guard !authority.isEmpty else { throw SMBMountSourceError.missingServer }

        let authorityParts: (user: String?, host: String)
        if let at = authority.lastIndex(of: "@") {
            var encodedUser = String(authority[..<at])
            let encodedHost = String(authority[authority.index(after: at)...])
            guard !encodedUser.isEmpty, !encodedHost.isEmpty else {
                throw SMBMountSourceError.invalidAuthority
            }
            // A password-bearing mount-from string must never be accepted or
            // persisted. Finder/macOS mount records normally contain only the
            // user name before `@`.
            if encodedUser.hasSuffix(":"), !encodedUser.dropLast().contains(":") {
                // macOS can report guest/passwordless mounts as `//guest:@…`.
                // A single trailing separator represents an empty password and
                // is safe to retain. Any non-empty password remains forbidden.
                encodedUser.removeLast()
            } else if encodedUser.contains(":") {
                throw SMBMountSourceError.passwordNotAllowed
            }
            guard !encodedUser.isEmpty else { throw SMBMountSourceError.invalidAuthority }
            authorityParts = (try Self.decodeComponent(encodedUser, kind: .user), encodedHost)
        } else {
            authorityParts = (nil, authority)
        }

        let host: String
        if authorityParts.host.hasPrefix("[") {
            guard authorityParts.host.hasSuffix("]"), authorityParts.host.count > 2 else {
                throw SMBMountSourceError.invalidAuthority
            }
            host = String(authorityParts.host.dropFirst().dropLast())
        } else {
            // Colons are accepted only in bracketed IPv6 literals. This also
            // rejects accidentally supplied `user:password` authorities.
            guard !authorityParts.host.contains(":"), !authorityParts.host.contains("@") else {
                throw SMBMountSourceError.invalidAuthority
            }
            host = try Self.decodeComponent(authorityParts.host, kind: .server)
        }
        guard !host.isEmpty,
              !host.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }) else {
            throw SMBMountSourceError.missingServer
        }

        let encodedComponents = path.split(separator: "/", omittingEmptySubsequences: false)
        guard let encodedShare = encodedComponents.first, !encodedShare.isEmpty else {
            throw SMBMountSourceError.missingShare
        }
        guard !encodedComponents.contains(where: { $0.isEmpty }) else {
            throw SMBMountSourceError.emptyPathComponent
        }
        let decodedComponents = try encodedComponents.map {
            try Self.decodeComponent(String($0), kind: .path)
        }
        guard !decodedComponents.contains(where: { $0 == "." || $0 == ".." }) else {
            throw SMBMountSourceError.pathTraversal
        }

        self.rawValue = rawValue
        self.shareRootRawValue = "//\(authority)/\(encodedShare)"
        self.user = authorityParts.user
        self.server = host
        self.shareName = decodedComponents[0]
        self.subpathComponents = Array(decodedComponents.dropFirst())
        self.fingerprint = SHA256.hash(data: Data(rawValue.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private enum ComponentKind {
        case user
        case server
        case path
    }

    private static func decodeComponent(_ value: String, kind: ComponentKind) throws -> String {
        guard Self.hasValidPercentEscapes(value), let decoded = value.removingPercentEncoding, !decoded.isEmpty else {
            throw SMBMountSourceError.invalidPercentEncoding
        }
        guard !decoded.unicodeScalars.contains(where: {
            $0.value == 0 || CharacterSet.controlCharacters.contains($0)
        }) else {
            throw SMBMountSourceError.controlCharacter
        }
        switch kind {
        case .user:
            guard !decoded.contains(":"), !decoded.contains("@"),
                  !decoded.contains("/"), !decoded.contains("\\") else {
                throw SMBMountSourceError.invalidAuthority
            }
        case .server:
            guard !decoded.contains(":"), !decoded.contains("@"),
                  !decoded.contains("/"), !decoded.contains("\\") else {
                throw SMBMountSourceError.invalidAuthority
            }
        case .path:
            guard !decoded.contains("/"), !decoded.contains("\\") else {
                throw SMBMountSourceError.invalidPathComponent
            }
        }
        return decoded
    }

    private static func hasValidPercentEscapes(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        var index = 0
        while index < bytes.count {
            if bytes[index] == 0x25 { // "%"
                guard index + 2 < bytes.count,
                      Self.isHex(bytes[index + 1]),
                      Self.isHex(bytes[index + 2]) else { return false }
                index += 3
            } else {
                index += 1
            }
        }
        return true
    }

    private static func isHex(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) ||
            (0x41...0x46).contains(byte) ||
            (0x61...0x66).contains(byte)
    }
}

public enum SMBMountSourceError: Error, Equatable, LocalizedError, Sendable {
    case invalidLength
    case controlCharacter
    case invalidPrefix
    case missingServer
    case missingShare
    case invalidAuthority
    case passwordNotAllowed
    case invalidPercentEncoding
    case emptyPathComponent
    case invalidPathComponent
    case pathTraversal

    public var errorDescription: String? {
        switch self {
        case .invalidLength: "The SMB mount source has an invalid length."
        case .controlCharacter: "The SMB mount source contains a control character."
        case .invalidPrefix: "The mount source is not an SMB share."
        case .missingServer: "The SMB mount source has no server."
        case .missingShare: "The SMB mount source has no share name."
        case .invalidAuthority: "The SMB server or user information is malformed."
        case .passwordNotAllowed: "Passwords are not accepted in SMB mount sources."
        case .invalidPercentEncoding: "The SMB mount source has invalid percent encoding."
        case .emptyPathComponent: "The SMB mount source has an empty path component."
        case .invalidPathComponent: "The SMB mount source has an invalid path component."
        case .pathTraversal: "The SMB mount source contains a traversal component."
        }
    }
}
