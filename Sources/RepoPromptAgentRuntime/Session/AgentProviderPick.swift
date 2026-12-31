import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

/// The provider and model a chat should change to.
package struct AgentProviderPick {
    /// Cursor offers effort inside its model menu, so one pick can change both.
    package enum CursorParameter {
        case select(ACPModelParameterSelection)
        case clear(ACPModelParameterIdentity)
    }

    package let agent: AgentProviderKind
    package let modelRaw: String
    package let reasoningEffortRaw: String?
    package let cursorParameter: CursorParameter?

    package init(
        agent: AgentProviderKind, modelRaw: String, reasoningEffortRaw: String? = nil, cursorParameter: CursorParameter? = nil
    ) {
        self.agent = agent
        self.modelRaw = modelRaw
        self.reasoningEffortRaw = reasoningEffortRaw
        self.cursorParameter = cursorParameter
    }
}

/// A provider that was picked but is not selected yet.
package struct AgentShownProviderPick: Equatable {
    package let agent: AgentProviderKind
    package let modelRaw: String
    package let waitsForTurn: Bool

    package init(agent: AgentProviderKind, modelRaw: String, waitsForTurn: Bool) {
        self.agent = agent
        self.modelRaw = modelRaw
        self.waitsForTurn = waitsForTurn
    }
}

/// A pick made while the chat was busy.
package struct AgentPendingProviderPick {
    /// Nil once taken back. The messages that waited for it still have to go on.
    package fileprivate(set) var pick: AgentProviderPick?
    package let binding: AgentSessionRestorationBindingToken?
    /// Applies the pick if the chat is free, and otherwise does nothing.
    package let apply: AgentTabSession.SessionCallback

    package init(
        pick: AgentProviderPick, binding: AgentSessionRestorationBindingToken?, apply: @escaping AgentTabSession.SessionCallback
    ) {
        self.pick = pick
        self.binding = binding
        self.apply = apply
    }
}

@AgentSessionActor
package extension AgentTabSession {
    /// Composer messages wait for the picked provider. A turn end that already took the first one still starts it here,
    /// and so does work queued without the composer.
    var queueWaitsForProviderPick: Bool {
        pendingProviderPick != nil && runLifecycle.queuedFollowUpReservation == nil
            && !pendingInstructions.isEmpty && pendingInstructions.allSatisfy { $0.queuedTurn != nil }
    }

    /// Keeps the current provider. A turn that is already ending has left the queue alone, so the queue must be started.
    func withdrawProviderPick() {
        guard pendingProviderPick != nil else { return }
        if runState.isActive, !terminalCommitInProgress {
            pendingProviderPick = nil
        } else {
            pendingProviderPick?.pick = nil
        }
    }
}
