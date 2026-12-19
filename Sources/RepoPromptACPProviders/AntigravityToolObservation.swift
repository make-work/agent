import Foundation
import RepoPromptDomainRuntime

/// Fixture-backed wire subset. Never infer a name from presentation metadata, or an
/// acknowledgement from the normalizer's synthesized terminal status.
enum AntigravityToolObservation {
    typealias Evidence = AIStreamResult.AntigravityToolEvidence

    private static let qualifiedName = "mcp_\(RepoPromptMCPServerConfiguration.defaultServerName)_\(MCPWindowToolName.selfNoop)"
    private static let normalizedName = "mcp__\(RepoPromptMCPServerConfiguration.defaultServerName)__\(MCPWindowToolName.selfNoop)"
    private static let fields: Set<String> = [
        "sessionUpdate", "toolCallId", "status", "name", "title", "kind", "rawInput", "args", "rawOutput", "content"
    ]
    private static let acknowledgement = #"{"result":"done"}"#

    /// A summary is administrative only on the native stream. Never retain or interpret its text.
    private static func validInput(_ update: [String: Any]) -> Bool {
        guard let value = update["rawInput"] ?? update["args"] else { return true }
        guard let input = value as? [String: Any], let args = (update["args"] ?? value) as? [String: Any],
              input.count == args.count else { return false }
        if input.isEmpty { return true }
        guard input.count == 1, let summary = input["toolSummary"] as? String,
              let other = args["toolSummary"] as? String else { return false }
        return summary.utf8.elementsEqual(other.utf8)
    }

    private static func validContent(_ value: Any) -> Bool {
        guard let blocks = value as? [[String: Any]], blocks.count == 1,
              blocks[0].count == 2, blocks[0]["type"] as? String == "content",
              let text = blocks[0]["content"] as? [String: String] else { return false }
        return text == ["type": "text", "text": acknowledgement]
    }

    static func validID(_ value: Any?) -> String? {
        guard let id = value as? String, !id.isEmpty, id.utf8.count <= 256,
              id == id.trimmingCharacters(in: .whitespacesAndNewlines),
              id.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return id
    }

    static func classify(_ update: [String: Any]) -> Evidence {
        guard update.keys.allSatisfy(fields.contains),
              let id = validID(update["toolCallId"]),
              update["name"] == nil || (update["name"] as? String)?.utf8.elementsEqual(qualifiedName.utf8) == true,
              update["title"] == nil || update["title"] as? String == "Run \(qualifiedName)",
              update["kind"] == nil || update["kind"] as? String == "other",
              validInput(update),
              update["status"] == nil || update["status"] is String else { return .rejected }

        let named = update["name"] != nil
        guard named || (update["title"] == nil && update["kind"] == nil) else { return .rejected }
        let output = update["rawOutput"]
        let content = update["content"]
        let status = update["status"] as? String
        let progress = status.flatMap(Evidence.Progress.init(rawValue:))
        let phase: Evidence.Phase
        switch update["sessionUpdate"] as? String {
        case "tool_call":
            guard named, output == nil, content == nil, status == nil || progress != nil else { return .rejected }
            phase = .start(progress)
        case "tool_call_update" where status == "completed":
            guard output == nil || output as? String == acknowledgement else { return .rejected }
            if let content, !validContent(content) { return .rejected }
            phase = .completed(hasAcknowledgement: output != nil || content != nil)
        case "tool_call_update":
            guard let progress, output == nil, content == nil else { return .rejected }
            phase = .update(progress)
        default:
            return .rejected
        }
        return .selfNoop(
            rawID: Data(id.utf8), invocationID: ACPRuntimeEventParsing.stableInvocationUUID(rawValue: id),
            phase: phase, hasQualifiedName: named
        )
    }

    /// Preserve ordinary delivery and accounting. A sparse transition without a row
    /// travels as a payload-free event, never a fabricated call or result.
    static func carry(_ evidence: Evidence, in events: inout [NormalizedAgentRuntimeEvent]) {
        if events.count == 1, case var .stream(result) = events[0],
           result.type == "tool_call" || result.type == "tool_result"
        {
            result.antigravityToolEvidence = .rejected
            if case let .selfNoop(_, invocationID, phase, named) = evidence,
               named ? (result.toolName == normalizedName || result.toolName == qualifiedName) : result.toolName == "tool",
               result.toolInvocationID == invocationID, result.toolIsError != true,
               result.text == nil, result.reasoning == nil
            {
                switch (phase, result.type) {
                case (.start, "tool_call"), (.update, "tool_result"), (.completed, "tool_result"):
                    result.antigravityToolEvidence = evidence
                default:
                    break
                }
            }
            events[0] = .stream(result)
            return
        }
        var carrier = AIStreamResult(type: "event", text: nil)
        carrier.antigravityToolEvidence = .rejected
        if events.isEmpty, case let .selfNoop(_, _, phase, false) = evidence {
            switch phase {
            case .update, .completed(hasAcknowledgement: false):
                carrier.antigravityToolEvidence = evidence
            case .start, .completed(hasAcknowledgement: true):
                break // Never lose a call or an actual output to a synthetic carrier.
            }
        }
        events.insert(.stream(carrier), at: 0)
    }
}
