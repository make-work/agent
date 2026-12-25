import Foundation

package enum AgentRepromptModelPreference {
    package static func normalizedRaw(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        return raw
    }
}

package enum AgentRepromptMode: String, Codable {
    case review
    case sendAutomatically

    package init(from decoder: Decoder) throws {
        self = try Self(rawValue: decoder.singleValueContainer().decode(String.self)) ?? .review
    }
}
