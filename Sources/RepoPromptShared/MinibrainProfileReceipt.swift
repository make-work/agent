import Darwin
import Foundation

/// Proves that a Minibrain state directory was initialized on purpose, by which product and flavor.
/// The receipt inside the directory is the only authority: a second marker elsewhere would disagree
/// with it after a rollback or a restored backup.
public struct MinibrainProfileReceipt: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case fresh, imported }
    public enum Phase: String, Codable, Sendable { case pendingPreferences, ready }

    public enum Failure: Error, Equatable, LocalizedError {
        case missing(String), unclassified(String), unsafe(String), unreadable(String)
        case unsupportedVersion(Int), wrongDomain(String), pending

        public var errorDescription: String? {
            switch self {
            case .missing: "This profile has not been set up. Open the app once to finish setup, then retry."
            case let .unclassified(path): "\(path) exists but was not created by this app's setup. Nothing was opened or changed."
            case let .unsafe(path): "\(path) is not a private regular file owned by you. Nothing was opened or changed."
            case let .unreadable(path): "\(path) could not be read. Restore a backup of this profile; nothing was changed."
            case let .unsupportedVersion(version): "This profile was set up by a newer version (receipt \(version)). Update the app to open it."
            case let .wrongDomain(domain): "This profile belongs to \(domain), not to this app. Nothing was opened or changed."
            case .pending: "Profile setup did not finish. Open the app to complete it, then retry."
            }
        }
    }

    public static let fileName = "profile.json"
    public static let currentVersion = 1
    private static let maximumByteCount = 64 * 1024

    public let version: Int
    public let transactionID: UUID
    public let kind: Kind
    public let createdAt: Date
    public let domain: String
    public let phase: Phase

    public init(transactionID: UUID = UUID(), kind: Kind, createdAt: Date = Date(), domain: String, phase: Phase) {
        version = Self.currentVersion
        self.transactionID = transactionID
        self.kind = kind
        // The stored form has whole seconds; keep the value equal to what a reader decodes.
        self.createdAt = Date(timeIntervalSince1970: createdAt.timeIntervalSince1970.rounded(.down))
        self.domain = domain
        self.phase = phase
    }

    /// Nil when `directory` does not exist. Anything present but not provably this profile throws.
    public static func load(from directory: URL, domain: String) throws -> Self? {
        let parent = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else {
            if errno == ENOENT { return nil }
            throw Failure.unclassified(directory.path)
        }
        defer { close(parent) }
        var status = stat()
        guard fstat(parent, &status) == 0, status.st_uid == getuid(), status.st_mode & 0o022 == 0 else {
            throw Failure.unsafe(directory.path)
        }
        let path = directory.appendingPathComponent(fileName).path
        // A FIFO planted at this name must fail the type check below, not block startup.
        let file = openat(parent, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw errno == ENOENT ? Failure.unclassified(directory.path) : Failure.unsafe(path) }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        guard fstat(file, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_uid == getuid(),
              status.st_nlink == 1, status.st_mode & 0o022 == 0
        else { throw Failure.unsafe(path) }
        guard status.st_size <= maximumByteCount, let bytes = try? handle.read(upToCount: maximumByteCount) else {
            throw Failure.unreadable(path)
        }
        return try decode(bytes, path: path, domain: domain)
    }

    /// The state directory must exist and be ready before any store opens.
    public static func requireReady(in directory: URL, domain: String) throws -> Self {
        guard let receipt = try load(from: directory, domain: domain) else { throw Failure.missing(directory.path) }
        guard receipt.phase == .ready else { throw Failure.pending }
        return receipt
    }

    /// Creates the file durably and never replaces one that is already there.
    public func create(in directory: URL) throws {
        let url = directory.appendingPathComponent(Self.fileName)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let bytes = try encoder.encode(self)
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure.unsafe(url.path) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: bytes)
        try handle.synchronize()
        try handle.close()
    }

    private static func decode(_ bytes: Data, path: String, domain: String) throws -> Self {
        struct Header: Decodable { let version: Int }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let header = try? decoder.decode(Header.self, from: bytes) else { throw Failure.unreadable(path) }
        guard header.version == currentVersion else { throw Failure.unsupportedVersion(header.version) }
        guard let receipt = try? decoder.decode(Self.self, from: bytes) else { throw Failure.unreadable(path) }
        guard receipt.domain == domain else { throw Failure.wrongDomain(receipt.domain) }
        return receipt
    }
}
