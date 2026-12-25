import RepoPromptAgentRuntime
import RepoPromptFileSystem
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

//
//  MCPServerViewModel.swift
//  RepoPrompt
//
//  Created by Repo Prompt – MCP integration
//

import AppKit
import Combine
import Foundation
import JSONSchema
import Logging
import MCP
import Ontology
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptRegexCore
import RepoPromptShared
import RepoPromptWorkspaceCore

@MainActor
extension MCPServerViewModel {
    // -----------------------------------------------------------------

    // MARK: Window tool catalog access

    /// -----------------------------------------------------------------
    var windowMCPTools: [Tool] {
        get async {
            // Remote Context Builder can request these tools before the window enables MCP.
            await MCPCanonicalToolSchemaCache.prepareForUse()
            return await windowToolCatalogService.tools
        }
    }

    @MainActor
    var windowMCPToolCatalogService: MCPAppToolCatalogRegistration {
        windowToolCatalogService
    }

    func rebindOracleChatSessionIfNeeded(
        route routeResources: MCPHostRouteResources,
        metadata: RequestMetadata,
        chatIDString: String
    ) throws {
        guard let connectionID = metadata.connectionID,
              let windowID = metadata.windowID,
              let session = oracleVM.resolveSession(id: chatIDString),
              let sessionTabID = session.composeTabID,
              let sessionWorkspaceID = session.workspaceID
        else {
            return
        }
        try rebindToTabIfNeeded(
            route: routeResources,
            connectionID: connectionID,
            clientName: metadata.clientName,
            windowID: windowID,
            targetTabID: sessionTabID,
            targetWorkspaceID: sessionWorkspaceID
        )
    }

    /// Resolve the tab ID for agent mode MCP tool calls.
    /// Uses explicit _tabID arg, then MCP tab context binding, then falls back to active compose tab.
    func resolveTabIDForAgentMode(
        route routeResources: MCPHostRouteResources,
        args: [String: Value],
        connectionID: UUID?
    ) async throws -> UUID {
        // Oracle tools use this only to anchor context packaging to a compose tab;
        // they do not mutate or start the tab's Agent session identity.
        let explicitRaw = rawExplicitTabID(args: args)
        let workspaceTabIDs = Set(workspaceManager?.activeWorkspace?.composeTabs.map(\.id) ?? [])
        let availableTabIDs = workspaceTabIDs.isEmpty
            ? Set(promptVM.currentComposeTabs.map(\.id))
            : workspaceTabIDs
        if let explicitUUID = try Self.resolveExplicitTabIDForAgentMode(
            rawTabID: explicitRaw,
            availableTabIDs: availableTabIDs
        ) {
            return explicitUUID
        }

        let resolvedConnectionID: UUID? = if let connectionID {
            connectionID
        } else {
            await service.currentRequestConnectionID()
        }
        if let resolvedConnectionID,
           let boundTab = boundTabID(route: routeResources, forConnection: resolvedConnectionID),
           composeTabExists(boundTab)
        {
            return boundTab
        }

        if let activeTab = promptVM.activeComposeTabID,
           composeTabExists(activeTab)
        {
            return activeTab
        }

        if let newTab = await promptVM.ensureActiveComposeTab(
            nil,
            creationStrategy: .blank,
            name: nil
        ) {
            return newTab.id
        }

        throw MCPError.invalidParams("No active compose tab available; open or create a tab first.")
    }

    func resolveAgentSessionLifecycleMutationTarget(
        route routeResources: MCPHostRouteResources,
        args: [String: Value],
        connectionID: UUID?,
        intent: AgentSessionLifecycleAuthority.Intent
    ) async throws -> AgentSessionLifecycleAuthority.MutationTarget {
        // 1) Explicit _tabID override (hidden param), validated against real tabs.
        let explicitRaw = rawExplicitTabID(args: args)
        let workspaceTabIDs = Set(workspaceManager?.activeWorkspace?.composeTabs.map(\.id) ?? [])
        let availableTabIDs = workspaceTabIDs.isEmpty
            ? Set(promptVM.currentComposeTabs.map(\.id))
            : workspaceTabIDs
        if let explicitUUID = try Self.resolveExplicitTabIDForAgentMode(
            rawTabID: explicitRaw,
            availableTabIDs: availableTabIDs
        ) {
            let expectedSessionID = if intent == .setStatus {
                workspaceManager?.activeWorkspace?.composeTabs.first(where: { $0.id == explicitUUID })?.activeAgentSessionID
            } else {
                workspaceManager?.composeTab(with: explicitUUID)?.activeAgentSessionID
            }
            return try requireTargetWindow().agentModeViewModel
                .resolveAgentSessionLifecycleMutationTarget(
                    tabID: explicitUUID,
                    expectedSessionID: expectedSessionID,
                    intent: intent
                )
        }

        // 2) Try to get tab from MCP connection context (bound tab)
        let resolvedConnectionID: UUID? = if let connectionID {
            connectionID
        } else {
            await service.currentRequestConnectionID()
        }
        let requiresBoundAgentSessionContext = switch intent {
        case .setStatus, .shareThoughts, .waitForInstruction, .askUser:
            true
        case .createOrContinue, .applyProjection, .providerStart:
            false
        }
        if requiresBoundAgentSessionContext,
           let resolvedConnectionID
        {
            guard let boundContext = routeResources.runRouteBindings.tabContextByConnectionID[resolvedConnectionID],
                  boundContext.windowID == windowID
            else {
                throw MCPError.invalidParams(
                    "The Agent session connection no longer has its bound tab; the operation was not retargeted. Bind the current context again."
                )
            }
            guard composeTabExists(boundContext.tabID) else {
                throw MCPError.invalidParams(
                    "The Agent session's bound tab no longer exists; the operation was not retargeted. Bind the current context again."
                )
            }
            let target = try requireTargetWindow().agentModeViewModel
                .resolveAgentSessionLifecycleMutationTarget(
                    tabID: boundContext.tabID,
                    expectedSessionID: boundContext.activeAgentSessionID,
                    intent: intent
                )
            if intent == .setStatus {
                guard let workspaceID = boundContext.workspaceID, target.workspaceID == workspaceID,
                      target.identity?.sessionID == boundContext.activeAgentSessionID
                else { throw MCPError.invalidParams("The bound session changed before its title could be updated.") }
            }
            return target
        }
        if let resolvedConnectionID,
           let boundContext = routeResources.runRouteBindings.tabContextByConnectionID[resolvedConnectionID],
           boundContext.windowID == windowID
        {
            guard composeTabExists(boundContext.tabID) else {
                throw MCPError.invalidParams(
                    "The Agent session's bound tab no longer exists; the operation was not retargeted. Bind the current context again."
                )
            }
            return try requireTargetWindow().agentModeViewModel
                .resolveAgentSessionLifecycleMutationTarget(
                    tabID: boundContext.tabID,
                    expectedSessionID: boundContext.activeAgentSessionID,
                    intent: intent
                )
        }

        // 3) Fallback to active compose tab in the window
        if let activeTab = promptVM.activeComposeTabID,
           composeTabExists(activeTab)
        {
            return try requireTargetWindow().agentModeViewModel
                .resolveAgentSessionLifecycleMutationTarget(
                    tabID: activeTab,
                    expectedSessionID: nil,
                    intent: intent
                )
        }

        // 4) Create a blank tab as a last resort
        if let newTab = await promptVM.ensureActiveComposeTab(
            nil,
            creationStrategy: .blank,
            name: nil
        ) {
            return try requireTargetWindow().agentModeViewModel
                .resolveAgentSessionLifecycleMutationTarget(
                    tabID: newTab.id,
                    expectedSessionID: newTab.activeAgentSessionID,
                    intent: intent
                )
        }

        throw MCPError.invalidParams("No active compose tab available; open or create a tab first.")
    }

    /// Resolves an explicit `_tabID` from the args, returning nil when not provided.
    /// This does not fall back to the connection-bound or active tab. Run-starting
    /// operations therefore create a fresh session by default.
    func resolveRequestedTabIDForAgentControl(
        args: [String: Value]
    ) throws -> UUID? {
        let workspaceTabIDs = Set(workspaceManager?.activeWorkspace?.composeTabs.map(\.id) ?? [])
        let availableTabIDs = workspaceTabIDs.isEmpty
            ? Set(promptVM.currentComposeTabs.map(\.id))
            : workspaceTabIDs
        return try Self.resolveExplicitTabIDForAgentMode(
            rawTabID: rawExplicitTabID(args: args),
            availableTabIDs: availableTabIDs
        )
    }

    func bindCurrentRequestToTabIfPossible(
        route routeResources: MCPHostRouteResources,
        tabID: UUID,
        metadata: RequestMetadata,
        startExpiry: AgentRunStartExpiry? = nil
    ) async throws {
        guard let connectionID = metadata.connectionID,
              let workspaceID = workspaceManager?.activeWorkspace?.id
        else {
            return
        }
        let preserve = await shouldPreserveAgentRunSourceBinding(route: routeResources, connectionID: connectionID, metadata: metadata)
        if startExpiry?.hasExpired == true {
            return
        }
        if preserve {
            mcpServerViewModelDebugLog("bindCurrentRequestToTabIfPossible preserved agent-run source binding connectionID=\(connectionID) targetTab=\(tabID)")
            return
        }
        try bindTabForConnection(
            route: routeResources,
            connectionID: connectionID,
            clientName: metadata.clientName,
            tabID: tabID,
            workspaceID: workspaceID,
            windowID: windowID
        )
    }

    private func shouldPreserveAgentRunSourceBinding(
        route routeResources: MCPHostRouteResources,
        connectionID: UUID,
        metadata: RequestMetadata
    ) async -> Bool {
        #if DEBUG
            if let hook = test_shouldPreserveAgentRunSourceBinding {
                return await hook(connectionID, metadata)
            }
        #endif
        guard await ServerNetworkManager.shared.runPurpose(for: connectionID) == .agentModeRun else {
            return false
        }
        if (try? resolveTabContextSnapshot(
            route: routeResources,
            from: metadata,
            toolName: "agent_run_source_binding"
        )) != nil {
            return true
        }
        return false
    }

    func requireTargetWindow() throws -> WindowState {
        guard let targetWindow = WindowStatesManager.shared.window(withID: windowID) else {
            throw MCPError.invalidParams("No valid target window found")
        }
        return targetWindow
    }

    func rawExplicitTabID(args: [String: Value]) -> String? {
        guard let rawValue = args["_tabID"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawValue.isEmpty
        else {
            return nil
        }
        return rawValue
    }

    private func rawExplicitContextID(args: [String: Value]) -> String? {
        guard let rawValue = args["context_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawValue.isEmpty
        else {
            return nil
        }
        return rawValue
    }

    private func parseExplicitTabID(args: [String: Value]) -> UUID? {
        guard let rawValue = rawExplicitTabID(args: args) else {
            return nil
        }
        return UUID(uuidString: rawValue)
    }

    private func parseExplicitContextID(args: [String: Value]) -> UUID? {
        guard let rawValue = rawExplicitContextID(args: args) else {
            return nil
        }
        return UUID(uuidString: rawValue)
    }

    private func explicitContextBuilderHint(args: [String: Value], targetWindow: WindowState) throws -> TabContextHint? {
        let rawTabID = rawExplicitTabID(args: args)
        let rawContextID = rawExplicitContextID(args: args)
        let tabID = parseExplicitTabID(args: args)
        let contextID = parseExplicitContextID(args: args)

        if let rawTabID, tabID == nil {
            throw MCPError.invalidParams("Invalid _tabID '\(rawTabID)'. Expected a UUID. Prefer context_id from bind_context op=list for tab-context routing.")
        }
        if let rawContextID, contextID == nil {
            throw MCPError.invalidParams("Invalid context_id '\(rawContextID)'. Expected a UUID from bind_context op=list.")
        }
        if let tabID, let contextID, tabID != contextID {
            throw MCPError.invalidParams("Conflicting context_builder tab hints: context_id '\(contextID.uuidString)' does not match legacy _tabID '\(tabID.uuidString)'. Pass only one, or make them match.")
        }

        guard let resolvedTabID = contextID ?? tabID else {
            return nil
        }
        return TabContextHint(tabID: resolvedTabID, workspaceID: nil, windowID: targetWindow.windowID)
    }

    private func composeTabExists(_ tabID: UUID, in targetWindow: WindowState) -> Bool {
        targetWindow.workspaceManager.composeTab(with: tabID) != nil
    }

    private func composeTabExists(_ tabID: UUID) -> Bool {
        workspaceManager?.composeTab(with: tabID) != nil
    }

    private func existingTabContextBindingAcrossWindows(for connectionID: UUID) -> ConnectionBindingSnapshot? {
        let snapshots = WindowStatesManager.shared.allWindows.map {
            $0.mcpServer.connectionBindingSnapshot(route: $0.mcpServer.routeResources, forConnection: connectionID)
        }
        if let explicit = snapshots.first(where: { $0.bindingKind == .tabContext && $0.explicitlyBound && $0.runID == nil }) {
            return explicit
        }
        if let runScoped = snapshots.first(where: { $0.bindingKind == .tabContext && $0.runID != nil }) {
            return runScoped
        }
        return snapshots.first(where: { $0.bindingKind == .tabContext })
    }

    func resolveContextBuilderTab(
        route routeResources: MCPHostRouteResources,
        args: [String: Value],
        targetWindow: WindowState,
        connectionID: UUID?
    ) async throws -> (
        identity: WorkspaceSelectionIdentity,
        nestedTabContext: TabContextSnapshot,
        agentModeSessionID: UUID?,
        agentModeRunID: UUID?,
        bindCaller: Bool,
        lookupContext: WorkspaceLookupContext,
        workspaceContext: ContextBuilderWorkspaceContext?,
        reviewGitContext: FrozenPromptGitReviewContext
    ) {
        let purpose: MCPRunPurpose = if let connectionID {
            await ServerNetworkManager.shared.runPurpose(for: connectionID)
        } else {
            .unknown
        }

        let explicitHint = try explicitContextBuilderHint(args: args, targetWindow: targetWindow)
        let existingBinding = connectionID.flatMap { existingTabContextBindingAcrossWindows(for: $0) }
        if let existingBinding,
           existingBinding.windowID != targetWindow.windowID
        {
            throw MCPError.invalidParams("context_builder is already bound to tab context \(existingBinding.tabID?.uuidString ?? "unknown") in window \(existingBinding.windowID.map(String.init) ?? "unknown"). Clear or intentionally rebind the connection before targeting a different window.")
        }
        if let existingBinding,
           let explicitHint,
           existingBinding.tabID != explicitHint.tabID
        {
            throw MCPError.invalidParams("Explicit tab context hint for context_builder targets tab \(explicitHint.tabID), but this connection is already bound to tab \(existingBinding.tabID?.uuidString ?? "unknown"). Clear or intentionally rebind the connection before targeting a different tab context.")
        }
        if purpose == .agentModeRun, explicitHint != nil {
            throw MCPError.invalidParams("Agent Mode context_builder cannot replace the invoking run-scoped tab context with an explicit context_id. Retry without an explicit context override.")
        }

        let clientName: String? = if let connectionID {
            await ServerNetworkManager.shared.clientIdentifier(forConnection: connectionID)
        } else {
            await service.currentRequestClientName()
        }

        do {
            let resolution = try targetWindow.mcpServer.resolveTabContext(
                route: targetWindow.mcpServer.routeResources,
                connectionID: connectionID,
                clientName: clientName,
                providedWindowID: targetWindow.windowID,
                explicitHint: explicitHint,
                toolName: MCPWindowToolName.contextBuilder,
                runPurpose: purpose
            )
            guard case let .tabContextSnapshot(resolvedContext, source) = resolution else {
                throw MCPError.invalidParams("context_builder requires a tab context snapshot.")
            }
            let context = await targetWindow.mcpServer.stabilizedVirtualContext(
                for: resolvedContext
            )
            guard composeTabExists(context.tabID, in: targetWindow) else {
                throw MCPError.invalidParams("Tab context '\(context.tabID.uuidString)' is not available in window \(targetWindow.windowID).")
            }
            let shouldBindCaller = source == .explicitHint && purpose != .agentModeRun && connectionID != nil
            let workspaceContext: ContextBuilderWorkspaceContext?
            if purpose == .agentModeRun {
                guard let workspaceID = context.workspaceID,
                      let workspace = targetWindow.workspaceManager.workspaces.first(where: { $0.id == workspaceID })
                else {
                    throw MCPError.invalidParams(ContextBuilderWorkspaceContextError.readiness(
                        WorkspaceRootReadinessFailure(reason: .workspaceUnavailable, expectedCount: 0, loadedCount: 0, missingCount: 0)
                    ).localizedDescription)
                }
                do {
                    workspaceContext = try await ContextBuilderWorkspaceContext.resolve(
                        from: context,
                        workspaceRepoPaths: workspace.repoPaths,
                        workspaceDirectoryPath: targetWindow.workspaceManager.workspaceDirectory(for: workspace).path,
                        workspaceManager: targetWindow.workspaceManager
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw MCPError.invalidParams(error.localizedDescription)
                }
            } else {
                workspaceContext = nil
            }

            let lookupContext: WorkspaceLookupContext
            if let workspaceContext {
                lookupContext = workspaceContext.lookupContext
            } else if let workspaceID = context.workspaceID,
                      workspaceID != targetWindow.workspaceManager.activeWorkspaceID
            {
                guard let workspace = targetWindow.workspaceManager.workspaces.first(where: { $0.id == workspaceID }) else {
                    throw MCPError.invalidParams("The inactive Context Builder workspace is no longer available.")
                }
                let canonicalPaths = Set(StandardizedPath.canonicalWorkspaceRootPaths(
                    workspace.isSystemWorkspace ? [] : workspace.repoPaths
                ))
                let loadedPaths = await Set(
                    targetWindow.promptManager.workspaceFileContextStore.rootRefs(scope: .allLoaded)
                        .compactMap { StandardizedPath.canonicalWorkspaceRootPath($0.fullPath) }
                )
                guard !canonicalPaths.isEmpty, canonicalPaths.isSubset(of: loadedPaths) else {
                    throw MCPError.invalidParams(
                        "The resolved Context Builder workspace projection is unavailable. Reload the target workspace before retrying."
                    )
                }
                lookupContext = WorkspaceLookupContext(
                    rootScope: .sessionBoundWorkspace(
                        canonicalRootPaths: canonicalPaths,
                        physicalRootPaths: []
                    ),
                    bindingProjection: nil
                )
            } else {
                lookupContext = try await targetWindow.mcpServer.resolveFileToolLookupContext(
                    route: targetWindow.mcpServer.routeResources,
                    tabID: context.tabID,
                    workspaceID: context.workspaceID
                )
            }
            let reviewGitContext = if let workspaceContext {
                workspaceContext.reviewGitContext
            } else {
                await targetWindow.promptManager.freezePromptGitReviewContext(
                    workspaceID: context.workspaceID,
                    tabID: context.tabID,
                    sessionID: context.activeAgentSessionID,
                    bindings: context.worktreeBindings,
                    base: "HEAD"
                )
            }
            let agentModeSessionID = purpose == .agentModeRun ? context.activeAgentSessionID : nil
            let agentModeRunID = purpose == .agentModeRun ? context.runID : nil
            guard let workspaceID = context.workspaceID else {
                throw MCPError.invalidParams("context_builder resolved a tab without workspace authority.")
            }
            var nestedTabContext = context
            nestedTabContext.frozenLookupContext = lookupContext
            return (
                WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: context.tabID),
                nestedTabContext,
                agentModeSessionID,
                agentModeRunID,
                shouldBindCaller,
                lookupContext,
                workspaceContext,
                reviewGitContext
            )
        } catch {
            if explicitHint != nil || existingBinding != nil || purpose == .agentModeRun {
                throw error
            }
        }

        // Context Builder fresh-tab fallback: non-Agent MCP calls with no explicit,
        // bound, or exact run-scoped invoking tab context get an isolated background tab.
        guard let createdTab = await targetWindow.promptManager.createBackgroundComposeTab(
            strategy: .blank,
            name: nil
        ) else {
            throw MCPError.internalError("Failed to create compose tab.")
        }
        let reviewGitContext = await targetWindow.promptManager.freezePromptGitReviewContext(
            workspaceID: targetWindow.workspaceManager.activeWorkspace?.id,
            tabID: createdTab.id,
            base: "HEAD"
        )
        guard let activeWorkspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace is available for a fresh Context Builder tab.")
        }
        var nestedTabContext = TabContextSnapshot(
            tabID: createdTab.id,
            windowID: targetWindow.windowID,
            workspaceID: activeWorkspace.id,
            promptText: createdTab.promptText,
            selection: createdTab.selection,
            selectedMetaPromptIDs: createdTab.selectedMetaPromptIDs,
            selectedContextBuilderPromptIDs: createdTab.contextBuilder.selectedContextBuilderPromptIDs,
            tabName: createdTab.name,
            runID: nil,
            activeAgentSessionID: createdTab.activeAgentSessionID,
            explicitlyBound: true
        )
        nestedTabContext.frozenLookupContext = .visibleWorkspace
        return (
            WorkspaceSelectionIdentity(workspaceID: activeWorkspace.id, tabID: createdTab.id),
            nestedTabContext,
            nil,
            nil,
            true,
            .visibleWorkspace,
            nil,
            reviewGitContext
        )
    }

    /// Runs an async operation with periodic heartbeat emissions to prevent agent timeouts.
    func withHeartbeat<T: Sendable>(
        connectionID: UUID?,
        tool: String,
        stage: String,
        message: String,
        interval: Duration = .seconds(30),
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await MCPToolHeartbeat.runProgress(
            connectionID: connectionID, tool: tool, stage: stage, message: message,
            invocation: service.captureInvocationContext(toolName: tool), interval: interval,
            operation: operation
        )
    }

    #if DEBUG
        func installStageProgressSinkForTesting(
            _ sink: MCPAppPhysicalCapabilityAdapters.SendStageProgress?
        ) {
            stageProgressSinkForTesting = sink
        }
    #endif

    /// Sends a stage progress notification for the current connection.
    func sendStageProgress(connectionID: UUID?, tool: String, stage: String, message: String) async {
        #if DEBUG
            await stageProgressSinkForTesting?(connectionID, tool, stage, message)
        #endif
        guard let connectionID else { return }
        await ServerNetworkManager.shared.sendProgress(
            for: connectionID,
            tool: tool,
            kind: .stage,
            stage: stage,
            message: message
        )
    }

    #if DEBUG
        struct DebugTabTarget {
            let connectionID: UUID
            let runID: UUID?
            let agentSessionID: UUID?
            let workspaceID: UUID?
            let tabID: UUID
            let bindingGeneration: UInt64
        }

        @MainActor
        func debugResolveTabTargets(
            targetConnectionID: UUID?,
            agentSessionID: UUID?,
            tabID: UUID?,
            expectedRunID: UUID?
        ) -> [DebugTabTarget] {
            let bindings = routeResources.runRouteBindings
            return bindings.tabContextByConnectionID.snapshot.compactMap { connectionID, context in
                guard context.windowID == windowID else { return nil }
                if let targetConnectionID, connectionID != targetConnectionID { return nil }
                if targetConnectionID == nil {
                    guard let agentSessionID, let tabID,
                          context.activeAgentSessionID == agentSessionID,
                          context.tabID == tabID
                    else { return nil }
                }
                if let expectedRunID, context.runID != expectedRunID { return nil }
                if let runID = context.runID,
                   bindings.connectionIDByRunID[runID] != connectionID || bindings.connectionIDToRunID[connectionID] != runID
                {
                    return nil
                }
                return DebugTabTarget(
                    connectionID: connectionID, runID: context.runID, agentSessionID: context.activeAgentSessionID,
                    workspaceID: context.workspaceID, tabID: context.tabID,
                    bindingGeneration: context.bindingGeneration
                )
            }.sorted { $0.connectionID.uuidString < $1.connectionID.uuidString }
        }

        @MainActor
        func debugApplyEditsRebaseProbeLookupContext(
            for target: DebugTabTarget
        ) async -> WorkspaceLookupContext {
            await resolveFileToolLookupContext(route: routeResources, from: RequestMetadata(
                connectionID: target.connectionID,
                clientName: nil,
                windowID: windowID,
                runPurpose: .agentModeRun
            ))
        }
    #endif
}
