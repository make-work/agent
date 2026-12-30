import CryptoKit
import Darwin
import Foundation
import os
import RepoPromptShared

package actor AgentsMapConnection {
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
        fileprivate let record: LoadResult
        fileprivate let connectionID: UUID
        fileprivate let mapGeneration: UInt64
        package let mapEnabled: Bool
        /// Pairing must still match the permission disclosed before confirmation, even after an off/on cycle.
        package fileprivate(set) var computerUse: ComputerUseChoice
        fileprivate var generation = UUID()
        package fileprivate(set) var routineAllowed = false

        package var state: State {
            switch record {
            case .missing: .notConnected
            case .unreadable: .unreadable
            case let .loaded(digest, date, _): .connected(tokenID: AgentsMapConnection.tokenID(for: digest), at: date)
            }
        }

        package func matchesMap(_ features: OptionalFeatureSnapshot) -> Bool {
            mapGeneration == features.mapGeneration && mapEnabled == features.isOn(.agentsMapLiveState)
        }

        fileprivate func accepts(_ token: String) -> Bool {
            guard case let .loaded(digest, _, _) = record else { return false }
            return SHA256.hash(data: Data(token.utf8)) == digest
        }
    }

    /// Profile-wide choice for present and future pairings. Its revision is independent of model consent.
    // swiftformat:disable:next redundantSendable
    package struct ComputerUseChoice: Equatable, Sendable {
        package let stored: Bool?
        fileprivate let generation = UUID()
        package var allowed: Bool {
            stored == true
        }
    }

    // swiftformat:disable:next redundantSendable
    package struct ControlAuthorization: Sendable {
        package let connectionID: UUID
        package let generation: UUID
        package let routineAllowed: Bool
        fileprivate let connection: AgentsMapConnection
        package let computerUse: ComputerUseChoice

        package var computerUseIsCurrent: Bool {
            isCurrent && connection.computerUseChoice == computerUse
        }

        /// The final, synchronous check at the point of use. No file access.
        package var isCurrent: Bool {
            guard let latest = connection.latest.withLock({ $0 }), latest.generation == generation else { return false }
            return latest.mapEnabled && latest.matchesMap(connection.features())
        }

        package func revalidate() async -> Bool {
            _ = await connection.snapshot()
            return isCurrent
        }
    }

    package enum ConnectionError: Error, Equatable {
        case connectionChanged
        case preferenceWriteFailed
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

    /// An identical file restored after replacement must not inherit a grant.
    fileprivate struct FileStamp: Equatable {
        let inode: ino_t
        let seconds: time_t
        let nanoseconds: Int
    }

    fileprivate enum LoadResult: Equatable {
        case missing
        case loaded(digest: Data, connectedAt: Date, stamp: FileStamp)
        case unreadable
    }

    private static let maximumRecordBytes = 4096
    private static let tokenIDPrefixByteCount = 6

    package let recordURL: URL

    private nonisolated let features: @Sendable () -> OptionalFeatureSnapshot
    /// Only the actor writes. A control can check for revocation without an actor hop.
    private nonisolated let latest = OSAllocatedUnfairLock<Snapshot?>(initialState: nil)

    package typealias ComputerUsePreference = (read: @Sendable () -> Bool?, write: @Sendable (Bool?) -> Void)
    private let computerUsePreference: ComputerUsePreference?
    private nonisolated let choice: OSAllocatedUnfairLock<ComputerUseChoice>
    package nonisolated var computerUseChoice: ComputerUseChoice {
        choice.withLock { $0 }
    }

    package init(recordURL: URL, computerUsePreference: ComputerUsePreference? = nil, features: @escaping @Sendable () -> OptionalFeatureSnapshot = { .init() }) {
        self.computerUsePreference = computerUsePreference
        choice = .init(initialState: ComputerUseChoice(stored: computerUsePreference?.read()))
        self.recordURL = recordURL
        self.features = features
    }

    @discardableResult
    package func setComputerUseAllowed(
        _ value: Bool?, ifUnchanged expected: ComputerUseChoice, stillCurrent: @Sendable () -> Bool = { true }
    ) throws -> ComputerUseChoice {
        guard computerUseChoice == expected, stillCurrent() else { throw ConnectionError.connectionChanged }
        guard value != expected.stored else { return expected }
        if let preference = computerUsePreference {
            guard preference.read() == expected.stored else { throw ConnectionError.connectionChanged }
            preference.write(value)
            guard preference.read() == value else { throw ConnectionError.preferenceWriteFailed }
        }
        let updated = ComputerUseChoice(stored: value)
        choice.withLock { $0 = updated }
        // Invalidate outstanding pairing reviews without rotating the model grant.
        latest.withLock { $0?.computerUse = updated }
        NotificationCenter.default.post(name: Self.didChange, object: self)
        return updated
    }

    package static let didChange = Notification.Name("AgentsMapConnection.didChange")
    package var cachedTokenID: String? {
        guard case let .connected(id, _) = latest.withLock({ $0 })?.state else { return nil }
        return id
    }

    package func state() -> State {
        snapshot().state
    }

    package func snapshot() -> Snapshot {
        let record = loadRecord()
        let flags = features()
        let connectionID: UUID
        if let previous = latest.withLock({ $0 }), previous.record == record {
            if previous.matchesMap(flags) { return previous }
            connectionID = previous.connectionID
        } else {
            connectionID = UUID()
        }
        let next = Snapshot(
            record: record, connectionID: connectionID,
            mapGeneration: flags.mapGeneration, mapEnabled: flags.isOn(.agentsMapLiveState), computerUse: computerUseChoice
        )
        publish(next)
        return next
    }

    private func publish(_ snapshot: Snapshot) {
        latest.withLock { $0 = snapshot }
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    package func setRoutineAllowed(_ allowed: Bool, ifUnchanged expected: Snapshot) throws {
        var current = snapshot()
        guard current == expected, case .connected = current.state, current.mapEnabled else {
            throw ConnectionError.connectionChanged
        }
        guard current.routineAllowed != allowed else { return }
        current.routineAllowed = allowed
        current.generation = UUID()
        publish(current)
    }

    package func controlAuthorization(_ token: String) -> ControlAuthorization? {
        let current = snapshot()
        guard current.accepts(token) else { return nil }
        return ControlAuthorization(
            connectionID: current.connectionID, generation: current.generation,
            routineAllowed: current.routineAllowed, connection: self, computerUse: current.computerUse
        )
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
        guard snapshot().accepts(token) else { throw ConnectionError.connectionChanged }
        return bytes
    }

    package func accepts(_ token: String) -> Bool {
        snapshot().accepts(token)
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

        let stamp = FileStamp(inode: status.st_ino, seconds: status.st_ctimespec.tv_sec, nanoseconds: status.st_ctimespec.tv_nsec)
        return .loaded(digest: digest, connectedAt: connectedAt, stamp: stamp)
    }

    private func removeRecordFile() throws -> Bool {
        let removed = unlink(recordURL.path) == 0
        if !removed, errno != ENOENT { throw ConnectionError.removeFailed(errno) }
        _ = snapshot()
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
