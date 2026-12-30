import Foundation

public extension AgentsMapDirectSend {
    enum Presence: String, Codable, Hashable, Sendable {
        case here, away
    }

    enum ControlChange: Hashable, Sendable {
        case model(String)
        case nextModel(turnID: UUID, modelID: String)
        case computerUse(Bool)
    }

    enum ModelChangeConfirmation: String, Codable, Hashable, Sendable {
        case required
        case routineAllowed = "routine_allowed"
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
            try self.init(from: decoder, allowing: [])
        }

        fileprivate init(from decoder: any Decoder, allowing extraKeys: [String]) throws {
            let box = try decoder.strictContainer(CodingKeys.self, allowing: extraKeys)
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

    struct ControlsV2: Codable, Hashable, Sendable {
        public let base: Controls
        public let turnID: UUID?
        public let canSetNextModel: Bool
        public let nextModelIDs: [String]
        public let nextModelID: String?
        public let modelChangeConfirmation: ModelChangeConfirmation

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case turnID = "turn_id"
            case canSetNextModel = "can_set_next_model"
            case nextModelIDs = "next_model_ids"
            case nextModelID = "next_model_id"
            case modelChangeConfirmation = "model_change_confirmation"
        }

        public init(
            base: Controls, turnID: UUID?, canSetNextModel: Bool, nextModelIDs: [String],
            nextModelID: String?, modelChangeConfirmation: ModelChangeConfirmation
        ) throws {
            if turnID == nil {
                guard nextModelID == nil, nextModelIDs.isEmpty, !canSetNextModel else { throw ValidationError.invalidRequest }
            } else {
                guard !base.canSetModel, base.modelIDs.isEmpty, !canSetNextModel || !nextModelIDs.isEmpty,
                      nextModelIDs.allSatisfy(Controls.validModelID), nextModelID.map(Controls.validModelID) != false
                else { throw ValidationError.invalidRequest }
            }
            self.base = base
            self.turnID = turnID
            self.canSetNextModel = canSetNextModel
            self.nextModelIDs = nextModelIDs
            self.nextModelID = nextModelID
            self.modelChangeConfirmation = modelChangeConfirmation
        }

        public init(from decoder: any Decoder) throws {
            let box = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(
                base: Controls(from: decoder, allowing: CodingKeys.allCases.map(\.stringValue)),
                turnID: box.contains(.turnID) ? box.decode(UUID.self, forKey: .turnID) : nil,
                canSetNextModel: box.decode(Bool.self, forKey: .canSetNextModel),
                nextModelIDs: box.decode([String].self, forKey: .nextModelIDs),
                nextModelID: box.contains(.nextModelID) ? box.decode(String.self, forKey: .nextModelID) : nil,
                modelChangeConfirmation: box.decode(ModelChangeConfirmation.self, forKey: .modelChangeConfirmation)
            )
        }

        public func encode(to encoder: any Encoder) throws {
            try base.encode(to: encoder)
            var box = encoder.container(keyedBy: CodingKeys.self)
            try box.encodeIfPresent(turnID, forKey: .turnID)
            try box.encode(canSetNextModel, forKey: .canSetNextModel)
            try box.encode(nextModelIDs, forKey: .nextModelIDs)
            try box.encodeIfPresent(nextModelID, forKey: .nextModelID)
            try box.encode(modelChangeConfirmation, forKey: .modelChangeConfirmation)
        }
    }
}
