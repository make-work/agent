import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptSettingsCore
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

extension AgentSessionWorktreeRuntime {
    enum InitialPreparationError: LocalizedError {
        case unavailable(String)
        case failed(String)
        case retainedWorktree(path: String, underlying: String)

        var errorDescription: String? {
            switch self {
            case let .unavailable(message), let .failed(message): message
            case let .retainedWorktree(path, underlying):
                "The new worktree was created at \(path), but could not be bound to this thread. It was not removed; use worktree management to inspect or remove it. Error: \(underlying)"
            }
        }
    }

    static func isReadyForInitialWorktreeCommit(_ session: AgentTabSession) -> Bool {
        session.isPreparingInitialWorktree
            && session.hasEmptyIdleExecutionLocation
            && session.mcpControlContext == nil
            && !session.isMCPOriginated
            && session.parentSessionID == nil
            && !session.pendingHandoff.hasPayload
    }

    /// Actual initial-location effects use the supplied creation/restored command. Canonical
    /// callers also revalidate the originating resource lease; presentation only supplies a label.
    func prepareInitialExecutionLocation(
        _ choice: AgentModeViewModel.InitialStartLocation,
        admission: Admission, sessionName: String,
        operationIsCurrent: @escaping @AgentSessionActor () -> Bool,
        revalidateResources: @escaping @AgentSessionActor () async throws -> Void
    ) async throws {
        let session = admission.session
        let stale = AgentModeViewModel.staleComposerSubmitTargetMessage
        func requireOrigin() throws {
            try admission.requireCurrent()
            guard operationIsCurrent(), Self.isReadyForInitialWorktreeCommit(session) else {
                throw InitialPreparationError.unavailable(stale)
            }
        }
        func validateOrigin() async throws {
            try requireOrigin()
            try await revalidateResources()
            try requireOrigin()
        }
        try requireOrigin()
        guard let primaryRoot = admission.resources.declaredRepoPaths.first else {
            throw InitialPreparationError.unavailable("Execution location requires an active Git-backed project workspace. Select Work locally or open a Git workspace.")
        }
        let primaryPath = AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath((primaryRoot as NSString).expandingTildeInPath) ?? primaryRoot
        let logicalRoots = try await admission.resources.logicalRoots()
        try await validateOrigin()
        guard let logicalRoot = logicalRoots.first(where: {
            (AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath($0.standardizedFullPath) ?? $0.standardizedFullPath) == primaryPath
        }) else {
            throw InitialPreparationError.unavailable("Execution location requires the primary workspace root to be loaded before starting this thread. Select Work locally or reload the workspace.")
        }
        guard let resolvedRepo = await VCSService.shared.resolveRepo(from: URL(fileURLWithPath: primaryPath)), resolvedRepo.backendKind == .git else {
            throw InitialPreparationError.unavailable("Execution location requires a Git-backed primary workspace root. Select Work locally or open a Git workspace.")
        }
        try await validateOrigin()
        let repo = GitRepoDescriptor(rootURL: resolvedRepo.rootURL)
        var createdWorktree: GitWorktreeDescriptor?
        do {
            let existingWorktrees = try await VCSService.shared.listGitWorktrees(at: repo.rootURL)
            try await validateOrigin()
            let worktree: GitWorktreeDescriptor
            let bindingSource: String
            switch choice {
            case .local: return
            case .newWorktree:
                let plan = try GitWorktreeDefaultPathPlanner.planAgentStart(
                    repoRoot: repo.rootPath, worktrees: existingWorktrees, sessionID: admission.command.identity.sessionID
                )
                worktree = try await VCSService.shared.createGitWorktree(
                    request: plan.createRequest, at: repo.rootURL,
                    beforeCommit: { @AgentSessionActor in try await validateOrigin() }
                )
                createdWorktree = worktree
                bindingSource = "agent_ui.initial_send"
            case let .existingWorktree(selection):
                guard let selected = existingWorktrees.first(where: {
                    $0.repository.repositoryID == selection.repositoryID && $0.worktreeID == selection.worktreeID
                }), !selected.isPrunable else {
                    throw InitialPreparationError.failed("The selected existing worktree is no longer available. Choose another execution location.")
                }
                worktree = selected
                bindingSource = "agent_ui.initial_send_existing"
            }
            func locationBindingFailure(_ message: String) -> InitialPreparationError {
                if let createdWorktree { return .retainedWorktree(path: createdWorktree.path, underlying: message) }
                return .failed("Could not bind the selected existing worktree: \(message)")
            }
            do { try await validateOrigin() }
            catch { throw locationBindingFailure(error.localizedDescription) }
            let label = GitWorktreeDisplayLabelHumanizer.seededVisualIdentityLabel(
                sessionName: sessionName, worktreeName: worktree.name, branch: worktree.branch, isMain: worktree.isMain
            )
            let identity = try await MainActor.run { () throws -> (label: String?, colorHex: String) in
                let resolved = try GlobalSettingsStore.shared.ensureWorktreeVisualIdentity(
                    repositoryID: worktree.repository.repositoryID, worktreeID: worktree.worktreeID, label: label
                )
                return (resolved.label, resolved.colorHex)
            }
            let binding = AgentSessionWorktreeBinding(
                id: UUID().uuidString, worktree: worktree, logicalRootPath: logicalRoot.standardizedFullPath,
                logicalRootName: logicalRoot.name, visualLabel: identity.label, visualColorHex: identity.colorHex, source: bindingSource
            )
            do {
                try requireOrigin()
                _ = try await transition(
                    [binding], admission: admission, intent: .initialSend,
                    revalidateAuthority: validateOrigin,
                    commitAuthority: { publish in
                        try requireOrigin()
                        try publish()
                    }
                )
            } catch {
                throw locationBindingFailure((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        } catch let error as InitialPreparationError {
            throw error
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            if let createdWorktree { throw InitialPreparationError.retainedWorktree(path: createdWorktree.path, underlying: message) }
            throw InitialPreparationError.failed("Could not prepare the selected execution location: \(message)")
        }
    }

    struct ExecutionLocationContext {
        let logicalRoot: WorkspaceRootRef
        let repo: GitRepoDescriptor
    }

    func resolveExecutionLocationContext(
        admission: Admission
    ) async throws -> ExecutionLocationContext {
        try admission.requireCurrent()
        guard let primaryRoot = admission.resources.declaredRepoPaths.first else {
            throw TransitionError.unavailable("Execution location requires an active project workspace.")
        }
        let visibleRoots = try await admission.resources.logicalRoots()
        let primaryPath = AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath((primaryRoot as NSString).expandingTildeInPath) ?? primaryRoot
        try admission.requireCurrent()
        guard let logicalRoot = visibleRoots.first(where: {
            (AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath($0.standardizedFullPath) ?? $0.standardizedFullPath) == primaryPath
        }) else {
            throw TransitionError.unavailable("Load the primary workspace root before selecting an execution location.")
        }
        guard let resolvedRepo = await VCSService.shared.resolveRepo(from: URL(fileURLWithPath: primaryPath)),
              resolvedRepo.backendKind == .git
        else {
            throw TransitionError.unavailable("Existing and new worktrees require a Git-backed primary workspace root.")
        }
        try admission.requireCurrent()
        return ExecutionLocationContext(logicalRoot: logicalRoot, repo: GitRepoDescriptor(rootURL: resolvedRepo.rootURL))
    }

    private func prepareStartedExecutionLocationBinding(
        _ choice: AgentModeViewModel.InitialStartLocation,
        admission: Admission,
        sessionName: String,
        source: String
    ) async throws -> (bindings: [AgentSessionWorktreeBinding], created: GitWorktreeDescriptor?) {
        func validateOrigin() async throws {
            try admission.requireCurrent()
            try await admission.resources.validatePlacement?()
            try admission.requireCurrent()
        }
        try admission.requireCurrent()
        let sessionID = admission.command.identity.sessionID
        let previousBindings = admission.bindings
        let context = try await resolveExecutionLocationContext(admission: admission)
        let existingWorktrees = try await VCSService.shared.listGitWorktrees(at: context.repo.rootURL)
        try await validateOrigin()
        var createdWorktree: GitWorktreeDescriptor?
        let worktree: GitWorktreeDescriptor
        switch choice {
        case .local:
            return (previousBindings, nil)
        case .newWorktree:
            let plan = try GitWorktreeDefaultPathPlanner.planAgentStart(repoRoot: context.repo.rootPath, worktrees: existingWorktrees, sessionID: sessionID)
            worktree = try await VCSService.shared.createGitWorktree(
                request: plan.createRequest, at: context.repo.rootURL,
                beforeCommit: { @AgentSessionActor in try await validateOrigin() }
            )
            createdWorktree = worktree
        case let .existingWorktree(selection):
            guard let selected = existingWorktrees.first(where: {
                $0.repository.repositoryID == selection.repositoryID && $0.worktreeID == selection.worktreeID
            }), !selected.isPrunable else {
                throw TransitionError.unavailable("The selected existing worktree is no longer available.")
            }
            worktree = selected
        }
        do {
            try admission.requireCurrent()
            let label = GitWorktreeDisplayLabelHumanizer.seededVisualIdentityLabel(
                sessionName: sessionName,
                worktreeName: worktree.name, branch: worktree.branch, isMain: worktree.isMain
            )
            let identity = try await MainActor.run { () throws -> (label: String?, colorHex: String) in
                let resolved = try GlobalSettingsStore.shared.ensureWorktreeVisualIdentity(
                    repositoryID: worktree.repository.repositoryID, worktreeID: worktree.worktreeID, label: label
                )
                return (resolved.label, resolved.colorHex)
            }
            let previous = previousBindings.first { binding in
                AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(binding.logicalRootPath)
                    == AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(context.logicalRoot.standardizedFullPath)
            }
            let binding = AgentSessionWorktreeBinding(
                id: previous?.id ?? UUID().uuidString,
                worktree: worktree,
                logicalRootPath: context.logicalRoot.standardizedFullPath,
                logicalRootName: context.logicalRoot.name,
                visualLabel: identity.label,
                visualColorHex: identity.colorHex,
                source: source
            )
            var desiredBindings = previousBindings.filter {
                AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath($0.logicalRootPath)
                    != AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(binding.logicalRootPath)
            }
            desiredBindings.append(binding)
            try admission.requireCurrent()
            return (desiredBindings, createdWorktree)
        } catch {
            if let createdWorktree {
                throw TransitionError.retainedWorktree(
                    path: createdWorktree.path,
                    underlying: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                )
            }
            throw error
        }
    }

    func changeStartedExecutionLocation(
        _ choice: AgentModeViewModel.InitialStartLocation,
        admission: Admission,
        sessionName: String,
        confirmedChange: Confirmation?
    ) async -> AgentModeViewModel.ExecutionLocationChangeResult {
        let session = admission.session
        let tabID = session.tabID
        let previousPrimary = AgentWorktreeRuntimeWorkspaceResolver.primaryExecutionBinding(
            in: admission.bindings,
            fallbackWorkspacePath: admission.resources.fallbackWorkspacePath
        )
        switch choice {
        case .local where previousPrimary == nil:
            return .unchanged
        case let .existingWorktree(selection) where previousPrimary?.worktreeID == selection.worktreeID:
            return .unchanged
        default:
            break
        }
        let requiredConfirmation: Confirmation = session.runState.isActive ? .activeRunStop : .startedThreadRestart
        guard confirmedChange == requiredConfirmation else {
            return .confirmationRequired(requiredConfirmation)
        }
        guard !session.isChangingExecutionLocation else {
            return .blocked("An execution-location change is already in progress.")
        }
        let gateOwner = UUID()
        session.isChangingExecutionLocation = true
        session.executionLocationChangeOwner = gateOwner
        await presentation?.gateChanged(tabID)
        var gateReleased = false
        func releaseGateSynchronously() {
            guard !gateReleased else { return }
            gateReleased = true
            if session.executionLocationChangeOwner == gateOwner {
                session.isChangingExecutionLocation = false
            }
        }
        defer {
            if !gateReleased {
                releaseGateSynchronously()
                if let gateChanged = presentation?.gateChanged {
                    Task { await gateChanged(tabID) }
                }
            }
        }
        func finish(_ result: AgentModeViewModel.ExecutionLocationChangeResult) async -> AgentModeViewModel.ExecutionLocationChangeResult {
            releaseGateSynchronously()
            await presentation?.gateChanged(tabID)
            return result
        }
        var createdWorktree: GitWorktreeDescriptor?
        do {
            let desiredBindings: [AgentSessionWorktreeBinding]
            switch choice {
            case .local:
                desiredBindings = admission.bindings.filter { $0.id != previousPrimary?.id }
            case .newWorktree, .existingWorktree:
                let prepared = try await prepareStartedExecutionLocationBinding(
                    choice, admission: admission, sessionName: sessionName,
                    source: choice == .newWorktree ? "agent_ui.location_change_new" : "agent_ui.location_change_existing"
                )
                desiredBindings = prepared.bindings
                createdWorktree = prepared.created
            }
            _ = try await transition(
                desiredBindings, admission: admission,
                intent: .userExecutionLocationChange(confirmation: confirmedChange)
            )
            return await finish(.applied)
        } catch let TransitionError.confirmationRequired(confirmation) {
            if let createdWorktree {
                return await finish(.blocked(TransitionError.retainedWorktree(path: createdWorktree.path, underlying: "The thread now requires \(confirmation) confirmation.").localizedDescription))
            }
            return await finish(.confirmationRequired(confirmation))
        } catch {
            let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            if let createdWorktree {
                if let partial = error as? PartialTransition, partial.bindingsPublished {
                    return await finish(.blocked("\(detail) The created worktree remains at \(createdWorktree.path)."))
                }
                return await finish(.blocked(TransitionError.retainedWorktree(path: createdWorktree.path, underlying: detail).localizedDescription))
            }
            return await finish(.blocked(detail))
        }
    }
}
