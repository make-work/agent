import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

extension AgentSessionRuntimeHost {
    @AgentSessionActor
    final class HostSelectionCommitReceipt {
        var snapshot: DomainWorkspaceSnapshot?
        var selection: StoredSelection?
    }

    @AgentSessionActor
    struct HostFileInvocation {
        let lease: AgentHostWorkspaceResources.Lease
        let tab: ComposeTabState
        let lookup: WorkspaceLookupContext
        let command: AgentSessionRuntimeStore.Command
        let connection: MCPHostRouteResources.FileReadConnection
        var discovery: AppHostContextBuilderRun?
        var savedContextRevision: UInt64 = 0
        let requireRetainedWorkspace: @AgentSessionActor @Sendable () async throws -> DomainWorkspaceSnapshot
        let selectionCommit: HostSelectionCommitReceipt
        let currentWorkspace: @AgentSessionActor @Sendable () async throws -> DomainWorkspaceSnapshot
        var worktreeScopeIsCurrent: (@AgentSessionActor @Sendable () async -> Bool)?

        var requireCurrent: @AgentSessionActor @Sendable () async throws -> Void {
            let read = currentWorkspace
            return { _ = try await read() }
        }
    }

    func captureDiscoveryFileInvocation(
        _ discovery: AppHostContextBuilderRun,
        invocation: ToolInvocationContext
    ) async throws -> HostFileInvocation {
        guard let origin = hostDiscoveryOrigin(for: discovery.runID) else {
            throw MCPFileToolAuthorityFailure.superseded
        }
        let connection = try route.fileReadConnection(metadata: invocation.metadata)
        let route = self.route
        func validate() async throws -> DomainWorkspaceSnapshot {
            let snapshot = try await origin.currentWorkspace()
            let accepted = await W25AppHostMainActorBridge.discoveryAccepts(discovery, connectionID: connection.connectionID)
            guard await ServerNetworkManager.shared.validateToolInvocationContext(
                invocation, expectedWindowID: route.identity.routeID, expectedServerViewModelIdentity: ObjectIdentifier(route)
            ), accepted, route.fileReadConnectionIsCurrent(connection)
            else { throw MCPFileToolAuthorityFailure.superseded }
            return snapshot
        }
        let snapshot = try await validate()
        let lease = try await origin.lease.capture(workspaceID: connection.context.workspaceID, authority: .canonical) { $0 == snapshot }
        let stagedTab = await W25AppHostMainActorBridge.discoveryTab(discovery)
        return .init(
            lease: lease,
            tab: stagedTab,
            lookup: origin.lookup,
            command: origin.command,
            connection: connection,
            discovery: discovery,
            requireRetainedWorkspace: validate,
            selectionCommit: .init(),
            currentWorkspace: validate
        )
    }

    func captureHostFileInvocation(_ invocation: ToolInvocationContext) async throws -> HostFileInvocation {
        if let discovery = route.discoveryRun(invocation.metadata) as? AppHostContextBuilderRun {
            return try await captureDiscoveryFileInvocation(discovery, invocation: invocation)
        }
        guard let activation = workspaceActivation, let base = activation.catalogFileLease else {
            throw MCPFileToolAuthorityFailure.unavailable
        }
        let connection = try route.fileReadConnection(metadata: invocation.metadata, workspaceID: base.snapshot.document.workspaceID)
        guard let command = hostFileCommand(connection) else { throw MCPFileToolAuthorityFailure.superseded }
        let lease = try await base.capture(workspaceID: command.identity.workspaceID, authority: .canonical) {
            activation.executionTab(in: $0, command: command) != nil
        }
        guard let tab = activation.executionTab(in: lease.snapshot, command: command) else {
            throw MCPFileToolAuthorityFailure.superseded
        }
        let savedContextRevision = activation.savedContextRevision
        let store = lease.resources.files
        let lookup: WorkspaceLookupContext
        do {
            lookup = try await lease.lookupContext(for: connection.lookupSource)
        } catch is AgentWorkspaceLookupContextResolutionError {
            throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
        }
        let boundWorktreeScopeProof: OracleBoundWorktreeScopeProof?
        let lifetime: WorkspaceSessionRootLifetimeSnapshot?
        if invocation.toolName == MCPWindowToolName.askOracle {
            boundWorktreeScopeProof = try await OracleBoundWorktreeScopeProof.capture(
                lookup: lookup,
                expectedSessionID: connection.lookupSource.activeAgentSessionID,
                expectedBindings: connection.lookupSource.worktreeBindings,
                store: store
            )
            lifetime = boundWorktreeScopeProof?.lifetime
        } else if let projection = lookup.bindingProjection {
            boundWorktreeScopeProof = nil
            lifetime = await store.sessionBoundRootScopeValidationSnapshot(
                lookup.rootScope,
                expectedPhysicalRoots: projection.physicalRootRefs
            )
            guard lifetime != nil else { throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable }
        } else {
            boundWorktreeScopeProof = nil
            lifetime = nil
        }
        let isBoundWorktreeScope = boundWorktreeScopeProof != nil || lifetime != nil
        let selectionCommit = HostSelectionCommitReceipt()
        let originalPaths = Set(lease.roots.compactMap { StandardizedPath.canonicalWorkspaceRootPath($0.fullPath) })
        let handle = route.catalogHandle
        let frozenOrigin = [MCPWindowToolName.contextBuilder, MCPWindowToolName.askOracle, MCPWindowToolName.oracleChatLog].contains(invocation.toolName)
        let isFileAction = invocation.toolName == MCPWindowToolName.fileActions
        let requiresActiveCatalog = frozenOrigin || isFileAction
        let requiresWritableWorkspace = isFileAction || lease.snapshot.health.acceptsMutations
        let stopFence = AgentRunStartStopFence(session: command.writer.session)
        let worktreeScopeIsCurrent: (@AgentSessionActor @Sendable () async -> Bool)? = boundWorktreeScopeProof.map { proof in
            { [weak self] in
                guard let self,
                      connection.lookupSource.worktreeBindings == command.writer.session.worktreeBindings,
                      await lease.retainedRootsAreCurrent(),
                      await proof.isScopeCurrent(requireOpenWatcherIngress: false),
                      let current = await activation.authority.canonicalWorkspaceSnapshot(command.identity.workspaceID),
                      current.health != .removed,
                      current.document.fileURL == lease.snapshot.document.fileURL,
                      current.document.metadata.canonicalLoadableRepoPathSet == originalPaths,
                      current.document.metadata.customStoragePath == lease.snapshot.document.metadata.customStoragePath,
                      current.document.metadata.consolidatedIntoWorkspaceID == nil,
                      activation.executionTab(in: current, command: command) != nil,
                      workspaceActivation === activation,
                      await store.validateSessionRootAuthorizations(
                          proof.authorizations,
                          requireOpenWatcherIngress: false
                      ) == nil
                else { return false }
                return proof.isGenerationCurrent
                    && lease.rootsAreCurrent
                    && workspaceActivation === activation
                    && connection.lookupSource.worktreeBindings == command.writer.session.worktreeBindings
            }
        }
        let validate: @AgentSessionActor @Sendable (Bool) async throws -> DomainWorkspaceSnapshot = { [weak self] requiresConnection in
            try Task.checkCancellation()
            guard let self else { throw MCPFileToolAuthorityFailure.superseded }
            if isBoundWorktreeScope,
               connection.lookupSource.worktreeBindings != command.writer.session.worktreeBindings
            {
                throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
            }
            if await !lease.retainedRootsAreCurrent() {
                throw isBoundWorktreeScope
                    ? MCPFileToolAuthorityFailure.worktreeScopeUnavailable
                    : MCPFileToolAuthorityFailure.superseded
            }
            if let boundWorktreeScopeProof {
                guard await boundWorktreeScopeProof.isScopeCurrent(requireOpenWatcherIngress: false) else {
                    throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
                }
            } else if let lifetime, await !lifetime.isCurrent() {
                throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
            }
            if requiresActiveCatalog, await !route.hasActiveCatalog() { throw MCPFileToolAuthorityFailure.superseded }
            if requiresConnection, await !ServerNetworkManager.shared.validateToolInvocationContext(
                invocation, expectedWindowID: routeID, expectedServerViewModelIdentity: ObjectIdentifier(route)
            ) { throw MCPFileToolAuthorityFailure.superseded }
            // Presentation can publish a different read overlay or save unrelated fields when
            // leaving this workspace. Neither changes the admitted execution incarnation.
            let current = await activation.authority.canonicalWorkspaceSnapshot(command.identity.workspaceID)
            try Task.checkCancellation()
            if isBoundWorktreeScope {
                guard connection.lookupSource.worktreeBindings == command.writer.session.worktreeBindings,
                      lease.rootsAreCurrent,
                      let current,
                      current.health != .removed,
                      current.document.fileURL == lease.snapshot.document.fileURL,
                      current.document.metadata.canonicalLoadableRepoPathSet == originalPaths,
                      !frozenOrigin || current.document.metadata.customStoragePath == lease.snapshot.document.metadata.customStoragePath,
                      !frozenOrigin || current.document.metadata.consolidatedIntoWorkspaceID == nil
                else {
                    throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
                }
            }
            if let boundWorktreeScopeProof {
                guard await store.validateSessionRootAuthorizations(
                    boundWorktreeScopeProof.authorizations,
                    requireOpenWatcherIngress: false
                ) == nil else {
                    throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
                }
            }
            try Task.checkCancellation()
            if let boundWorktreeScopeProof {
                guard boundWorktreeScopeProof.isGenerationCurrent,
                      lease.rootsAreCurrent,
                      connection.lookupSource.worktreeBindings == command.writer.session.worktreeBindings
                else {
                    throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
                }
            } else if let lifetime {
                guard lifetime.isGenerationCurrent(),
                      lease.rootsAreCurrent,
                      connection.lookupSource.worktreeBindings == command.writer.session.worktreeBindings
                else {
                    throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
                }
            }
            guard let current,
                  lease.rootsAreCurrent,
                  workspaceActivation === activation,
                  command.isCurrent,
                  !requiresConnection || hostFileCommand(connection)?.identity == command.identity,
                  !requiresActiveCatalog || (route.catalogHandle == handle && !route.isClosing && stopFence.permitsStart(of: command.writer.session)),
                  connection.lookupSource.worktreeBindings == command.writer.session.worktreeBindings,
                  !frozenOrigin || current.document.metadata.customStoragePath == lease.snapshot.document.metadata.customStoragePath,
                  !frozenOrigin || current.document.metadata.consolidatedIntoWorkspaceID == nil,
                  current.health != .removed,
                  !requiresWritableWorkspace || current.health.acceptsMutations,
                  current.document.fileURL == lease.snapshot.document.fileURL,
                  current.document.metadata.canonicalLoadableRepoPathSet == originalPaths,
                  let currentTab = activation.executionTab(in: current, command: command),
                  frozenOrigin || currentTab.selection == (selectionCommit.selection ?? tab.selection)
            else { throw MCPFileToolAuthorityFailure.superseded }
            return current
        }
        let currentWorkspace: @AgentSessionActor @Sendable () async throws -> DomainWorkspaceSnapshot = { try await validate(true) }
        let retainedWorkspace: @AgentSessionActor @Sendable () async throws -> DomainWorkspaceSnapshot = { try await validate(false) }
        _ = try await currentWorkspace()
        return .init(lease: lease, tab: tab, lookup: lookup, command: command, connection: connection, savedContextRevision: savedContextRevision, requireRetainedWorkspace: retainedWorkspace, selectionCommit: selectionCommit, currentWorkspace: currentWorkspace, worktreeScopeIsCurrent: worktreeScopeIsCurrent)
    }

    func executeHostApplyEdits(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        guard let activation = workspaceActivation, let interactions = scope.installedInteractions,
              MCPDomainMutationCommitContext.controller != nil
        else {
            throw MCPFileToolAuthorityFailure.unavailable
        }
        let origin = try await captureHostFileInvocation(invocation)
        guard await ServerNetworkManager.shared.runPurpose(for: origin.connection.connectionID) == .agentModeRun else {
            throw MCPFileToolAuthorityFailure.unavailable
        }
        let requireCurrent = origin.requireCurrent
        let selection = origin.lookup.physicalizeSelection(origin.tab.selection)
        let context = MCPApplyEditsToolProvider.ExecutionContext(
            metadata: invocation.metadata, workspaceID: origin.command.identity.workspaceID, tabID: origin.tab.id,
            store: origin.lease.resources.files, lookup: origin.lookup, approvalStore: interactions.approvalStore,
            approvalScope: ApplyEditsApprovalScope(windowID: routeID, tabID: origin.tab.id),
            selectedPaths: { Set(selection.selectedPaths) }, requireCurrent: requireCurrent,
            selectCreated: { file in
                guard let file else { return "The file was written, but it is not yet indexed for selection." }
                let path = file.standardizedFullPath
                var slices = selection.slices
                slices.removeValue(forKey: path)
                let updated = origin.lookup.logicalizeSelection(.init(
                    selectedPaths: selection.selectedPaths.contains(path) ? selection.selectedPaths : selection.selectedPaths + [path],
                    manualCodemapPaths: selection.manualCodemapPaths, slices: slices, codemapAutoEnabled: selection.codemapAutoEnabled
                ))
                do {
                    let current = try await origin.currentWorkspace()
                    _ = try await activation.commitHostSelection(
                        updated, replacing: origin.tab.selection, in: current, command: origin.command,
                        connectionID: origin.connection.connectionID, validatesOrigin: {
                            do { try await requireCurrent()
                                return true
                            } catch { return false }
                        }
                    )
                    return nil
                } catch { return "The file was written, but the originating selection changed before it could be updated." }
            }
        )
        return try await MCPApplyEditsToolProvider.execute(args: args) { context }
    }
}
