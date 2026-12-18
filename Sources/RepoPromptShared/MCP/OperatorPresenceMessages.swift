import Foundation

package enum OperatorPresence {
    package static let method = "repoprompt/operator-presence"
    package static let clientName = "RepoPrompt Operator Presence CLI"
    package static let maximumRequestBytes = 16 * 1024

    package enum Action: String, Codable { case here, away, announce }

    package struct Target: Codable, Hashable {
        package let sessionID: UUID?
        package let windowID: Int?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case sessionID = "session_id"
            case windowID = "window_id"
        }

        package init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(CodingKeys.self)
            guard box.allKeys.count == 1 else { throw AgentsMapDirectSend.ValidationError.invalidRequest }
            sessionID = try box.contains(.sessionID) ? box.decode(UUID.self, forKey: .sessionID) : nil
            windowID = try box.contains(.windowID) ? box.decode(Int.self, forKey: .windowID) : nil
            if let windowID, !(1 ... 9_007_199_254_740_991).contains(windowID) {
                throw AgentsMapDirectSend.ValidationError.invalidRequest
            }
        }
    }

    /// Keep the original JSON opaque to the MCP decoder: keyed decoding would discard
    /// duplicate members and the original byte count before the app can validate them.
    package struct SocketParameters: Codable, Hashable {
        package let document: String

        enum CodingKeys: String, CodingKey, CaseIterable { case document }

        package init(document: String) {
            self.document = document
        }

        package init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(CodingKeys.self)
            document = try box.decode(String.self, forKey: .document)
        }
    }

    package struct Request: Codable, Hashable {
        package let version: Int
        package let requestID: UUID
        package let action: Action
        package let targets: [Target]

        enum CodingKeys: String, CodingKey, CaseIterable {
            case version, action, targets
            case requestID = "request_id"
        }

        package static func decodeDocument(_ data: Data) throws -> Self {
            guard data.count <= maximumRequestBytes, !data.contains(0), let json = String(data: data, encoding: .utf8),
                  json.range(of: #",\s*[\]}]"#, options: .regularExpression) == nil
            else { throw AgentsMapDirectSend.ValidationError.invalidRequest }
            let request = try JSONDecoder().decode(Self.self, from: data)
            // JSONDecoder collapses duplicate keys. No permitted key or string value contains a colon,
            // so each extra member (including an escaped spelling) adds a separator to this closed schema.
            guard data.count(where: { $0 == 0x3A }) == CodingKeys.allCases.count + request.targets.count else {
                throw AgentsMapDirectSend.ValidationError.invalidRequest
            }
            return request
        }

        package init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(CodingKeys.self)
            version = try box.decode(Int.self, forKey: .version)
            requestID = try box.decode(UUID.self, forKey: .requestID)
            action = try box.decode(Action.self, forKey: .action)
            var list = try box.nestedUnkeyedContainer(forKey: .targets)
            guard version == 1, let count = list.count, (1 ... 64).contains(count) else {
                throw AgentsMapDirectSend.ValidationError.invalidRequest
            }
            targets = try (0 ..< count).map { _ in try list.decode(Target.self) }
            guard Set(targets).count == count else { throw AgentsMapDirectSend.ValidationError.invalidRequest }
        }
    }

    package struct Item: Codable, Hashable {
        package let index: Int
        package let state: String?
        package let wake: String?
        package let error: String?

        package init(index: Int, state: String, wake: String) {
            (self.index, self.state, self.wake, error) = (index, state, wake, nil)
        }

        package init(index: Int, error: String) {
            (self.index, state, wake, self.error) = (index, nil, nil, error)
        }
    }

    package struct Response: Codable, Hashable {
        package let version: Int
        package let requestID: UUID?
        package let status: String
        package let results: [Item]
        package let error: String?

        enum CodingKeys: String, CodingKey {
            case version, status, results, error
            case requestID = "request_id"
        }

        package init(requestID: UUID?, results: [Item] = [], error: String? = nil) {
            version = 1
            self.requestID = requestID
            self.results = results
            self.error = error
            let failures = results.count(where: { $0.error != nil })
            status = failures == results.count ? "error" : (failures == 0 ? "ok" : "partial")
        }
    }
}
