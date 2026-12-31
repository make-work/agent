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
    /// The last row `handoverText` accounts for.
    let cutoff: UUID?
    /// `.sending` when an earlier message may already have reached the provider.
    let delivery: AgentProviderSwitchDelivery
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
            session.pendingHandoff = copy.handoff
        }
        return copy
    }

    @AgentSessionActor
    var physicalDispatch: AgentProviderSwitchPhysicalDispatch {
        .init(
            binding: binding,
            admission: .init(self),
            delivery: delivery,
            cutoff: cutoff,
            acceptedInputID: acceptedInputID,
            composerAttemptID: composerAttemptID,
            autoWakeID: autoWakeID,
            stopFence: stopFence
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
