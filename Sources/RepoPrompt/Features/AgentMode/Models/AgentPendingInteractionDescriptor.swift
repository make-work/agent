import CryptoKit
import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// Kind of the single top-priority interaction blocking an Agent Mode session.
///
/// Raw values are part of the notification `userInfo` contract (`interaction_kind`); never rename them.
enum AgentPendingInteractionKind: String, CaseIterable, Sendable {
    case hookReview = "hook_review"
    case applyEditsReview = "apply_edits_review"
    case worktreeMergeReview = "worktree_merge_review"
    case approval
    case permissions
    case mcpElicitation = "mcp_elicitation"
    case userInput = "user_input"
    case askUser = "ask_user"
    case instruction
}

/// Value snapshot of what the user is being asked, derived from live session state.
///
/// The same builder is used when a notification is posted and again when a notification action is
/// handled, so the `fingerprint` binds an action to the exact content the notification displayed.
/// All stored fields are immutable value types (`AgentApprovalKind` is a raw-value enum without
/// associated values in `RepoPromptDomainRuntime`), so snapshots cross actor boundaries safely.
struct AgentPendingInteractionDescriptor: Equatable, @unchecked Sendable {
    static let defaultInstructionPrompt = "What would you like me to do next?"

    let id: UUID
    let kind: AgentPendingInteractionKind
    let title: String
    /// Primary content: the command, question, prompt, or path. Never truncated here.
    let detail: String?
    let approvalKind: AgentApprovalKind?
    let supportsPlainApprove: Bool
    let supportsDecline: Bool
    /// Exact command an approval would authorize (approvals only).
    let command: String?
    /// Provider tool name when the approval names one (Claude `can_use_tool`), e.g. `Bash`.
    let toolName: String?
    let questionID: String?
    let questionCount: Int
    let optionLabels: [String]
    let allowsMultiple: Bool
    let allowsCustom: Bool
    let isSecret: Bool
    let fingerprint: String

    init(
        id: UUID,
        kind: AgentPendingInteractionKind,
        title: String,
        detail: String?,
        approvalKind: AgentApprovalKind? = nil,
        supportsPlainApprove: Bool = true,
        supportsDecline: Bool = true,
        command: String? = nil,
        toolName: String? = nil,
        questionID: String? = nil,
        questionCount: Int = 0,
        optionLabels: [String] = [],
        allowsMultiple: Bool = false,
        allowsCustom: Bool = false,
        isSecret: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.approvalKind = approvalKind
        self.supportsPlainApprove = supportsPlainApprove
        self.supportsDecline = supportsDecline
        self.command = command
        self.toolName = toolName
        self.questionID = questionID
        self.questionCount = questionCount
        self.optionLabels = optionLabels
        self.allowsMultiple = allowsMultiple
        self.allowsCustom = allowsCustom
        self.isSecret = isSecret
        fingerprint = Self.fingerprint(
            id: id,
            kind: kind,
            title: title,
            detail: detail,
            approvalKind: approvalKind,
            supportsPlainApprove: supportsPlainApprove,
            supportsDecline: supportsDecline,
            command: command,
            toolName: toolName,
            questionID: questionID,
            questionCount: questionCount,
            optionLabels: optionLabels,
            allowsMultiple: allowsMultiple,
            allowsCustom: allowsCustom,
            isSecret: isSecret
        )
    }

    /// First 16 bytes of SHA-256 over a canonical, unit-separator-joined tuple, hex encoded.
    static func fingerprint(
        id: UUID,
        kind: AgentPendingInteractionKind,
        title: String,
        detail: String?,
        approvalKind: AgentApprovalKind?,
        supportsPlainApprove: Bool = true,
        supportsDecline: Bool = true,
        command: String?,
        toolName: String?,
        questionID: String?,
        questionCount: Int,
        optionLabels: [String],
        allowsMultiple: Bool,
        allowsCustom: Bool,
        isSecret: Bool
    ) -> String {
        let separator = "\u{1F}"
        var fields: [String] = [
            "v1",
            kind.rawValue,
            id.uuidString,
            title,
            detail ?? "\u{0}",
            approvalKind?.rawValue ?? "",
            command ?? "\u{0}",
            toolName ?? "",
            questionID ?? "",
            String(questionCount),
            optionLabels.joined(separator: "\u{1E}"),
            allowsMultiple ? "1" : "0",
            allowsCustom ? "1" : "0",
            isSecret ? "1" : "0"
        ]
        if !supportsPlainApprove { fields.append("plain-approve-unavailable") }
        if !supportsDecline { fields.append("decline-unavailable") }
        let digest = SHA256.hash(data: Data(fields.joined(separator: separator).utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
