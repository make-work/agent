import CryptoKit
import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// Request-local composition evidence, not a persisted preview or a second admission owner.
struct AgentProviderSwitchSendPreparation {
    let command: AgentSessionRuntimeStore.Command
    let binding: AgentSessionRestorationBindingToken?
    private(set) var handoff: AgentPendingHandoffState
    let agent: AgentProviderKind
    let model: String
    let rawInput: String
    let augmentedInput: String
    let initialThreadInput: String
    /// Fitted history, ending in a blank line, or empty. Never saved.
    let handoverText: String
    /// The last row `handoverText` accounts for. It replaces the saved cutoff once the message is accepted.
    let cutoff: UUID?
    let instructions: [String]
    let computerUseArmed: Bool
    let composerAttemptID: UUID?
    let autoWakeID: UUID?
    let stopFence: AgentRunStartStopFence
    var acceptedInputID: UUID?
    var taggedFileFailures: [AgentSessionProviderInputRuntime.ExplicitFileFailure] = []
    var inputSources: [AgentSessionProviderInputRuntime.WorkspaceSource] = []

    @AgentSessionActor
    func validateInputSources() async -> Bool {
        guard command.isCurrent, inputSources.allSatisfy({ $0.isCurrent() }) else { return false }
        for source in inputSources {
            guard await source.validate(), command.isCurrent, inputSources.allSatisfy({ $0.isCurrent() }) else { return false }
        }
        return true
    }

    @AgentSessionActor
    func accepting(_ itemID: UUID, session: AgentTabSession) -> Self {
        var copy = self
        copy.acceptedInputID = itemID
        if command.isCurrent, command.writer.session === session,
           session.currentRestorationBindingToken == binding, session.pendingHandoff == handoff
        {
            copy.handoff.providerSwitchDispatch = copy.physicalDispatch
            copy.handoff.sourceItemID = cutoff
            session.pendingHandoff = copy.handoff
        }
        return copy
    }

    @AgentSessionActor
    var physicalDispatch: AgentProviderSwitchPhysicalDispatch {
        .init(
            dispatchID: nil,
            binding: binding,
            admission: .init(self),
            acceptedInputID: acceptedInputID,
            composerAttemptID: composerAttemptID,
            autoWakeID: autoWakeID,
            stopFence: stopFence,
            runOwnership: nil,
            runID: nil
        )
    }
}

extension AgentProviderSwitchAdmissionEvidence {
    @AgentSessionActor
    init(_ preparation: AgentProviderSwitchSendPreparation) {
        self.init(
            writerIdentity: preparation.command.writer.identity,
            agent: preparation.agent,
            model: preparation.model,
            computerUseArmed: preparation.computerUseArmed,
            instructionsDigest: Self.digest(preparation.instructions)
        )
    }
}
