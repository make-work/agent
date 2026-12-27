import Foundation

enum ChatSessionError: Error {
    case emptySession
    case invalidFilename(String)
    case decodingFailed(DecodingError)
    case loadFailed(Error)

    var localizedDescription: String {
        switch self {
        case .emptySession:
            "Cannot save an empty chat session"
        case let .invalidFilename(name):
            "Invalid chat session filename: \(name)"
        case let .decodingFailed(error):
            "Failed to decode chat session: \(error.localizedDescription)"
        case let .loadFailed(error):
            "Failed to load chat session: \(error.localizedDescription)"
        }
    }
}

enum OracleExecutionAuthority: String, Codable {
    case frozen
}

struct ChatSession: Codable, Identifiable, Equatable {
    let id: UUID
    var workspaceID: UUID?
    var composeTabID: UUID?
    var agentModeSessionID: UUID?
    var agentModeRunID: UUID?
    var oracleGroupID: UUID?
    var oracleLaneIndex: Int?
    var oracleGroupSize: Int?
    var oracleModelRaw: String?
    /// These controls can change in the catalog before an autosave is even requested.
    /// Keep the original values across failed writes, outside CodingKeys.
    struct Controls: Equatable {
        let name: String
        let model: String?
        let preset: UUID?
    }

    private(set) var originalControls: Controls?
    var name: String {
        willSet { if name != newValue { captureControls() } }
    }

    var savedAt: Date
    var fileURL: URL?
    var messages: [StoredMessage]
    /// Optional lightweight message count for sessions where `messages` is unloaded.
    /// When nil, callers should use `messages.count`.
    var messageCount: Int?
    var selectedFilePaths: [String]
    var selectedPromptIDs: [UUID]

    /// NEW: The user's selected AI model at the time of saving.
    var preferredAIModel: String? {
        willSet { if preferredAIModel != newValue { captureControls() } }
    }

    /// NEW: The selected Chat Preset for this session
    var selectedChatPresetID: UUID? {
        willSet { if selectedChatPresetID != newValue { captureControls() } }
    }

    var oracleExecutionAuthority: OracleExecutionAuthority?
    /// Exact standalone receipts that do not yet have a durable assistant reply.
    var pendingStandaloneOracleTurnIDs: [UUID]?

    /// Human-readable short identifier combining name slug and UUID prefix
    var shortID: String

    /// Creates a short ID from name and UUID
    static func makeShortID(name: String, uuid: UUID) -> String {
        let slug = name.slugify(maxLength: 24)
        let uuidPrefix = uuid.uuidString.prefix(6)
        return "\(slug)-\(uuidPrefix)"
    }

    init(
        id: UUID = UUID(),
        workspaceID: UUID? = nil,
        composeTabID: UUID? = nil,
        agentModeSessionID: UUID? = nil,
        agentModeRunID: UUID? = nil,
        oracleGroupID: UUID? = nil,
        oracleLaneIndex: Int? = nil,
        oracleGroupSize: Int? = nil,
        oracleModelRaw: String? = nil,
        name: String = "Untitled",
        savedAt: Date = Date(),
        fileURL: URL? = nil,
        messages: [StoredMessage] = [],
        selectedFilePaths: [String] = [],
        selectedPromptIDs: [UUID] = [],
        // NEW:
        preferredAIModel: String? = nil,
        selectedChatPresetID: UUID? = nil,
        oracleExecutionAuthority: OracleExecutionAuthority? = nil,
        pendingStandaloneOracleTurnIDs: [UUID]? = nil,
        messageCount: Int? = nil,
        shortID: String? = nil
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.composeTabID = composeTabID
        self.agentModeSessionID = agentModeSessionID
        self.agentModeRunID = agentModeRunID
        self.oracleGroupID = oracleGroupID
        self.oracleLaneIndex = oracleLaneIndex
        self.oracleGroupSize = oracleGroupSize
        self.oracleModelRaw = oracleModelRaw
        self.name = name
        self.savedAt = savedAt
        self.fileURL = fileURL
        self.messages = messages
        self.messageCount = messageCount
        self.selectedFilePaths = selectedFilePaths
        self.selectedPromptIDs = selectedPromptIDs
        self.preferredAIModel = preferredAIModel
        self.selectedChatPresetID = selectedChatPresetID
        self.oracleExecutionAuthority = oracleExecutionAuthority
        self.pendingStandaloneOracleTurnIDs = pendingStandaloneOracleTurnIDs
        self.shortID = shortID ?? Self.makeShortID(name: name, uuid: id)
    }

    enum CodingKeys: String, CodingKey {
        case id
        case workspaceID
        case composeTabID
        case agentModeSessionID
        case agentModeRunID
        case oracleGroupID
        case oracleLaneIndex
        case oracleGroupSize
        case oracleModelRaw
        case name
        case savedAt
        case fileURL
        case messages
        case messageCount
        case selectedFilePaths
        case selectedPromptIDs
        case preferredAIModel // NEW
        case selectedChatPresetID // NEW
        case oracleExecutionAuthority
        case pendingStandaloneOracleTurnIDs
        case shortID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        id = try container.decode(UUID.self, forKey: .id)
        workspaceID = try container.decodeIfPresent(UUID.self, forKey: .workspaceID)
        composeTabID = try container.decodeIfPresent(UUID.self, forKey: .composeTabID)
        agentModeSessionID = try container.decodeIfPresent(UUID.self, forKey: .agentModeSessionID)
        agentModeRunID = try container.decodeIfPresent(UUID.self, forKey: .agentModeRunID)
        oracleGroupID = try container.decodeIfPresent(UUID.self, forKey: .oracleGroupID)
        oracleLaneIndex = try container.decodeIfPresent(Int.self, forKey: .oracleLaneIndex)
        oracleGroupSize = try container.decodeIfPresent(Int.self, forKey: .oracleGroupSize)
        oracleModelRaw = try container.decodeIfPresent(String.self, forKey: .oracleModelRaw)
        name = try container.decode(String.self, forKey: .name)
        savedAt = try container.decode(Date.self, forKey: .savedAt)
        fileURL = try container.decodeIfPresent(URL.self, forKey: .fileURL)
        messages = try container.decode([StoredMessage].self, forKey: .messages)
        messageCount = try container.decodeIfPresent(Int.self, forKey: .messageCount)
        selectedFilePaths = try container.decodeIfPresent([String].self, forKey: .selectedFilePaths) ?? []
        selectedPromptIDs = try container.decodeIfPresent([UUID].self, forKey: .selectedPromptIDs) ?? []
        preferredAIModel = try container.decodeIfPresent(String.self, forKey: .preferredAIModel)
        selectedChatPresetID = try container.decodeIfPresent(UUID.self, forKey: .selectedChatPresetID)
        oracleExecutionAuthority = try container.decodeIfPresent(
            OracleExecutionAuthority.self,
            forKey: .oracleExecutionAuthority
        )
        pendingStandaloneOracleTurnIDs = try container.decodeIfPresent([UUID].self, forKey: .pendingStandaloneOracleTurnIDs)

        // Handle backward compatibility for shortID
        if let decodedShortID = try container.decodeIfPresent(String.self, forKey: .shortID) {
            shortID = decodedShortID
        } else {
            // Generate shortID for sessions that don't have one
            shortID = Self.makeShortID(name: name, uuid: id)
        }
    }

    /// Coalesces whitespace and falls back to "Untitled Chat" when empty.
    static func validatedName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let collapsed = trimmed
            .replacingOccurrences(
                of: #"\s+"#,
                with: " ",
                options: .regularExpression
            )
        return collapsed.isEmpty ? "Untitled Chat" : collapsed
    }

    /// Default names assigned before a chat has a real title (`validatedName` fallback, the
    /// compose "New Chat" default, and the memberwise-init default). Compared case-insensitively.
    private static let placeholderNames: Set = ["untitled", "untitled chat", "new chat"]

    /// Whether `name` is empty or one of the placeholder defaults, so it carries no identifying
    /// information for the user (e.g. in notifications or when naming a compose tab).
    static func isPlaceholderName(_ name: String?) -> Bool {
        displayableName(name) == nil
    }

    /// Whitespace-collapsed `name`, or `nil` when it is empty or a placeholder default.
    static func displayableName(_ name: String?) -> String? {
        guard let name else { return nil }
        let collapsed = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty, !placeholderNames.contains(collapsed.lowercased()) else { return nil }
        return collapsed
    }
}

extension ChatSession {
    private mutating func captureControls() {
        if originalControls == nil { originalControls = Controls(name: name, model: preferredAIModel, preset: selectedChatPresetID) }
    }

    /// Live control changes can be queued before the catalog sees the preceding save.
    /// Compare them with that submission, leaving name and ownership observations intact.
    mutating func observeSubmittedControls(_ submitted: ChatSession) {
        selectedFilePaths = submitted.selectedFilePaths
        selectedPromptIDs = submitted.selectedPromptIDs
        preferredAIModel = submitted.preferredAIModel
        selectedChatPresetID = submitted.selectedChatPresetID
        if let originalControls {
            self.originalControls = Controls(name: originalControls.name, model: preferredAIModel, preset: selectedChatPresetID)
        }
    }

    mutating func markSaved() {
        savedAt = Date()
        originalControls = nil
    }

    /// These catalog fields can change independently while a transcript is being saved.
    mutating func copyNameAndOwnership(from session: ChatSession, changedSince base: ChatSession) {
        if session.name != base.name { name = session.name }
        if session.composeTabID != base.composeTabID { composeTabID = session.composeTabID }
        if session.agentModeSessionID != base.agentModeSessionID { agentModeSessionID = session.agentModeSessionID }
        if session.agentModeRunID != base.agentModeRunID { agentModeRunID = session.agentModeRunID }
    }

    /// Only an ordinary workspace chat may follow a reassignment to another known tab.
    func canContinueHistory(of base: ChatSession, in workspace: WorkspaceModel, assignedTab: UUID? = nil) -> Bool {
        guard id == base.id, workspaceID == base.workspaceID, workspaceID == workspace.id,
              agentModeSessionID == base.agentModeSessionID, agentModeRunID == base.agentModeRunID,
              oracleGroupID == base.oracleGroupID, oracleLaneIndex == base.oracleLaneIndex,
              oracleExecutionAuthority == base.oracleExecutionAuthority, pendingStandaloneOracleTurnIDs == base.pendingStandaloneOracleTurnIDs
        else { return false }
        if composeTabID == base.composeTabID { return true }
        return agentModeSessionID == nil && agentModeRunID == nil && oracleGroupID == nil && oracleExecutionAuthority == nil
            && assignedTab != nil && composeTabID == assignedTab
    }

    mutating func applyChanges(from latest: ChatSession, since captured: ChatSession) {
        var base = captured
        if let original = captured.originalControls {
            // An explicit change since capture wins, including changing back to the original value.
            if latest.name == captured.name { base.name = original.name }
            if latest.preferredAIModel == captured.preferredAIModel { base.preferredAIModel = original.model }
            if latest.selectedChatPresetID == captured.selectedChatPresetID { base.selectedChatPresetID = original.preset }
        }
        copyNameAndOwnership(from: latest, changedSince: base)
        if latest.oracleExecutionAuthority != base.oracleExecutionAuthority { oracleExecutionAuthority = latest.oracleExecutionAuthority }
        if latest.selectedFilePaths != base.selectedFilePaths { selectedFilePaths = latest.selectedFilePaths }
        if latest.selectedPromptIDs != base.selectedPromptIDs { selectedPromptIDs = latest.selectedPromptIDs }
        if latest.preferredAIModel != base.preferredAIModel { preferredAIModel = latest.preferredAIModel }
        if latest.selectedChatPresetID != base.selectedChatPresetID { selectedChatPresetID = latest.selectedChatPresetID }
    }

    /// Older autosaves regenerated timestamps and normalized empty selection and attachment lists.
    func hasSameTranscript(as other: ChatSession) -> Bool {
        messages.elementsEqual(other.messages) { lhs, rhs in
            lhs.id == rhs.id && lhs.isUser == rhs.isUser && lhs.sequenceIndex == rhs.sequenceIndex && lhs.rawText == rhs.rawText
                && lhs.modelName == rhs.modelName && lhs.promptTokens == rhs.promptTokens
                && lhs.completionTokens == rhs.completionTokens && lhs.cost == rhs.cost
                && (lhs.allowedFilePaths ?? []) == (rhs.allowedFilePaths ?? [])
                && (lhs.fileAttachments ?? []) == (rhs.fileAttachments ?? [])
        }
    }

    /// Message count for UI and sorting when `messages` may be unloaded.
    var effectiveMessageCount: Int {
        messageCount ?? messages.count
    }

    var hasMessages: Bool {
        effectiveMessageCount > 0
    }

    /// Returns true if this session is a lightweight stub (messages unloaded).
    /// A stub has empty messages but retains messageCount for UI display.
    var isListStub: Bool {
        messages.isEmpty &&
            messageCount != nil
    }

    /// Returns a lightweight copy suitable for session lists (drops heavy payloads).
    func listStub() -> ChatSession {
        var copy = self
        copy.messageCount = effectiveMessageCount
        copy.messages = []
        return copy
    }
}
