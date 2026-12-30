import Foundation

package enum DirectSocketClient {
    package static let names: Set<String> = [AgentsMapDirectSend.clientName, ExternalClientSend.clientName, OperatorPresence.clientName]
}

public enum AgentsMapDirectSend {
    public static let displayName = "minibrain Map"
    package static let shortName = "Map"
    /// Retained in message history and the direct-send request digest.
    package static let storedClientLabel = "Agents Map"
    public static let method = "repoprompt/agents-map/direct-send"
    public static let clientName = "RepoPrompt Agents Map CLI"
    public static let maximumRequestBytes = 16 * 1024
    public static let maximumTextBytes = 8 * 1024

    public enum ValidationError: Error {
        case invalidRequest
        case unsupportedVersion
    }

    public struct Lookup: Codable, Hashable, Sendable {
        public let sessionID: UUID
        public let workspaceID: UUID?
        public let tabID: UUID?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case sessionID = "session_id"
            case workspaceID = "workspace_id"
            case tabID = "tab_id"
        }

        package init(sessionID: UUID, workspaceID: UUID?, tabID: UUID?) {
            self.sessionID = sessionID
            self.workspaceID = workspaceID
            self.tabID = tabID
        }

        public init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(CodingKeys.self)
            sessionID = try box.decode(UUID.self, forKey: .sessionID)
            workspaceID = try box.contains(.workspaceID) ? box.decode(UUID.self, forKey: .workspaceID) : nil
            tabID = try box.contains(.tabID) ? box.decode(UUID.self, forKey: .tabID) : nil
        }
    }

    public struct Target: Codable, Hashable, Sendable {
        public let windowID: Int
        public let workspaceID: UUID
        public let tabID: UUID
        public let sessionID: UUID
        public let appEpoch: UUID
        public let persistentBindingGeneration: UUID
        public let bindingTransitionGeneration: String

        enum CodingKeys: String, CodingKey, CaseIterable {
            case windowID = "window_id"
            case workspaceID = "workspace_id"
            case tabID = "tab_id"
            case sessionID = "session_id"
            case appEpoch = "app_epoch"
            case persistentBindingGeneration = "persistent_binding_generation"
            case bindingTransitionGeneration = "binding_transition_generation"
        }

        public init(
            windowID: Int, workspaceID: UUID, tabID: UUID, sessionID: UUID, appEpoch: UUID,
            persistentBindingGeneration: UUID, bindingTransitionGeneration: UInt64
        ) throws {
            guard windowID > 0, UInt64(windowID) <= 9_007_199_254_740_991 else {
                throw ValidationError.invalidRequest
            }
            self.windowID = windowID
            self.workspaceID = workspaceID
            self.tabID = tabID
            self.sessionID = sessionID
            self.appEpoch = appEpoch
            self.persistentBindingGeneration = persistentBindingGeneration
            self.bindingTransitionGeneration = String(bindingTransitionGeneration)
        }

        public init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(CodingKeys.self)
            let raw = try box.decode(String.self, forKey: .bindingTransitionGeneration)
            guard let generation = UInt64(raw), String(generation) == raw else {
                throw ValidationError.invalidRequest
            }
            try self.init(
                windowID: box.decode(Int.self, forKey: .windowID),
                workspaceID: box.decode(UUID.self, forKey: .workspaceID),
                tabID: box.decode(UUID.self, forKey: .tabID),
                sessionID: box.decode(UUID.self, forKey: .sessionID),
                appEpoch: box.decode(UUID.self, forKey: .appEpoch),
                persistentBindingGeneration: box.decode(UUID.self, forKey: .persistentBindingGeneration),
                bindingTransitionGeneration: generation
            )
        }
    }

    public enum SubmitWhen: String, Codable, Hashable, Sendable {
        case afterTurn = "after_turn"
    }

    public enum PendingTarget: Codable, Hashable, Sendable {
        case lookup(Lookup)
        case target(Target)

        public init(from decoder: any Decoder) throws {
            let raw = try decoder.container(keyedBy: AgentsMapWireKey.self)
            let keys = Set(raw.allKeys.map(\.stringValue))
            if keys.contains("window_id") || keys.contains("app_epoch")
                || keys.contains("persistent_binding_generation") || keys.contains("binding_transition_generation")
            {
                self = try .target(Target(from: decoder))
            } else {
                self = try .lookup(Lookup(from: decoder))
            }
        }

        public func encode(to encoder: any Encoder) throws {
            switch self {
            case let .lookup(lookup):
                try lookup.encode(to: encoder)
            case let .target(target):
                try target.encode(to: encoder)
            }
        }
    }

    public enum PendingInteractionKind: String, Codable, Hashable, Sendable {
        case question
        case approval
    }

    public struct PendingInteractionOption: Codable, Hashable, Sendable {
        public let id: String
        public let label: String
        public let description: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case id, label, description
        }

        public init(id: String, label: String, description: String? = nil) {
            self.id = id
            self.label = label
            self.description = description
        }

        public init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(CodingKeys.self)
            id = try box.decode(String.self, forKey: .id)
            label = try box.decode(String.self, forKey: .label)
            description = box.contains(.description) ? try box.decode(String?.self, forKey: .description) : nil
        }

        public func encode(to encoder: any Encoder) throws {
            var box = encoder.container(keyedBy: CodingKeys.self)
            try box.encode(id, forKey: .id)
            try box.encode(label, forKey: .label)
            try box.encode(description, forKey: .description)
        }
    }

    public struct PendingInteraction: Codable, Hashable, Sendable {
        public let id: UUID
        public let kind: PendingInteractionKind
        public let text: String
        public let freeText: Bool
        public let multiple: Bool
        public let options: [PendingInteractionOption]

        enum CodingKeys: String, CodingKey, CaseIterable {
            case id, kind, text
            case freeText = "free_text"
            case multiple, options
        }

        public init(
            id: UUID,
            kind: PendingInteractionKind,
            text: String,
            freeText: Bool,
            multiple: Bool,
            options: [PendingInteractionOption]
        ) {
            self.id = id
            self.kind = kind
            self.text = text
            self.freeText = freeText
            self.multiple = multiple
            self.options = options
        }

        public init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(CodingKeys.self)
            guard Set(box.allKeys) == Set(CodingKeys.allCases) else {
                throw ValidationError.invalidRequest
            }
            id = try box.decode(UUID.self, forKey: .id)
            kind = try box.decode(PendingInteractionKind.self, forKey: .kind)
            text = try box.decode(String.self, forKey: .text)
            freeText = try box.decode(Bool.self, forKey: .freeText)
            multiple = try box.decode(Bool.self, forKey: .multiple)
            options = try box.decode([PendingInteractionOption].self, forKey: .options)
        }
    }

    public enum RespondDecision: String, Codable, Hashable, Sendable {
        case accept
        case decline
        case cancel
    }

    public enum RespondAnswer: Codable, Hashable, Sendable {
        case question(options: [String], text: String?)
        case decision(RespondDecision)

        private enum Key: String, CodingKey, CaseIterable {
            case options, text, decision
        }

        private static let maximumOptionCount = 64

        public init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(Key.self)
            let keys = Set(box.allKeys)
            guard !keys.isEmpty else { throw ValidationError.invalidRequest }
            if box.contains(.decision) {
                guard keys == [.decision] else { throw ValidationError.invalidRequest }
                self = try .decision(box.decode(RespondDecision.self, forKey: .decision))
                return
            }
            guard keys.isSubset(of: [.options, .text]) else { throw ValidationError.invalidRequest }
            let options: [String] = if box.contains(.options) {
                try box.decode([String]?.self, forKey: .options) ?? []
            } else {
                []
            }
            let text: String? = if box.contains(.text) {
                try box.decode(String?.self, forKey: .text)
            } else {
                nil
            }
            guard options.count <= Self.maximumOptionCount else { throw ValidationError.invalidRequest }
            var totalBytes = 0
            for option in options {
                guard !option.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ValidationError.invalidRequest
                }
                totalBytes += option.utf8.count
            }
            if let text {
                totalBytes += text.utf8.count
            }
            let hasText = text.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
            guard totalBytes <= maximumTextBytes, !options.isEmpty || hasText else {
                throw ValidationError.invalidRequest
            }
            self = .question(options: options, text: text)
        }

        public func encode(to encoder: any Encoder) throws {
            var box = encoder.container(keyedBy: Key.self)
            switch self {
            case let .question(options, text):
                if !options.isEmpty || text == nil {
                    try box.encode(options, forKey: .options)
                }
                if let text {
                    try box.encode(text, forKey: .text)
                }
            case let .decision(decision):
                try box.encode(decision, forKey: .decision)
            }
        }
    }

    public enum Request: Hashable, Sendable {
        case resolve(Lookup)
        case pending(PendingTarget)
        case presence
        case controls(Target)
        case controlsV2(Target)
        case setControl(id: UUID, target: Target, expectedRevision: String, change: ControlChange)
        case submit(id: UUID, target: Target, text: String, when: SubmitWhen? = nil)
        case receipt(id: UUID, appEpoch: UUID)
        case respond(id: UUID, target: Target, interactionID: UUID, answer: RespondAnswer)
        case stop(id: UUID, target: Target, turnID: UUID)
        case create(id: UUID, workspaceID: UUID, text: String)

        package var isReceipt: Bool {
            if case .receipt = self { return true }
            return false
        }

        package var requiresBearerToken: Bool {
            switch self {
            case .respond, .stop, .create, .controls, .controlsV2, .presence, .setControl: true
            case .resolve, .pending, .submit, .receipt: false
            }
        }
    }

    public enum Document: Codable, Hashable, Sendable {
        case request(Request, bearerToken: String?)
        case revoke(bearerToken: String)
        case connect(id: UUID)

        package var replySeconds: Int {
            if case .connect = self { return 150 }
            if case let .request(.setControl(_, _, _, change), _) = self, change != .computerUse(false) {
                return 150
            }
            return 35
        }

        private enum Operation: String, Codable {
            case resolve, pending, submit, receipt, revoke, respond, stop, create, connect, controls
            case controlsV2 = "controls_v2"
            case setModel = "set_model"
            case setNextModel = "set_next_model"
            case setComputerUse = "set_computer_use"
            case presence

            var version: Int {
                self == .controlsV2 || self == .setNextModel ? 2 : 1
            }
        }

        private enum Key: String, CodingKey, CaseIterable {
            case version, op, target, text, when, answer, enabled
            case expectedRevision = "expected_revision"
            case modelID = "model_id"
            case requestID = "request_id"
            case appEpoch = "app_epoch"
            case bearerToken = "bearer_token"
            case interactionID = "interaction_id"
            case turnID = "turn_id"
            case workspaceID = "workspace_id"
        }

        package var refusalAcceptanceUnknown: Bool {
            if case .request(.receipt, _) = self { return true }
            return false
        }

        public static func decodeDocument(_ data: Data) throws -> Self {
            guard data.count <= maximumRequestBytes, String(data: data, encoding: .utf8) != nil else {
                throw ValidationError.invalidRequest
            }
            return try JSONDecoder().decode(Self.self, from: data)
        }

        public init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(Key.self)
            let version = try box.decode(Int.self, forKey: .version)
            guard version == 1 || version == 2 else { throw ValidationError.unsupportedVersion }
            let operation = try box.decode(Operation.self, forKey: .op)
            guard version == operation.version else {
                throw version == 1 ? ValidationError.invalidRequest : ValidationError.unsupportedVersion
            }
            let bearerToken: String? = if box.contains(.bearerToken) {
                try box.decode(String.self, forKey: .bearerToken)
            } else {
                nil
            }
            let allKeys = Set(box.allKeys)
            let keys = allKeys.subtracting([.bearerToken])
            switch operation {
            case .controls, .controlsV2:
                guard keys == [.version, .op, .target], let bearerToken else { throw ValidationError.invalidRequest }
                let target = try box.decode(Target.self, forKey: .target)
                self = .request(operation == .controlsV2 ? .controlsV2(target) : .controls(target), bearerToken: bearerToken)
            case .presence:
                guard keys == [.version, .op], let bearerToken else { throw ValidationError.invalidRequest }
                self = .request(.presence, bearerToken: bearerToken)
            case .setModel, .setNextModel, .setComputerUse:
                let revision = try box.decode(String.self, forKey: .expectedRevision)
                guard let bearerToken, !revision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ValidationError.invalidRequest
                }
                let fields = keys.subtracting([.version, .op, .target, .requestID, .expectedRevision])
                let change: ControlChange
                switch operation {
                case .setModel where fields == [.modelID], .setNextModel where fields == [.turnID, .modelID]:
                    let model = try box.decode(String.self, forKey: .modelID)
                    guard Controls.validModelID(model) else { throw ValidationError.invalidRequest }
                    if operation == .setNextModel {
                        change = try .nextModel(turnID: box.decode(UUID.self, forKey: .turnID), modelID: model)
                    } else {
                        change = .model(model)
                    }
                case .setComputerUse where fields == [.enabled]:
                    change = try .computerUse(box.decode(Bool.self, forKey: .enabled))
                default:
                    throw ValidationError.invalidRequest
                }
                self = try .request(
                    .setControl(
                        id: box.decode(UUID.self, forKey: .requestID), target: box.decode(Target.self, forKey: .target),
                        expectedRevision: revision, change: change
                    ), bearerToken: bearerToken
                )
            case .resolve:
                guard keys == [.version, .op, .target] else { throw ValidationError.invalidRequest }
                self = try .request(.resolve(box.decode(Lookup.self, forKey: .target)), bearerToken: bearerToken)
            case .pending:
                guard keys == [.version, .op, .target] else { throw ValidationError.invalidRequest }
                self = try .request(.pending(box.decode(PendingTarget.self, forKey: .target)), bearerToken: bearerToken)
            case .submit:
                guard keys.subtracting([.when]) == [.version, .op, .requestID, .target, .text] else {
                    throw ValidationError.invalidRequest
                }
                let when: SubmitWhen? = if box.contains(.when) {
                    try box.decode(SubmitWhen.self, forKey: .when)
                } else {
                    nil
                }
                let text = try box.decode(String.self, forKey: .text)
                guard text.utf8.count <= maximumTextBytes,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else {
                    throw ValidationError.invalidRequest
                }
                self = try .request(
                    .submit(
                        id: box.decode(UUID.self, forKey: .requestID),
                        target: box.decode(Target.self, forKey: .target),
                        text: text,
                        when: when
                    ),
                    bearerToken: bearerToken
                )
            case .receipt:
                guard keys == [.version, .op, .requestID, .appEpoch] else {
                    throw ValidationError.invalidRequest
                }
                self = try .request(
                    .receipt(
                        id: box.decode(UUID.self, forKey: .requestID),
                        appEpoch: box.decode(UUID.self, forKey: .appEpoch)
                    ),
                    bearerToken: bearerToken
                )
            case .connect:
                guard allKeys == [.version, .op, .requestID] else { throw ValidationError.invalidRequest }
                self = try .connect(id: box.decode(UUID.self, forKey: .requestID))
            case .revoke:
                guard allKeys == [.version, .op, .bearerToken], let bearerToken else {
                    throw ValidationError.invalidRequest
                }
                self = .revoke(bearerToken: bearerToken)
            case .respond:
                guard keys == [.version, .op, .requestID, .target, .interactionID, .answer] else {
                    throw ValidationError.invalidRequest
                }
                self = try .request(
                    .respond(
                        id: box.decode(UUID.self, forKey: .requestID),
                        target: box.decode(Target.self, forKey: .target),
                        interactionID: box.decode(UUID.self, forKey: .interactionID),
                        answer: box.decode(RespondAnswer.self, forKey: .answer)
                    ),
                    bearerToken: bearerToken
                )
            case .stop:
                guard keys == [.version, .op, .requestID, .target, .turnID] else {
                    throw ValidationError.invalidRequest
                }
                self = try .request(
                    .stop(
                        id: box.decode(UUID.self, forKey: .requestID),
                        target: box.decode(Target.self, forKey: .target),
                        turnID: box.decode(UUID.self, forKey: .turnID)
                    ),
                    bearerToken: bearerToken
                )
            case .create:
                guard keys == [.version, .op, .requestID, .workspaceID, .text] else {
                    throw ValidationError.invalidRequest
                }
                let text = try box.decode(String.self, forKey: .text)
                guard text.utf8.count <= maximumTextBytes,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else {
                    throw ValidationError.invalidRequest
                }
                self = try .request(
                    .create(
                        id: box.decode(UUID.self, forKey: .requestID),
                        workspaceID: box.decode(UUID.self, forKey: .workspaceID),
                        text: text
                    ),
                    bearerToken: bearerToken
                )
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var box = encoder.container(keyedBy: Key.self)
            let operation: Operation
            switch self {
            case let .request(request, bearerToken):
                switch request {
                case .presence:
                    operation = .presence
                case let .controls(target):
                    operation = .controls
                    try box.encode(target, forKey: .target)
                case let .controlsV2(target):
                    operation = .controlsV2
                    try box.encode(target, forKey: .target)
                case let .setControl(id, target, revision, change):
                    try box.encode(id, forKey: .requestID)
                    try box.encode(target, forKey: .target)
                    try box.encode(revision, forKey: .expectedRevision)
                    switch change {
                    case let .model(model):
                        operation = .setModel
                        try box.encode(model, forKey: .modelID)
                    case let .nextModel(turnID, model):
                        operation = .setNextModel
                        try box.encode(turnID, forKey: .turnID)
                        try box.encode(model, forKey: .modelID)
                    case let .computerUse(enabled):
                        operation = .setComputerUse
                        try box.encode(enabled, forKey: .enabled)
                    }
                case let .resolve(target):
                    operation = .resolve
                    try box.encode(target, forKey: .target)
                case let .pending(target):
                    operation = .pending
                    try box.encode(target, forKey: .target)
                case let .submit(id, target, text, when):
                    operation = .submit
                    try box.encode(id, forKey: .requestID)
                    try box.encode(target, forKey: .target)
                    try box.encode(text, forKey: .text)
                    if let when {
                        try box.encode(when, forKey: .when)
                    }
                case let .receipt(id, epoch):
                    operation = .receipt
                    try box.encode(id, forKey: .requestID)
                    try box.encode(epoch, forKey: .appEpoch)
                case let .respond(id, target, interactionID, answer):
                    operation = .respond
                    try box.encode(id, forKey: .requestID)
                    try box.encode(target, forKey: .target)
                    try box.encode(interactionID, forKey: .interactionID)
                    try box.encode(answer, forKey: .answer)
                case let .stop(id, target, turnID):
                    operation = .stop
                    try box.encode(id, forKey: .requestID)
                    try box.encode(target, forKey: .target)
                    try box.encode(turnID, forKey: .turnID)
                case let .create(id, workspaceID, text):
                    operation = .create
                    try box.encode(id, forKey: .requestID)
                    try box.encode(workspaceID, forKey: .workspaceID)
                    try box.encode(text, forKey: .text)
                }
                guard operation.version == 1 || bearerToken != nil else { throw ValidationError.invalidRequest }
                try box.encodeIfPresent(bearerToken, forKey: .bearerToken)
            case let .connect(id):
                operation = .connect
                try box.encode(id, forKey: .requestID)
            case let .revoke(bearerToken):
                operation = .revoke
                try box.encode(bearerToken, forKey: .bearerToken)
            }
            try box.encode(operation.version, forKey: .version)
            try box.encode(operation, forKey: .op)
        }
    }
}

/// Additive wire channel; the Agents Map v1 request decoder remains unchanged.
public enum ExternalClientSend {
    public static let method = "repoprompt/external-client/send"
    public static let clientName = "RepoPrompt External Client CLI"
    public static let maximumLabelBytes = 128
    public static let maximumContextBytes = 2 * 1024
    public typealias Response = AgentsMapDirectSend.Response

    public static func isValidLabel(_ label: String) -> Bool {
        label.utf8.count <= maximumLabelBytes
            && !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !label.unicodeScalars.contains { scalar in
                let value = scalar.value
                return value <= 0x1F || (0x7F ... 0x9F).contains(value)
                    || CharacterSet.newlines.contains(scalar)
                    || value == 0x061C || value == 0x200E || value == 0x200F
                    || (0x202A ... 0x202E).contains(value) || (0x2066 ... 0x2069).contains(value)
            }
    }

    public static func isValidContext(_ context: String) -> Bool {
        context.utf8.count <= maximumContextBytes
            && !context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && context.unicodeScalars.allSatisfy { scalar in
                let value = scalar.value
                return value == 9 || value == 10 || value == 13 || (0x20 ... 0xD7FF).contains(value)
                    || (0xE000 ... 0xFFFD).contains(value) || (0x10000 ... 0x10FFFF).contains(value)
            }
    }

    public enum Request: Codable, Hashable, Sendable {
        case resolve(AgentsMapDirectSend.Lookup)
        case submit(id: UUID, target: AgentsMapDirectSend.Target, message: String, clientLabel: String?, context: String?)
        case receipt(id: UUID, appEpoch: UUID)

        private enum Key: String, CodingKey, CaseIterable {
            case version, op, target, message, context
            case requestID = "request_id"
            case appEpoch = "app_epoch"
            case clientLabel = "client_label"
        }

        public static func decodeDocument(_ data: Data) throws -> Self {
            guard data.count <= AgentsMapDirectSend.maximumRequestBytes, String(data: data, encoding: .utf8) != nil else {
                throw AgentsMapDirectSend.ValidationError.invalidRequest
            }
            return try JSONDecoder().decode(Self.self, from: data)
        }

        public init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(Key.self)
            guard try box.decode(Int.self, forKey: .version) == 1 else {
                throw AgentsMapDirectSend.ValidationError.unsupportedVersion
            }
            let keys = Set(box.allKeys)
            switch try box.decode(String.self, forKey: .op) {
            case "resolve" where keys == [.version, .op, .target]:
                self = try .resolve(box.decode(AgentsMapDirectSend.Lookup.self, forKey: .target))
            case "receipt" where keys == [.version, .op, .requestID, .appEpoch]:
                self = try .receipt(id: box.decode(UUID.self, forKey: .requestID), appEpoch: box.decode(UUID.self, forKey: .appEpoch))
            case "submit" where keys.subtracting([.clientLabel, .context]) == [.version, .op, .requestID, .target, .message]:
                let message = try box.decode(String.self, forKey: .message)
                let label = try box.contains(.clientLabel) ? box.decode(String.self, forKey: .clientLabel) : nil
                let context = try box.contains(.context) ? box.decode(String.self, forKey: .context) : nil
                guard message.utf8.count <= AgentsMapDirectSend.maximumTextBytes,
                      !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      label.map(ExternalClientSend.isValidLabel) != false,
                      context.map(ExternalClientSend.isValidContext) != false
                else {
                    throw AgentsMapDirectSend.ValidationError.invalidRequest
                }
                self = try .submit(id: box.decode(UUID.self, forKey: .requestID), target: box.decode(AgentsMapDirectSend.Target.self, forKey: .target), message: message, clientLabel: label, context: context)
            default:
                throw AgentsMapDirectSend.ValidationError.invalidRequest
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var box = encoder.container(keyedBy: Key.self)
            try box.encode(1, forKey: .version)
            switch self {
            case let .resolve(lookup):
                try box.encode("resolve", forKey: .op)
                try box.encode(lookup, forKey: .target)
            case let .receipt(id, epoch):
                try box.encode("receipt", forKey: .op)
                try box.encode(id, forKey: .requestID)
                try box.encode(epoch, forKey: .appEpoch)
            case let .submit(id, target, message, label, context):
                try box.encode("submit", forKey: .op)
                try box.encode(id, forKey: .requestID)
                try box.encode(target, forKey: .target)
                try box.encode(message, forKey: .message)
                try box.encodeIfPresent(label, forKey: .clientLabel)
                try box.encodeIfPresent(context, forKey: .context)
            }
        }

        /// Shared response identity; never used to decode generic submissions.
        public var legacyIdentity: AgentsMapDirectSend.Request {
            switch self {
            case let .resolve(lookup): .resolve(lookup)
            case let .receipt(id, epoch): .receipt(id: id, appEpoch: epoch)
            case let .submit(id, target, message, _, _): .submit(id: id, target: target, text: message)
            }
        }
    }
}

private struct AgentsMapWireKey: CodingKey {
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

extension Decoder {
    func strictContainer<Key: CodingKey & CaseIterable>(_: Key.Type, allowing extraKeys: [String] = []) throws -> KeyedDecodingContainer<Key> {
        let raw = try container(keyedBy: AgentsMapWireKey.self)
        let allowed = Set(Key.allCases.map(\.stringValue)).union(extraKeys)
        guard raw.allKeys.allSatisfy({ allowed.contains($0.stringValue) }) else {
            throw AgentsMapDirectSend.ValidationError.invalidRequest
        }
        return try container(keyedBy: Key.self)
    }
}

public extension AgentsMapDirectSend {
    enum Status: String, Codable, Hashable, Sendable {
        case ready, revoked, waiting, none, sent, queued, stopped, busy, error, controls, accepted
        case needsApproval = "needs_approval"
        case closedOrMissing = "closed_or_missing"

        package var isControlFailure: Bool {
            self == .error || self == .busy || self == .closedOrMissing || self == .needsApproval
        }
    }

    struct Reason: Codable, Hashable, Sendable {
        public enum Code: String, Codable, Hashable, Sendable {
            case declined
            case confirmationExpired = "confirmation_expired"
            case confirmationOpen = "confirmation_open"
            case protectedPrompt = "protected_prompt"
            case manualApprovalRequired = "manual_approval_required"
            case interactionGone = "interaction_gone"
            case interactionChanged = "interaction_changed"
            case turnChanged = "turn_changed"
            case notRunning = "not_running"
            case providerReview = "provider_review"
            case connectionApprovalRequired = "connection_approval_required"
            case targetUnavailable = "target_unavailable"
            case targetChanged = "target_changed"
            case ambiguousTarget = "ambiguous_target"
            case targetNotResident = "target_not_resident"
            case workspaceNotActive = "workspace_not_active"
            case workspaceAmbiguous = "workspace_ambiguous"
            case workspaceUnavailable = "workspace_unavailable"
            case approvalUnavailable = "approval_unavailable"
            case windowOpenUnconfirmed = "window_open_unconfirmed"
            case modelUnavailable = "model_unavailable"
            case windowToolsDisabled = "window_tools_disabled"
            case epochMismatch = "epoch_mismatch"
            case notSendable = "not_sendable"
            case ledgerFull = "ledger_full"
            case unauthorized
            case invalidBearerToken = "invalid_bearer_token"
            case invalidRequest = "invalid_request"
            case unsupportedVersion = "unsupported_version"
            case appUnavailable = "app_unavailable"
            case connectionDenied = "connection_denied"
            case unsupportedMethod = "unsupported_method"
            case transportNotSent = "transport_not_sent"
            case keyConflict = "key_conflict"
            case inProgress = "in_progress"
            case receiptUnavailable = "receipt_unavailable"
            case persistenceFailed = "persistence_failed"
            case dispatchFailed = "dispatch_failed"
            case outcomeUnknown = "outcome_unknown"
        }

        public let code: Code
        public let acceptanceUnknown: Bool

        enum CodingKeys: String, CodingKey, CaseIterable {
            case code
            case acceptanceUnknown = "acceptance_unknown"
        }

        public init(_ code: Code, acceptanceUnknown: Bool = false) {
            self.code = code
            self.acceptanceUnknown = acceptanceUnknown
        }

        public init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(CodingKeys.self)
            code = try box.decode(Code.self, forKey: .code)
            acceptanceUnknown = try box.decode(Bool.self, forKey: .acceptanceUnknown)
        }
    }

    struct ConnectPayload: Codable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let version: Int
        let token: String
        let tokenID: String
        let connectedAt: String
        public var description: String {
            "<redacted>"
        }

        public var debugDescription: String {
            description
        }

        enum CodingKeys: String, CodingKey, CaseIterable {
            case version, token
            case tokenID = "token_id"
            case connectedAt = "connected_at"
        }

        package init(token: String, tokenID: String, connectedAt: String) {
            version = 1
            self.token = token
            self.tokenID = tokenID
            self.connectedAt = connectedAt
        }

        public init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(CodingKeys.self)
            guard try box.decode(Int.self, forKey: .version) == 1 else { throw ValidationError.unsupportedVersion }
            try self.init(token: box.decode(String.self, forKey: .token), tokenID: box.decode(String.self, forKey: .tokenID), connectedAt: box.decode(String.self, forKey: .connectedAt))
        }
    }

    enum Response: Codable, Hashable, Sendable {
        case connect(id: UUID?, connection: ConnectPayload?, reason: Reason?)
        case creation(ExternalSessionCreation.Result)

        private static func connectStatus(_ reason: Reason?) -> String {
            switch reason?.code {
            case nil: "connected"
            case .declined: "declined"
            case .confirmationExpired: "expired"
            case .confirmationOpen: "busy"
            default: "error"
            }
        }

        case resolve(status: Status, target: Target?, reason: Reason?)
        case presence(Presence?)
        case controls(status: Status, target: Target?, controls: Controls?, reason: Reason?)
        case controlsV2(status: Status, target: Target?, controls: ControlsV2?, reason: Reason?)
        case pending(status: Status, target: Target?, interaction: PendingInteraction?, reason: Reason?)
        case receipt(
            id: UUID?, status: Status, accepted: Bool, persisted: Bool, dispatched: Bool,
            transcriptItemID: String?, target: Target?, reason: Reason?
        )

        private enum Key: String, CodingKey, CaseIterable {
            case version, status, target, reason, interaction, accepted, persisted, dispatched, connection, controls, presence
            case requestID = "request_id"
            case transcriptItemID = "transcript_item_id"
        }

        private static let receiptKeys: Set<Key> = [
            .version, .requestID, .status, .accepted, .persisted, .dispatched, .transcriptItemID, .target, .reason
        ]

        public init(from decoder: any Decoder) throws {
            let raw = try decoder.container(keyedBy: AgentsMapWireKey.self)
            if raw.contains(AgentsMapWireKey(stringValue: "op")) {
                _ = try decoder.strictContainer(ExternalSessionCreation.Result.CodingKeys.self)
                let result = try ExternalSessionCreation.Result(from: decoder)
                guard result.op == "create_session", result.version == 1 else { throw ValidationError.invalidRequest }
                self = .creation(result)
                return
            }
            let box = try decoder.strictContainer(Key.self)
            let version = try box.decode(Int.self, forKey: .version)
            let keys = Set(box.allKeys)
            if version == 2 {
                let status = try box.decode(Status.self, forKey: .status)
                if status == .controls, keys == [.version, .status, .target, .controls] {
                    self = try .controlsV2(
                        status: status, target: box.decode(Target.self, forKey: .target),
                        controls: box.decode(ControlsV2.self, forKey: .controls), reason: nil
                    )
                } else if status.isControlFailure, keys == [.version, .status, .reason] {
                    self = try .controlsV2(status: status, target: nil, controls: nil, reason: box.decode(Reason.self, forKey: .reason))
                } else {
                    throw ValidationError.invalidRequest
                }
                return
            }
            guard version == 1 else { throw ValidationError.unsupportedVersion }
            if try box.decode(String.self, forKey: .status) == "presence" {
                guard keys.subtracting([.presence]) == [.version, .status] else { throw ValidationError.invalidRequest }
                self = try .presence(box.contains(.presence) ? box.decode(Presence.self, forKey: .presence) : nil)
                return
            }
            let reason = try box.decode(Reason?.self, forKey: .reason)
            if box.contains(.connection) {
                let id = try box.decode(UUID?.self, forKey: .requestID)
                let payload = try box.decode(ConnectPayload?.self, forKey: .connection)
                let status = Self.connectStatus(reason)
                guard keys == [.version, .requestID, .status, .connection, .reason],
                      try box.decode(String.self, forKey: .status) == status,
                      (payload != nil) == (reason == nil), status == "error" || (id != nil && reason?.acceptanceUnknown != true)
                else { throw ValidationError.invalidRequest }
                self = .connect(id: id, connection: payload, reason: reason)
                return
            }
            let status = try box.decode(Status.self, forKey: .status)
            let target = try box.decode(Target?.self, forKey: .target)
            if box.contains(.controls) {
                let controls = try box.decode(Controls?.self, forKey: .controls)
                guard keys == [.version, .status, .target, .controls, .reason],
                      status == .controls || status.isControlFailure,
                      (status == .controls) == (controls != nil), (controls != nil) == (target != nil),
                      (controls != nil) == (reason == nil)
                else { throw ValidationError.invalidRequest }
                self = .controls(status: status, target: target, controls: controls, reason: reason)
                return
            }
            guard status != .controls, status != .accepted || box.contains(.requestID) else {
                throw ValidationError.invalidRequest
            }
            if box.contains(.requestID) {
                guard keys == Self.receiptKeys,
                      status != .ready, status != .revoked, status != .waiting, status != .none
                else {
                    throw ValidationError.invalidRequest
                }
                self = try .receipt(
                    id: box.decode(UUID?.self, forKey: .requestID), status: status,
                    accepted: box.decode(Bool.self, forKey: .accepted),
                    persisted: box.decode(Bool.self, forKey: .persisted),
                    dispatched: box.decode(Bool.self, forKey: .dispatched),
                    transcriptItemID: box.decode(String?.self, forKey: .transcriptItemID),
                    target: target, reason: reason
                )
                if status == .accepted {
                    guard case .receipt(_?, .accepted, true, false, false, nil, _?, nil) = self else {
                        throw ValidationError.invalidRequest
                    }
                }
            } else if box.contains(.interaction) {
                let interaction = try box.decode(PendingInteraction?.self, forKey: .interaction)
                guard keys == [.version, .status, .target, .interaction, .reason],
                      status != .ready, status != .revoked, status != .sent, status != .queued, status != .stopped,
                      (status == .waiting) == (interaction != nil),
                      (status != .waiting && status != .none) || (target != nil && reason == nil)
                else {
                    throw ValidationError.invalidRequest
                }
                self = .pending(status: status, target: target, interaction: interaction, reason: reason)
            } else {
                guard keys == [.version, .status, .target, .reason],
                      status != .sent, status != .queued, status != .waiting, status != .none, status != .stopped,
                      (status == .ready) == (target != nil)
                else {
                    throw ValidationError.invalidRequest
                }
                self = .resolve(status: status, target: target, reason: reason)
            }
        }

        public func encode(to encoder: any Encoder) throws {
            if case let .creation(result) = self {
                try result.encode(to: encoder)
                return
            }
            var box = encoder.container(keyedBy: Key.self)
            let version = if case .controlsV2 = self { 2 } else { 1 }
            try box.encode(version, forKey: .version)
            switch self {
            case .creation: return
            case let .controlsV2(status, target, controls, reason):
                try box.encode(status, forKey: .status)
                if status == .controls, let target, let controls, reason == nil {
                    try box.encode(target, forKey: .target)
                    try box.encode(controls, forKey: .controls)
                } else if status.isControlFailure, let reason, target == nil, controls == nil {
                    try box.encode(reason, forKey: .reason)
                } else {
                    throw ValidationError.invalidRequest
                }
            case let .connect(id, payload, reason):
                try box.encode(id, forKey: .requestID)
                try box.encode(Self.connectStatus(reason), forKey: .status)
                try box.encode(payload, forKey: .connection)
                try box.encode(reason, forKey: .reason)
            case let .resolve(status, target, reason):
                try box.encode(status, forKey: .status)
                try box.encode(target, forKey: .target)
                try box.encode(reason, forKey: .reason)
            case let .presence(value):
                try box.encode("presence", forKey: .status)
                try box.encodeIfPresent(value, forKey: .presence)
            case let .controls(status, target, controls, reason):
                try box.encode(status, forKey: .status)
                try box.encode(target, forKey: .target)
                try box.encode(controls, forKey: .controls)
                try box.encode(reason, forKey: .reason)
            case let .pending(status, target, interaction, reason):
                try box.encode(status, forKey: .status)
                try box.encode(target, forKey: .target)
                try box.encode(interaction, forKey: .interaction)
                try box.encode(reason, forKey: .reason)
            case let .receipt(id, status, accepted, persisted, dispatched, transcriptItemID, target, reason):
                try box.encode(id, forKey: .requestID)
                try box.encode(status, forKey: .status)
                try box.encode(accepted, forKey: .accepted)
                try box.encode(persisted, forKey: .persisted)
                try box.encode(dispatched, forKey: .dispatched)
                try box.encode(transcriptItemID, forKey: .transcriptItemID)
                try box.encode(target, forKey: .target)
                try box.encode(reason, forKey: .reason)
            }
        }
    }
}
