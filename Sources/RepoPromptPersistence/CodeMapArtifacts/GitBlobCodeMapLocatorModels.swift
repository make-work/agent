import CryptoKit
import Foundation
import RepoPromptVCS

package enum GitBlobCodeMapLocatorModelError: Error, Equatable {
    case invalidNamespaceSalt
    case invalidCommonDirectory
    case invalidNamespace
}

/// A path-free, installation-scoped repository identifier.
///
/// Callers must supply a stable, private 32-byte installation salt. Hashing the resolved
/// shared Git common directory means a primary checkout and its linked worktrees reuse the
/// same namespace without persisting the common-directory path.
package struct GitBlobRepositoryNamespace: Hashable {
    package static let saltByteCount = 32
    package static let encodedByteCount = 32

    package let rawValue: String

    package init(rawValue: String) throws {
        guard Self.isCanonicalHex(rawValue, byteCount: Self.encodedByteCount) else {
            throw GitBlobCodeMapLocatorModelError.invalidNamespace
        }
        self.rawValue = rawValue
    }

    package init(commonDirectory: URL, salt: Data) throws {
        guard salt.count == Self.saltByteCount else {
            throw GitBlobCodeMapLocatorModelError.invalidNamespaceSalt
        }
        guard commonDirectory.isFileURL,
              commonDirectory.path.hasPrefix("/"),
              !commonDirectory.path.contains("\0"),
              (try? commonDirectory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        else {
            throw GitBlobCodeMapLocatorModelError.invalidCommonDirectory
        }

        let resolvedPath = commonDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let pathBytes = Data(resolvedPath.utf8)
        guard !pathBytes.isEmpty, pathBytes.count <= Int(UInt32.max) else {
            throw GitBlobCodeMapLocatorModelError.invalidCommonDirectory
        }
        var canonical = Data("git-blob-repository-namespace-v1".utf8)
        canonical.append(salt)
        canonical.appendBigEndian(UInt32(pathBytes.count))
        canonical.append(pathBytes)
        rawValue = Data(SHA256.hash(data: canonical)).lowercaseHex
    }

    package init(repositoryLayout: GitRepositoryLayout, salt: Data) throws {
        try self.init(commonDirectory: repositoryLayout.commonDir, salt: salt)
    }

    private static func isCanonicalHex(_ value: String, byteCount: Int) -> Bool {
        value.utf8.count == byteCount * 2 && value.utf8.allSatisfy { byte in
            (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte) ||
                (UInt8(ascii: "a") ... UInt8(ascii: "f")).contains(byte)
        }
    }
}

private extension Data {
    var lowercaseHex: String {
        map { String(format: "%02x", $0) }.joined()
    }

    mutating func appendBigEndian(_ value: UInt32) {
        append(UInt8((value >> 24) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }
}
