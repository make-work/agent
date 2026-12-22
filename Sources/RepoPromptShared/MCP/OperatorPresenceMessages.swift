import Foundation

package enum OperatorPresence {
    package static let method = "repoprompt/operator-presence"
    package static let clientName = "RepoPrompt Operator Presence CLI"
    package static let maximumRequestBytes = 16 * 1024

    package enum Action: String, Codable {
        case here, away, announce
        case announceAway = "announce_away"
    }

    package struct Target: Codable, Hashable {
        package let sessionID: UUID?
        package let windowID: Int?
        /// True selects every chat that shares presence, and must be the only selector.
        package let presenceAware: Bool?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case sessionID = "session_id"
            case windowID = "window_id"
            case presenceAware = "presence_aware"
        }

        package init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(CodingKeys.self)
            guard box.allKeys.count == 1 else { throw AgentsMapDirectSend.ValidationError.invalidRequest }
            sessionID = try box.contains(.sessionID) ? box.decode(UUID.self, forKey: .sessionID) : nil
            windowID = try box.contains(.windowID) ? box.decode(Int.self, forKey: .windowID) : nil
            presenceAware = try box.contains(.presenceAware) ? box.decode(Bool.self, forKey: .presenceAware) : nil
            if presenceAware == false || windowID.map((1 ... 9_007_199_254_740_991).contains) == false {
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
        package let bringToFront: Bool?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case version, action, targets
            case requestID = "request_id"
            case bringToFront = "bring_to_front"
        }

        package var isGlobal: Bool {
            targets.first?.presenceAware == true
        }

        /// Forms that the original schema rejects. Every other request keeps its original reply.
        package var isExtended: Bool {
            isGlobal || action == .announceAway || bringToFront != nil
        }

        package static func decodeDocument(_ data: Data) throws -> Self {
            guard data.count <= maximumRequestBytes, !data.contains(0), let json = String(data: data, encoding: .utf8),
                  json.range(of: #",\s*[\]}]"#, options: .regularExpression) == nil
            else { throw AgentsMapDirectSend.ValidationError.invalidRequest }
            let request = try JSONDecoder().decode(Self.self, from: data)
            // JSONDecoder collapses duplicate keys. No permitted key or string value contains a colon,
            // so each extra member (including an escaped spelling) adds a separator to this closed schema.
            guard data.count(where: { $0 == 0x3A }) == 4 + request.targets.count + (request.bringToFront == nil ? 0 : 1) else {
                throw AgentsMapDirectSend.ValidationError.invalidRequest
            }
            return request
        }

        package init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(CodingKeys.self)
            version = try box.decode(Int.self, forKey: .version)
            requestID = try box.decode(UUID.self, forKey: .requestID)
            action = try box.decode(Action.self, forKey: .action)
            bringToFront = try box.contains(.bringToFront) ? box.decode(Bool.self, forKey: .bringToFront) : nil
            var list = try box.nestedUnkeyedContainer(forKey: .targets)
            guard version == 1, let count = list.count, (1 ... 64).contains(count) else {
                throw AgentsMapDirectSend.ValidationError.invalidRequest
            }
            targets = try (0 ..< count).map { _ in try list.decode(Target.self) }
            guard Set(targets).count == count, count == 1 || !targets.contains(where: { $0.presenceAware != nil }),
                  bringToFront == nil || action == .announce
            else { throw AgentsMapDirectSend.ValidationError.invalidRequest }
        }
    }

    /// What one extended action did, without naming any chat. The last four sum to `applied`.
    package struct Counts: Codable, Hashable {
        package let applied, requested, busy, none, unavailable: Int

        enum CodingKeys: String, CodingKey, CaseIterable { case applied, requested, busy, none, unavailable }

        package init(wakes: [String]) {
            func count(_ wake: String) -> Int {
                wakes.count { $0 == wake }
            }
            (applied, requested, busy, none) = (wakes.count, count("requested"), count("busy"), count("none"))
            unavailable = applied - requested - busy - none
        }

        package init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(CodingKeys.self)
            applied = try box.decode(Int.self, forKey: .applied)
            requested = try box.decode(Int.self, forKey: .requested)
            busy = try box.decode(Int.self, forKey: .busy)
            none = try box.decode(Int.self, forKey: .none)
            unavailable = try box.decode(Int.self, forKey: .unavailable)
            var rest = applied
            for part in [requested, busy, none, unavailable] {
                guard (0 ... max(0, rest)).contains(part) else { throw AgentsMapDirectSend.ValidationError.invalidRequest }
                rest -= part
            }
            guard applied > 0, rest == 0 else { throw AgentsMapDirectSend.ValidationError.invalidRequest }
        }

        package var wake: String {
            requested > 0 ? "requested" : busy > 0 ? "busy" : none > 0 ? "none" : "unavailable"
        }
    }

    package struct Item: Codable, Hashable {
        package let index: Int
        package let state: String?
        package let wake: String?
        package let error: String?
        /// Present only in replies to extended requests.
        package let counts: Counts?
        package let front: String?

        package init(index: Int, state: String, wake: String) {
            (self.index, self.state, self.wake, error, counts, front) = (index, state, wake, nil, nil, nil)
        }

        package init(index: Int, error: String) {
            (self.index, state, wake, self.error, counts, front) = (index, nil, nil, error, nil, nil)
        }

        package init(index: Int, state: String, counts: Counts, fronted: Bool?) {
            (self.index, self.state, wake, error, self.counts) = (index, state, counts.wake, nil, counts)
            front = fronted.map { $0 ? "requested" : "unavailable" }
        }

        package init(from decoder: any Decoder) throws {
            let box = try decoder.container(keyedBy: CodingKeys.self)
            index = try box.decode(Int.self, forKey: .index)
            state = try box.decodeIfPresent(String.self, forKey: .state)
            wake = try box.decodeIfPresent(String.self, forKey: .wake)
            error = try box.decodeIfPresent(String.self, forKey: .error)
            counts = try box.decodeIfPresent(Counts.self, forKey: .counts)
            front = try box.decodeIfPresent(String.self, forKey: .front)
            // Only a counted item carries the rules of an extended reply. Any other is an original one, or an error.
            let isValid = if let counts {
                state != nil && error == nil && wake == counts.wake && front.map(["requested", "unavailable"].contains) != false
            } else {
                front == nil
            }
            guard isValid else { throw AgentsMapDirectSend.ValidationError.invalidRequest }
        }

        /// A busy chat is skipped on purpose. An original reply never reports a missed effect this way.
        fileprivate var missedEffect: Bool {
            front == "unavailable" || counts.map { $0.unavailable > 0 } == true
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
            let isComplete = failures == 0 && !results.contains(where: \.missedEffect)
            status = failures == results.count ? "error" : (isComplete ? "ok" : "partial")
        }
    }
}
