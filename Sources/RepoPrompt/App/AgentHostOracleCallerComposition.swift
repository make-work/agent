import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime

@AgentSessionActor
extension OracleBackgroundCaller {
    init(
        session: AgentTabSession,
        owner: OracleBackgroundInvocationRegistry.Owner,
        runID: UUID,
        bindingTransitionGeneration: UInt64,
        stopFence: AgentRunStartStopFence,
        settled: @escaping @AgentSessionActor @Sendable () -> Void = {},
        validate: @escaping @AgentSessionActor @Sendable () -> Bool
    ) {
        let attempt = session.activeRunAttemptID
        let current: @AgentSessionActor @Sendable () -> Bool = {
            validate() && session.runID == runID && session.activeRunAttemptID == attempt && stopFence.permitsStart(of: session)
        }
        self.init(owner: owner, runID: runID, validate: current, bindingIsCurrent: validate, admitsStart: {
            current() && session.bindingTransitionGeneration == bindingTransitionGeneration && session.runState.isActive
        }, installStopOwner: {
            session.installOracleBackgroundOwnerIfDrained(owner)
        }, settled: settled)
    }
}
