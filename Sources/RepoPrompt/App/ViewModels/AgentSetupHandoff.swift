import Foundation
import RepoPromptWorkspaceCore

/// One user-initiated trip from Setup to a local, unsent draft. No agent/session submission authority.
extension ContentViewModel {
    enum SetupHandoffFailure: LocalizedError {
        case changed, folder, primary, activation, composer

        var errorDescription: String? {
            switch self {
            case .changed: "The window, provider or account changed. Review your selection and try again."
            case .folder: "The folder moved or can’t be read. Choose an accessible folder."
            case .primary: "This folder isn’t the workspace’s first root. Open the workspace from the chooser or choose its first folder."
            case .activation: "The workspace didn’t finish opening the chosen folder. Try again from the workspace chooser."
            case .composer: "The new chat couldn’t be confirmed. Check the selected workspace and provider before trying again."
            }
        }
    }

    /// Nil means the user cancelled the picker. The interactive folder owner serializes the open
    /// and returns the exact redirected window; never repeat the lookup in a different window order.
    func openSetupFolder(_ target: AgentSetupTarget, willActivate: (UUID) -> Void = { _ in }) async throws -> UUID? {
        let source = state
        let manager = source.workspaceManager
        let generation = manager.workspaceHydrationGeneration
        func originIsEmpty() -> Bool {
            !Task.isCancelled && !source.isClosing && !source.hasUnfinishedRestoreExecution && !source.isProcessingCommandQueue
                && isCurrentSetupWindow && manager.activeWorkspaceID == nil
                && !manager.isSwitchingWorkspace && manager.workspaceHydrationGeneration == generation
                && source.apiSettingsViewModel.isCurrentSetupTarget(target)
        }
        guard originIsEmpty() else { throw SetupHandoffFailure.changed }
        guard let url = await pickSetupFolder() else { return nil }
        guard originIsEmpty() else { throw SetupHandoffFailure.changed }
        guard url.isFileURL, let folder = await DomainWorkspaceAuthorityClient.folderProbe.read({
            DomainWorkspaceAuthorityClient.AgentFolder(url.path)
        }) else { throw SetupHandoffFailure.folder }
        await manager.awaitInitialized()
        guard originIsEmpty() else { throw SetupHandoffFailure.changed }
        let resolution = try await manager.resolveOrCreatePersistentWorkspaceWithProvenance(
            fromFolderURL: URL(fileURLWithPath: folder.path, isDirectory: true), selectedFolder: folder, canDispatch: originIsEmpty
        )
        guard originIsEmpty() else { throw SetupHandoffFailure.changed }
        let workspace = resolution.workspace
        guard let primary = workspace.repoPaths.first, await folder.isCurrent(in: [primary]) else { throw SetupHandoffFailure.primary }
        guard originIsEmpty() else { throw SetupHandoffFailure.changed }
        willActivate(workspace.id)
        var destination = source
        try await manager.activatePersistentFolderOpenResolution(
            resolution, folderPath: folder.path,
            admit: { await folder.isCurrent(in: [primary]) && originIsEmpty() },
            redirect: { destination = $0 }
        )
        let window = destination
        let agent = window.agentModeViewModel
        let workspaceID = workspace.id
        let activation = window.workspaceManager.workspaceHydrationGeneration
        let originalTab = window.promptManager.activeComposeTabID
        guard let local = window.apiSettingsViewModel.setupTarget(for: target.model), local.account == target.account else {
            throw SetupHandoffFailure.changed
        }
        // The switch attaches its derived Git root asynchronously, even for an empty project.
        let roots = window.workspaceManager.captureFolderOpenActivationState(excludingGitData: true)
        guard roots.contains(WorkspaceRootSetKey(paths: [primary])), await folder.isCurrent(in: roots.loadedRoots.normalizedPaths) else {
            throw SetupHandoffFailure.activation
        }
        func isCurrent() -> Bool {
            !Task.isCancelled && !source.isClosing && isCurrentSetupWindow && (window === source || originIsEmpty())
                && window.kind == .standard && !window.isProcessingCommandQueue && window.isSettledShowingWorkspace(workspaceID)
                && window.workspaceManager.workspaceHydrationGeneration == activation && agent.workspacePathProvider() == primary
                && window.workspaceManager.captureFolderOpenActivationState(excludingGitData: true) == roots
                && source.apiSettingsViewModel.isCurrentSetupTarget(target) && window.apiSettingsViewModel.isCurrentSetupTarget(local)
        }
        guard isCurrent(), await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceID),
              await folder.isCurrent(in: [primary]), isCurrent(), window.promptManager.activeComposeTabID == originalTab else { throw SetupHandoffFailure.activation }
        let host = agent.runtimeHost
        guard let tabID = await agent.openNewAgentComposer(initialSelection: target.model, admit: isCurrent),
              let draft = agent.sessions[tabID], let executionPath = try agent.effectiveWorkspacePath(for: draft),
              await folder.isCurrent(in: [executionPath]), isCurrent(), agent.runtimeHost === host, agent.currentTabID == tabID,
              agent.sessions[tabID] === draft, agent.isUnsentForegroundDraft(tabID: tabID), agent.selectedAgent == target.model.agent,
              agent.selectedModelRaw == target.model.modelRaw, revealSetupComposer(in: window, tabID: tabID) else { throw SetupHandoffFailure.composer }
        return tabID
    }
}
