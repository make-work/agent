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

    package enum State: Equatable, Sendable {
        case notConnected
        case connected(tokenID: String, at: Date)
        case unreadable
    }

    package enum ConnectionError: Error, Equatable {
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
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue _: Int) { nil }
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

    private struct ConnectPayload: Encodable {
        let version: Int
        let token: String
        let tokenID: String
        let connectedAt: String

        enum CodingKeys: String, CodingKey {
            case version
            case token
            case tokenID = "token_id"
            case connectedAt = "connected_at"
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

    package func state() -> State {
        switch loadRecord() {
        case .missing:
            .notConnected
        case let .loaded(digest, connectedAt):
            .connected(tokenID: Self.tokenID(for: digest), at: connectedAt)
        case .unreadable:
            .unreadable
        }
    }

    package func connect(at date: Date = Date()) throws -> Data {
        let token = Self.generateToken()
        let digest = SHA256.hash(data: Data(token.utf8))
        let digestData = Data(digest)
        let timestamp = Self.formatUTCDate(date)
        let record = StoredRecord(
            version: 1,
            tokenSHA256: digestData.base64EncodedString(),
            connectedAt: timestamp
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let recordBytes = try encoder.encode(record)
        try DomainPersistenceLock.atomicWrite(recordBytes, to: recordURL)
        let payload = ConnectPayload(
            version: 1,
            token: token,
            tokenID: Self.tokenID(for: digestData),
            connectedAt: timestamp
        )
        return try encoder.encode(payload)
    }

    package func accepts(_ token: String) -> Bool {
        guard case let .loaded(storedDigest, _) = loadRecord() else { return false }
        let candidate = SHA256.hash(data: Data(token.utf8))
        return candidate == storedDigest
    }

    package func revoke(_ token: String) throws -> Bool {
        guard accepts(token) else { return false }
        return try removeRecordFile()
    }

    package func disconnect() throws {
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
              let connectedAt = Self.parseUTCDate(record.connectedAt)
        else { return .unreadable }

        return .loaded(digest: digest, connectedAt: connectedAt)
    }

    private func removeRecordFile() throws -> Bool {
        guard unlink(recordURL.path) == 0 else {
            let code = errno
            if code == ENOENT { return false }
            throw ConnectionError.removeFailed(code)
        }
        return true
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

    private static func lowercaseHex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        let alphabet: [UInt8] = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.underestimatedCount * 2)
        for byte in bytes {
            out.append(alphabet[Int(byte >> 4)])
            out.append(alphabet[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func makeDateFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }

    private static func formatUTCDate(_ date: Date) -> String {
        makeDateFormatter().string(from: date)
    }

    private static func parseUTCDate(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        return makeDateFormatter().date(from: raw)
    }
}
