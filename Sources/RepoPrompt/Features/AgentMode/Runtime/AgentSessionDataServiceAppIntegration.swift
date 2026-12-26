import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime

/// App-owned composition hooks for `AgentSessionDataService`. Headless/module clients
/// use the inert defaults in `AgentSessionDataServiceRuntimeHooks` or pass explicit hooks.
enum AgentSessionDataServiceAppIntegration {
    private static let hookInstallation: Void = {
        AgentSessionDataServiceRuntimeHooks.install(AgentSessionDataServiceRuntimeHooks(
            normalizePersistedSelection: { agentRaw, modelRaw in
                AgentModelCatalog.normalizePersistedSelection(agentRaw: agentRaw, modelRaw: modelRaw)
            },
            defaultWorktreeMergeReconciliationHooks: {
                .live()
            },
            beginDurableDeletion: { sessionID, origin, admissionIsCurrent in
                let token = try await AgentSessionDurableDeletionReporter.beginDurableDeletion(
                    sessionID: sessionID,
                    origin: origin,
                    admissionIsCurrent: admissionIsCurrent
                )
                return AgentSessionDurableDeletionToken(token)
            },
            didFailDurableDeletion: { token in
                guard let attempt = token.rawValue as? AgentSessionDeletionRegistry.AttemptToken else { return }
                await AgentSessionDurableDeletionReporter.didFailDurableDeletion(attempt)
            },
            didCommitDurableDeletion: { token, fileRemoved in
                guard let attempt = token.rawValue as? AgentSessionDeletionRegistry.AttemptToken else { return }
                await AgentSessionDurableDeletionReporter.didCommitDurableDeletion(attempt, fileRemoved: fileRemoved)
            },
            isOracleIdleForDeletion: { sessionID in
                OracleBackgroundInvocationRegistry.shared.isIdleForDeletion(sessionID)
            },
            closeAllOracleInvocations: { sessionID in
                OracleBackgroundInvocationRegistry.shared.closeAll(sessionID: sessionID)
            },
            removeIdleDeletedOracleSession: { sessionID in
                OracleBackgroundInvocationRegistry.shared.removeIdleDeletedSession(sessionID)
            },
            removeSettledOracleSession: { sessionID in
                OracleBackgroundInvocationRegistry.shared.removeSettledSession(sessionID)
            }
        ))
    }()

    /// Safe from any thread. Launch needs these before the first session is read.
    static func installDataServiceHooks() {
        _ = hookInstallation
    }

    @AgentSessionActor
    static func installHooks() {
        installDataServiceHooks()
        if AgentRuntimeCatalogAdvertisementSignal.onChange == nil {
            AgentRuntimeCatalogAdvertisementSignal.onChange = { @Sendable sessionID in
                if let sessionID {
                    ServerNetworkManager.catalogAdvertisementDidChange(forSessionID: sessionID)
                } else {
                    ServerNetworkManager.catalogAdvertisementDidChange(forSessionIDs: [])
                }
            }
        }
    }
}
