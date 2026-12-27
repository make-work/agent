import CryptoKit
import Darwin
import Foundation
import RepoPromptShared

package actor AgentsMapConnection {
    package static let shared = AgentsMapConnection(recordURL: recordURL(in: .current))
    package static let recordFileName = "agentsMapConnection.json"

    package static func recordURL(in locations: AppProfileLocations) -> URL {
        locations.applicationSupportRoot.appendingPathComponent(recordFileName, isDirectory: false)
    }

    package enum State: Equatable {
        case notConnected
        case connected(tokenID: String, at: Date)
        case unreadable
    }

    package struct Snapshot: Equatable {
        package let state: State
        // The displayed token ID is only a prefix. Compare the entire record for consent.
        fileprivate let digest: Data?
        fileprivate let revision: UInt64
    }

    package enum ConnectionError: Error, Equatable {
        case connectionChanged
        case removeFailed(Int32)
    }

    private struct StoredRecord: Codable {
        let version: Int
        let tokenSHA256: String
        let connectedAt: String

        enum CodingKeys: String, CodingKey, CaseIterable {
            case version
            case tokenSHA256 = "token_sha256"
            case connectedAt = "connected_at"
        }

        private struct AnyKey: CodingKey {
            let stringValue: String
            var intValue: Int? {
                nil
            }

            init(stringValue: String) {
                self.stringValue = stringValue
            }

            init?(intValue _: Int) {
                nil
            }
        }

        init(version: Int, tokenSHA256: String, connectedAt: String) {
            self.version = version
            self.tokenSHA256 = tokenSHA256
            self.connectedAt = connectedAt
        }

        init(from decoder: any Decoder) throws {
            let raw = try decoder.container(keyedBy: AnyKey.self)
            let allowed = Set(CodingKeys.allCases.map(\.stringValue))
            let actual = Set(raw.allKeys.map(\.stringValue))
            guard actual == allowed else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unexpected record keys"))
            }
            let box = try decoder.container(keyedBy: CodingKeys.self)
            version = try box.decode(Int.self, forKey: .version)
            tokenSHA256 = try box.decode(String.self, forKey: .tokenSHA256)
            connectedAt = try box.decode(String.self, forKey: .connectedAt)
        }
    }

    private enum LoadResult {
        case missing
        case loaded(digest: Data, connectedAt: Date)
        case unreadable
    }

    private static let maximumRecordBytes = 4096
    private static let tokenIDPrefixByteCount = 6

    package let recordURL: URL

    package init(recordURL: URL) {
        self.recordURL = recordURL
    }

    package static let didChange = Notification.Name("AgentsMapConnection.didChange")
    package private(set) var cachedTokenID: String? {
        didSet {
            if cachedTokenID != oldValue { NotificationCenter.default.post(name: Self.didChange, object: self) }
        }
    }

    /// A connect followed by a revoke can leave the same empty record during a prompt.
    private var revision: UInt64 = 0

    package func state() -> State {
        snapshot().state
    }

    package func snapshot() -> Snapshot {
        switch loadRecord() {
        case .missing:
            cachedTokenID = nil
            return Snapshot(state: .notConnected, digest: nil, revision: revision)
        case let .loaded(digest, connectedAt):
            let id = Self.tokenID(for: digest)
            cachedTokenID = id
            return Snapshot(state: .connected(tokenID: id, at: connectedAt), digest: digest, revision: revision)
        case .unreadable:
            cachedTokenID = nil
            return Snapshot(state: .unreadable, digest: nil, revision: revision)
        }
    }

    package func connect(ifUnchanged expected: Snapshot, at date: Date = Date()) throws -> Data {
        guard expected.state != .unreadable, snapshot() == expected else { throw ConnectionError.connectionChanged }
        let token = Self.generateToken()
        let digest = SHA256.hash(data: Data(token.utf8))
        let digestData = Data(digest)
        let timestamp = formatUTCDate(date)
        let record = StoredRecord(
            version: 1,
            tokenSHA256: digestData.base64EncodedString(),
            connectedAt: timestamp
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let recordBytes = try encoder.encode(record)
        let id = Self.tokenID(for: digestData)
        let payload = AgentsMapDirectSend.ConnectPayload(
            token: token,
            tokenID: id,
            connectedAt: timestamp
        )
        let bytes = try encoder.encode(payload)
        try Task.checkCancellation()
        try DomainPersistenceLock.atomicWrite(recordBytes, to: recordURL)
        revision &+= 1
        cachedTokenID = id
        return bytes
    }

    package func accepts(_ token: String) -> Bool {
        guard case let .loaded(storedDigest, _) = loadRecord() else {
            cachedTokenID = nil
            return false
        }
        cachedTokenID = Self.tokenID(for: storedDigest)
        let candidate = SHA256.hash(data: Data(token.utf8))
        return candidate == storedDigest
    }

    package func revoke(_ token: String) throws -> Bool {
        guard accepts(token) else { return false }
        return try removeRecordFile()
    }

    package func disconnect(ifUnchanged expected: Snapshot) throws {
        guard snapshot() == expected else { throw ConnectionError.connectionChanged }
        _ = try removeRecordFile()
    }

    private func loadRecord() -> LoadResult {
        let descriptor = open(recordURL.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            return errno == ENOENT ? .missing : .unreadable
        }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_size >= 0,
              status.st_size <= Self.maximumRecordBytes
        else { return .unreadable }

        var data = Data()
        data.reserveCapacity(Int(status.st_size))
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                return .unreadable
            }
            if data.count + count > Self.maximumRecordBytes { return .unreadable }
            data.append(contentsOf: buffer[..<count])
        }

        guard let record = try? JSONDecoder().decode(StoredRecord.self, from: data),
              record.version == 1,
              let digest = Data(base64Encoded: record.tokenSHA256),
              digest.count == SHA256.byteCount,
              let connectedAt = parseUTCDate(record.connectedAt)
        else { return .unreadable }

        return .loaded(digest: digest, connectedAt: connectedAt)
    }

    private func removeRecordFile() throws -> Bool {
        let removed = unlink(recordURL.path) == 0
        if !removed, errno != ENOENT { throw ConnectionError.removeFailed(errno) }
        if removed { revision &+= 1 }
        cachedTokenID = nil
        return removed
    }

    private static func generateToken() -> String {
        let key = SymmetricKey(size: .bits256)
        return key.withUnsafeBytes { rawBuffer in
            lowercaseHex(rawBuffer)
        }
    }

    private static func tokenID(for digest: Data) -> String {
        lowercaseHex(digest.prefix(tokenIDPrefixByteCount))
    }

    private static func lowercaseHex(_ bytes: some Sequence<UInt8>) -> String {
        let alphabet: [UInt8] = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.underestimatedCount * 2)
        for byte in bytes {
            out.append(alphabet[Int(byte >> 4)])
            out.append(alphabet[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    private let dateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    func formatUTCDate(_ date: Date) -> String {
        dateFormatter.string(from: date)
    }

    func parseUTCDate(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        return dateFormatter.date(from: raw)
    }
}
