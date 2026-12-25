import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// Owns the transition from a saved fork transcript to a confirmed workspace binding.
/// The workspace may be saved independently at any suspension, including during retries.
@MainActor
enum AgentSessionCarrierPublication {
    private static func workspaceProjection(
        manager: WorkspaceManagerViewModel,
        workspaceID: UUID,
        tabID: UUID,
        sessionID: UUID
    ) -> AgentSessionRuntimeHost.W25CarrierWorkspaceProjection {
        let carrier = manager.uniqueSessionCarrier(tabID: tabID)
        let hasMatchingCarrier = carrier?.workspaceID == workspaceID
        let workspace = manager.composeTabCarrierWorkspace(workspaceID: workspaceID)?.workspace
        let workspaceValidForHandoff = workspace.map {
            !$0.composeTabsDecodeWasLossy && $0.consolidatedIntoWorkspaceID == nil
        } ?? false
        let carrierCount = hasMatchingCarrier
            ? manager.sessionCarriers(sessionIDs: [sessionID], tabIDs: [tabID]).count
            : 0
        return AgentSessionRuntimeHost.W25CarrierWorkspaceProjection(
            activeWorkspaceMatches: manager.activeWorkspaceID == workspaceID,
            hasMatchingCarrier: hasMatchingCarrier,
            isStashed: carrier?.stashedTabID != nil,
            workspaceValidForHandoff: workspaceValidForHandoff,
            carrierCount: carrierCount,
            carrierActiveAgentSessionID: carrier?.tab.activeAgentSessionID
        )
    }

    static func matches(
        _ creation: AgentSessionCreationHandle, in host: AgentSessionRuntimeHost, manager: WorkspaceManagerViewModel,
        handoff: Bool = false
    ) -> Bool {
        let projection = workspaceProjection(
            manager: manager,
            workspaceID: creation.workspaceID,
            tabID: creation.bindingToken.bindingIdentity.tabID,
            sessionID: creation.bindingToken.bindingIdentity.sessionID
        )
        return host.w25_cachedCarrierMatches(creation, handoff: handoff, projection: projection)
    }

    private static func compareAndSetCarrier(
        manager: WorkspaceManagerViewModel,
        sessionID: UUID,
        tabID: UUID,
        workspaceID: UUID
    ) -> Bool {
        manager.compareAndSetActiveAgentSessionID(
            expected: nil,
            replacement: sessionID,
            forTabID: tabID,
            inWorkspaceID: workspaceID
        )
    }

    private static func saveWorkspace(
        manager: WorkspaceManagerViewModel,
        workspaceID: UUID,
        persist: @escaping AgentRunExecutionContracts.MCPServerEnabler
    ) async -> Bool {
        guard let workspace = manager.activeWorkspace, workspace.id == workspaceID else { return false }
        if workspace.isEphemeral {
            manager.pollAndSaveState()
            return true
        }
        return await persist()
    }

    static func publish(
        _ handle: AgentSessionCreationHandle, in scope: AgentSessionRuntimeStore.Scope, manager: WorkspaceManagerViewModel,
        isCurrent: @escaping @MainActor () -> Bool, persist: @escaping @MainActor () async -> Bool
    ) async -> AgentSessionSaveCoreResult {
        await AgentSessionRuntimeHost.w25PublishCarrier(
            handle,
            in: scope,
            workspaceProjection: { workspaceID, tabID, sessionID in
                await workspaceProjection(manager: manager, workspaceID: workspaceID, tabID: tabID, sessionID: sessionID)
            },
            isCurrent: { await isCurrent() },
            compareAndSetCarrier: { sessionID, tabID, workspaceID in
                await compareAndSetCarrier(manager: manager, sessionID: sessionID, tabID: tabID, workspaceID: workspaceID)
            },
            saveWorkspace: { workspaceID in
                await saveWorkspace(manager: manager, workspaceID: workspaceID, persist: persist)
            }
        )
    }
}
