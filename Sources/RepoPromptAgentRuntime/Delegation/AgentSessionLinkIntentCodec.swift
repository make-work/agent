import Foundation
import RepoPromptPersistence

extension AgentSessionOversightIntent {
    private enum Field: String, CodingKey, CaseIterable {
        case observerSessionID, targetSessionID, sourceScopeID
        case version, level, holderID, subjectID, lowID, highID
    }

    private static let legacyFields: Set<Field> = [.observerSessionID, .targetSessionID, .sourceScopeID]

    package init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        guard Set(fields.allKeys).isSubset(of: Self.legacyFields) else { throw OverseerContinuityError.invalidRecord }
        try self.init(
            observerSessionID: fields.decode(UUID.self, forKey: .observerSessionID),
            targetSessionID: fields.decode(UUID.self, forKey: .targetSessionID),
            sourceScopeID: fields.contains(.sourceScopeID) ? fields.decode(UUID.self, forKey: .sourceScopeID) : nil
        )
    }

    package func encode(to encoder: any Encoder) throws {
        guard level == .manage else { throw OverseerContinuityError.invalidRecord }
        var fields = encoder.container(keyedBy: Field.self)
        try fields.encode(observerSessionID, forKey: .observerSessionID)
        try fields.encode(targetSessionID, forKey: .targetSessionID)
        try fields.encodeIfPresent(sourceScopeID, forKey: .sourceScopeID)
    }

    private struct SQLitePayload: Codable {
        let intent: AgentSessionOversightIntent

        init(_ intent: AgentSessionOversightIntent) {
            self.intent = intent
        }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: Field.self)
            let keys = Set(fields.allKeys)
            if keys.isSubset(of: legacyFields) {
                intent = try AgentSessionOversightIntent(from: decoder)
                return
            }
            guard try fields.decode(Int.self, forKey: .version) == 2 else { throw OverseerContinuityError.invalidRecord }
            switch try fields.decode(String.self, forKey: .level) {
            case "observe" where keys == [.version, .level, .holderID, .subjectID]:
                intent = try .init(
                    observerSessionID: fields.decode(UUID.self, forKey: .holderID),
                    targetSessionID: fields.decode(UUID.self, forKey: .subjectID),
                    level: .observe
                )
            case "messages" where keys == [.version, .level, .lowID, .highID]:
                let low = try fields.decode(UUID.self, forKey: .lowID)
                let high = try fields.decode(UUID.self, forKey: .highID)
                guard low.uuidString < high.uuidString else { throw OverseerContinuityError.invalidRecord }
                intent = .init(observerSessionID: low, targetSessionID: high, level: .messages)
            default: throw OverseerContinuityError.invalidRecord
            }
        }

        func encode(to encoder: any Encoder) throws {
            if intent.level == .manage { return try intent.encode(to: encoder) }
            guard intent.sourceScopeID == nil else { throw OverseerContinuityError.invalidRecord }
            var fields = encoder.container(keyedBy: Field.self)
            try fields.encode(2, forKey: .version)
            try fields.encode(intent.isMessages ? "messages" : "observe", forKey: .level)
            try fields.encode(intent.observerSessionID, forKey: intent.isMessages ? .lowID : .holderID)
            try fields.encode(intent.targetSessionID, forKey: intent.isMessages ? .highID : .subjectID)
        }
    }

    static func decodeLink(_ row: OverseerContinuityRow) throws -> Self {
        guard row.kind == .link, row.revision > 0, row.parentID == nil, row.workspaceID == nil,
              row.capabilities.isEmpty, row.expiresAt == nil else { throw OverseerContinuityError.invalidRecord }
        let value = try JSONDecoder().decode(SQLitePayload.self, from: row.payload).intent
        guard !value.isSelfPair, row.id == value.continuityID,
              row.ownerID == value.observerSessionID.uuidString, row.anchorID == value.targetSessionID.uuidString
        else { throw OverseerContinuityError.invalidRecord }
        _ = try metadata(row.payload)
        return value
    }

    func linkRow(replacing previous: OverseerContinuityRow? = nil, terminal: Bool = false) throws -> OverseerContinuityRow {
        guard !isSelfPair else { throw OverseerContinuityError.invalidRecord }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var payload = try encoder.encode(SQLitePayload(self))
        if let previous {
            let extra = try Self.metadata(previous.payload)
            if !extra.isEmpty {
                payload.removeLast()
                for field in extra {
                    payload.append(0x2C)
                    payload.append(field)
                }
                payload.append(0x7D)
            }
        }
        return .init(
            kind: .link,
            id: continuityID,
            ownerID: observerSessionID.uuidString,
            anchorID: targetSessionID.uuidString,
            payload: payload,
            terminal: terminal
        )
    }

    /// JSONDecoder accepts duplicate keys and re-encoding arbitrary metadata via NSNumber can
    /// round it. Split only *already decoded* UTF-8 objects at top-level member boundaries so
    /// duplicate (including escaped) names fail closed and unknown fields survive edits verbatim.
    private static func metadata(_ data: Data) throws -> [Data] {
        var extra: [Data] = []
        try visit(data) { name, _, raw in
            if Field(rawValue: name) == nil { extra.append(raw) }
        }
        return extra
    }

    /// Preserve raw v1 members too: round-tripping through JSONSerialization first would
    /// collapse duplicate source keys before validation. Caller has validated the envelope.
    static func legacyLinkPayloads(_ data: Data) throws -> [Data] {
        var links: [Data] = []
        try visit(data) { name, value, _ in
            if name == "links" {
                try visit(value, array: true) { _, _, raw in links.append(raw) }
            }
        }
        return links
    }

    static func legacyLinkRow(_ data: Data) throws -> OverseerContinuityRow {
        let pair = try JSONDecoder().decode(Self.self, from: data)
        guard !pair.isSelfPair else { throw OverseerContinuityError.invalidRecord }
        _ = try metadata(data)
        return .init(
            kind: .link,
            id: pair.continuityID,
            ownerID: pair.observerSessionID.uuidString,
            anchorID: pair.targetSessionID.uuidString,
            payload: data
        )
    }

    private static func visit(_ data: Data, array: Bool = false, member: (String, Data, Data) throws -> Void) throws {
        var names = Set<String>()
        var depth = 0, quoted = false, escaped = false
        var start = data.startIndex, colon: Data.Index?
        for i in data.indices {
            let byte = data[i]
            if quoted {
                if escaped { escaped = false }
                else if byte == 0x5C { escaped = true }
                else if byte == 0x22 { quoted = false }
                continue
            }
            switch byte {
            case 0x22: quoted = true
            case 0x7B, 0x5B:
                if depth == 0 {
                    guard array == (byte == 0x5B) else { throw OverseerContinuityError.invalidRecord }
                    start = i + 1
                }
                depth += 1
            case 0x3A where depth == 1: colon = i
            case 0x2C, 0x7D, 0x5D:
                if depth == 1 {
                    let raw = data[start ..< i]
                    if array {
                        if raw.contains(where: { $0 > 0x20 }) { try member("", raw, raw) }
                    } else {
                        guard let split = colon else { throw OverseerContinuityError.invalidRecord }
                        let name = try JSONDecoder().decode(String.self, from: data[start ..< split])
                        guard names.insert(name).inserted else { throw OverseerContinuityError.invalidRecord }
                        try member(name, data[(split + 1) ..< i], raw)
                    }
                    start = i + 1
                    colon = nil
                }
                if byte != 0x2C { depth -= 1 }
            default: break
            }
        }
        guard depth == 0, array || !names.isEmpty else { throw OverseerContinuityError.invalidRecord }
    }
}
