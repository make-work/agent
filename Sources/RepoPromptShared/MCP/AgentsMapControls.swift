import Foundation

public extension AgentsMapDirectSend {
    enum Presence: String, Codable, Hashable, Sendable {
        case here, away
    }

    enum ControlChange: Hashable, Sendable {
        case model(String)
        case computerUse(Bool)
    }

    struct Controls: Codable, Hashable, Sendable {
        public let revision: String
        public let modelID: String
        public let modelIDs: [String]
        public let canSetModel: Bool
        public let computerUseEnabled: Bool
        public let canSetComputerUse: Bool
        public let presence: Presence?

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case revision, presence
            case modelID = "model_id"
            case modelIDs = "model_ids"
            case canSetModel = "can_set_model"
            case computerUseEnabled = "computer_use_enabled"
            case canSetComputerUse = "can_set_computer_use"
        }

        /// Syntax only. The target writer owns exact catalog membership and effort eligibility.
        static func validModelID(_ value: String) -> Bool {
            let parts = value.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            return parts.count == 2 && parts[0] != "agent-selection" && parts.allSatisfy {
                !$0.isEmpty && $0.trimmingCharacters(in: .whitespacesAndNewlines) == $0
            }
        }

        public init(
            revision: String, modelID: String, modelIDs: [String], canSetModel: Bool,
            computerUseEnabled: Bool, canSetComputerUse: Bool, presence: Presence?
        ) throws {
            guard !revision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  Self.validModelID(modelID), modelIDs.allSatisfy(Self.validModelID)
            else { throw ValidationError.invalidRequest }
            self.revision = revision
            self.modelID = modelID
            self.modelIDs = modelIDs
            self.canSetModel = canSetModel
            self.computerUseEnabled = computerUseEnabled
            self.canSetComputerUse = canSetComputerUse
            self.presence = presence
        }

        public init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(CodingKeys.self)
            try self.init(
                revision: box.decode(String.self, forKey: .revision),
                modelID: box.decode(String.self, forKey: .modelID),
                modelIDs: box.decode([String].self, forKey: .modelIDs),
                canSetModel: box.decode(Bool.self, forKey: .canSetModel),
                computerUseEnabled: box.decode(Bool.self, forKey: .computerUseEnabled),
                canSetComputerUse: box.decode(Bool.self, forKey: .canSetComputerUse),
                presence: box.contains(.presence) ? box.decode(Presence.self, forKey: .presence) : nil
            )
        }
    }
}
