import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime

/// Handover text as earlier versions saved it, from the provider "source" and its model "source-model".
enum SavedProviderHandover {
    /// The whole chat.
    static func history(of transcript: AgentTranscript) throws -> String {
        try AgentProviderHandover.fitted(
            AgentProviderHandover.project(transcript), source: .init(provider: "source", model: "source-model"), historyReference: nil,
            allowance: .init(agent: .claudeCode, window: 1_000_000, instructions: [], parkedNote: nil, composedInput: "")
        ) ?? text(mode: .history, body: "")
    }

    /// One turn with a request of this size.
    static func history(padding: Int) -> String {
        text(mode: .history, body: "<turn index=\"0\">\n<message role=\"user\">\(String(repeating: "h", count: padding))</message>\n</turn>\n")
    }

    /// A summary, which the person chose, of every turn in the chat.
    static func summary(
        _ summary: String, of transcript: AgentTranscript, historyReference: AgentProviderHandover.HistoryReference? = nil
    ) throws -> String {
        let element = "<model_summary>\(summary)</model_summary>\n"
        guard let reference = try AgentProviderHandover.reference(
            to: AgentProviderHandover.project(transcript), source: .init(provider: "source", model: "source-model"),
            historyReference: historyReference
        ) else { return text(mode: .summary, body: element) }
        return reference
            .replacing("mode=\"newest_turns\"", with: "mode=\"summary\"")
            .replacing("</repoprompt_provider_handover>", with: element + "</repoprompt_provider_handover>")
    }

    private static func text(mode: AgentProviderHandover.Mode, body: String) -> String {
        """
        <repoprompt_provider_handover version="1" mode="\(mode.rawValue)" source_provider="source" source_model="source-model">
        Prior chat context only.
        \(body)</repoprompt_provider_handover>
        """
    }
}
