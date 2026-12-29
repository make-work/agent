import Foundation
import MCP
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore

/// Arguments and replies of `oracle_send` and `oracle_utils`, the same with and without a window.
extension MCPOracleToolService {
    // MARK: oracle_send

    struct SendRequest {
        let message: String
        let mode: String
        let exportResponse: Bool
        let attachments: [OracleAttachmentRequest]
        let route: OracleConversationRoute
        /// What Oracle gets. Export and attachments are handled around it.
        let chatArgs: [String: Value]

        /// The chat the caller named.
        var chatID: String? {
            if case let .continuation(chatID) = route { chatID } else { nil }
        }
    }

    static func parseSend(_ args: [String: Value]) throws -> SendRequest {
        try validateOracleArguments(toolName: MCPWindowToolName.oracleSend, args: args)
        try validateCommonOracleArgs(args)
        let attachments = try OracleAttachmentContract.parseArguments(args)
        let message = (args["message"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let mode = args["mode"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "chat"
        let exportResponse = try parseExportResponseFlag(args)
        let chatID = args["chat_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelOverride = try parseOracleModelOverride(args["model"])
        let additionalOracles = try OracleAdditionalOraclesContract.parseArguments(args)
        let route: OracleConversationRoute
        do {
            route = try OracleConversationRoute.resolve(
                chatID: chatID, newChat: args["new_chat"]?.boolValue ?? false, modelOverride: modelOverride,
                whenMissingChatID: .continueCurrent, additionalOracles: additionalOracles
            )
        } catch {
            throw MCPError.invalidParams(error.localizedDescription)
        }
        var chatArgs = args
        for key in OracleAttachmentContract.redactedArgumentKeys.union(["export_response"]) {
            chatArgs.removeValue(forKey: key)
        }
        chatArgs["mode"] = .string(mode)
        return .init(
            message: message, mode: mode, exportResponse: exportResponse,
            attachments: attachments, route: route, chatArgs: chatArgs
        )
    }

    static func export(
        _ reply: [String: Value], of request: SendRequest, to destination: OracleExportDestination?,
        with write: ExportOracleResponse
    ) async throws -> [String: Value] {
        try await exportSettledOracleResponse(reply, export: write, request: OracleExportRequest(
            sourceTool: MCPWindowToolName.oracleSend,
            mode: request.mode,
            message: request.message,
            chatID: reply["chat_id"]?.stringValue ?? request.chatID,
            response: reply["response"]?.stringValue,
            groupResult: decodeOracleGroupResultForExport(reply),
            reconciliationGuidance: reply["oracle_reconciliation_guidance"]?.stringValue,
            destination: destination
        ))
    }

    // MARK: oracle_utils

    enum Utility {
        case models
        case sessions(SessionsRequest)
    }

    struct SessionsRequest {
        let limit: Int
        /// Lists one tab's chats instead of the whole workspace's.
        let inTab: Bool
        /// The tab the caller named.
        let tabID: UUID?
    }

    static func parseUtility(_ args: [String: Value]) throws -> Utility {
        let op = (args["op"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch op {
        case "":
            throw MCPError.invalidParams("oracle_utils requires an 'op' parameter.")
        case "models":
            return .models
        case "sessions":
            break
        default:
            throw MCPError.invalidParams("Unsupported oracle_utils op '\(op)'. Use models or sessions.")
        }
        let unsupported = args.keys.filter { !$0.hasPrefix("_") && !["op", "limit", "scope", "context_id"].contains($0) }.sorted()
        guard unsupported.isEmpty else {
            throw MCPError.invalidParams(
                "oracle_utils op='sessions' only accepts limit, scope, and context_id. Unsupported args: \(unsupported.joined(separator: ", "))"
            )
        }
        if let limit = args["limit"], limit.intValue == nil {
            throw MCPError.invalidParams("limit must be an integer")
        }
        let tabID = try args["context_id"]?.stringValue.map { raw -> UUID in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw MCPError.invalidParams("context_id cannot be empty when provided") }
            guard let id = UUID(uuidString: trimmed) else {
                throw MCPError.invalidParams("context_id must be a valid UUID. Use bind_context op=list to discover context_id values.")
            }
            return id
        }
        let scope = args["scope"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return .sessions(.init(limit: args["limit"]?.intValue ?? 10, inTab: scope == "tab" || tabID != nil, tabID: tabID))
    }

    /// `shown` is the chat a window displays, and `active` gives a tab's current chat.
    static func sessionsReply(
        _ chats: [ChatSessionMeta], inTab: Bool, tabID: UUID?, shown: UUID?, active: (UUID) -> UUID?
    ) -> [String: Value] {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var result: [String: Value] = [
            "action": .string("list"),
            "scope": .string(inTab ? "tab" : "workspace"),
            "chats": .array(chats.map { chat in
                var fields: [String: Value] = [
                    "id": .string(chat.shortID),
                    "name": .string(chat.name),
                    "last_modified": .string(formatter.string(from: chat.lastModified)),
                    "message_count": .int(chat.messageCount),
                    "selected_files": .array(chat.selectedFilePaths.map(Value.string)),
                    "is_current": .bool(chat.id == shown),
                    "is_active_for_tab": .bool(chat.composeTabID.flatMap(active) == chat.id)
                ]
                fields["context_id"] = chat.composeTabID.map { .string($0.uuidString) }
                return .object(fields)
            })
        ]
        result["context_id"] = tabID.map { .string($0.uuidString) }
        return result
    }

    @MainActor
    static func modelsText(planningModelRaw: String, workspaceID: UUID?, isAvailable: (AIModel) -> Bool) -> String {
        let primaryLabel = OracleRosterContract.displayLabel(laneIndex: 0)
        let settingsStore = GlobalSettingsStore.shared
        let exposesPresets = settingsStore.mcpShowModelPresets()
            && !settingsStore.mcpTemporarilyDisablePresets()
        let presets = exposesPresets ? ModelPresetsManager.shared.allPresets() : []
        var lines: [String] = []
        if presets.isEmpty {
            let resolution = PromptViewModel.mcpOraclePlanningModelResolution(rawValue: planningModelRaw, isModelAvailable: isAvailable)
            if case let .configured(model) = resolution {
                lines.append("Available models:\n- current_chat_model: \(model.displayName) — modes: [Chat, Plan, Review] — MCP Oracle Model")
            } else {
                let problem = PromptViewModel.mcpOraclePlanningModelErrorMessage(for: resolution, availabilityGuidance: { availabilityGuidance(for: $0) })
                let error = MCPError.invalidParams(problem ?? "MCP Oracle model is not configured.")
                lines.append("- \(primaryLabel): \(error.localizedDescription)")
            }
        } else {
            lines.append("Available Model Presets (automatic-selection priority order):")
        }
        let chatPresets = ChatPresetManager.shared.allPresets
        for (priority, preset) in presets.enumerated() {
            lines.append("- \(priority + 1). \(preset.name) (\(preset.id.uuidString))")
            for (laneIndex, rawModel) in preset.modelStrings.enumerated() {
                let label = OracleRosterContract.displayLabel(laneIndex: laneIndex)
                if let model = AIModel.fromModelName(rawModel) {
                    let availability = isAvailable(model) ? "available" : "unavailable"
                    lines.append("  - \(label): \(model.displayName) (\(rawModel)) — \(availability)")
                } else {
                    lines.append("  - \(label): \(rawModel) — unknown model")
                }
            }
            var modes: [String] = []
            if preset.supports(mode: "chat") { modes.append("Chat") }
            if preset.supports(mode: "plan") { modes.append("Plan") }
            if preset.supports(mode: "review") { modes.append("Review") }
            lines.append("  - Modes: [\(modes.joined(separator: ", "))]")

            let mappings: [String] = [("Chat", "chat"), ("Plan", "plan"), ("Review", "review")].compactMap { label, mode in
                guard let id = preset.chatPresetMappings?.presetID(for: mode) else { return nil }
                let name = chatPresets.first(where: { $0.id == id })?.name ?? "Missing (\(id.uuidString))"
                return "\(label) → \(name)"
            }
            if !mappings.isEmpty {
                lines.append("  - Chat Presets: \(mappings.joined(separator: "; "))")
            }
            if let description = preset.description, !description.isEmpty {
                lines.append("  - \(description)")
            }
        }
        let profile = settingsStore.effectiveAgentModelsProfile(workspaceID: workspaceID)
        lines.append("Configured Oracle settings roster (not Model Presets):")
        if profile.planningModelRaw == nil {
            lines.append("- \(primaryLabel): not configured")
        }
        let roster: [(Int, String)] = profile.planningModelRaw.map { [(0, $0)] } ?? []
        for (laneIndex, identifier) in roster + profile.additionalOracleModelRaws.enumerated().map({ ($0.offset + 1, $0.element) }) {
            let availability = AIModel.fromModelName(identifier).map {
                isAvailable($0) ? "available" : "unavailable"
            } ?? "unknown model"
            lines.append("- \(OracleRosterContract.displayLabel(laneIndex: laneIndex)): \(identifier) — \(availability)")
        }
        return lines.joined(separator: "\n")
    }

    private static func availabilityGuidance(for model: AIModel) -> String {
        switch model.providerType {
        case .claudeCode:
            if let descriptor = ClaudeCodeAIModelCatalog.compatibleBackendDescriptor(for: model) {
                return "Configure and enable \(descriptor.groupDisplayName) in Settings."
            }
            return "Connect Claude Code in Settings."
        case .antigravity:
            return "Sign in with agy and test Google Antigravity in Settings → Providers → Agent CLIs."
        default:
            return "Please check that the \(model.providerType.displayName) API key is configured in Settings."
        }
    }
}
