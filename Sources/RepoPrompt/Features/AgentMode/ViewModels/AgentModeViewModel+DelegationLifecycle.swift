import Foundation
import RepoPromptAgentRuntime

extension AgentModeViewModel {
    private func w25IsActiveWorkspace(_ workspaceID: UUID) -> Bool {
        workspaceManager?.activeWorkspaceID == workspaceID
    }

    private func w25PrepareForkDestinationOnMain(
        _ snapshot: AgentSessionRuntimeHost.W25ForkSourceSnapshot,
        isAuthorized: @escaping AgentTabSession.Predicate
    ) async throws -> AgentSessionRuntimeStore.WriterIdentity {
        var receipt: AgentSessionAdministrationRuntime.ForkReceipt?
        _ = try await prepareHandoffToNewTab(
            upToItemID: snapshot.cutoff,
            destinationAgent: snapshot.selectedAgent,
            destinationModelRaw: snapshot.selectedModelRaw,
            destinationReasoningEffortRaw: snapshot.persistedReasoningEffortRaw,
            sourceTabID: snapshot.tabID,
            activateDestination: false,
            inheritOversightLinks: false,
            missingImagePolicy: .strict,
            isStillAuthorized: { [weak self] in
                guard let self else { return false }
                let stillAuth = await isAuthorized()
                let sameWorkspace = await MainActor.run { self.w25IsActiveWorkspace(snapshot.workspaceID) }
                return stillAuth && sameWorkspace
            },
            onConfiguredDestination: { receipt = .init(identity: $0) }
        )
        guard let receipt else {
            throw SessionAdminHostError.invalid("The fork did not acknowledge its configured durable destination. Inspect the created tab before retrying.")
        }
        return receipt.identity
    }

    /// Transitional destination-creation adapter. The existing handoff owner acknowledges the
    /// configured durable first save; administration owns exact source command admission.
    func installAdministrationComposition(_: AgentSessionAdministrationRuntime) {
        let host = runtimeHost
        Task { [weak self] in
            await host.w25InstallForkDestination(
                isActiveWorkspace: { [weak self] workspaceID in
                    await self?.w25IsActiveWorkspace(workspaceID) ?? false
                },
                prepareOnMain: { [weak self] snapshot, isAuthorized in
                    guard let self else { throw SessionAdminHostError.sessionUnavailable }
                    return try await w25PrepareForkDestinationOnMain(snapshot, isAuthorized: isAuthorized)
                }
            )
        }
    }
}
