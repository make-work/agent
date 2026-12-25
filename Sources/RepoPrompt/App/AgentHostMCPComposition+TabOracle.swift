import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

/// The models that work for an outside app.
@MainActor
struct MCPTabProviders {
    /// The models that can answer an Oracle question.
    let isAvailable: (AIModel) -> Bool
    let runtime: OracleHeadlessRuntime
    /// The agents that can collect context. Nil while they are still being checked.
    let discoveryAgents: @MainActor () async -> AgentModelCatalog.AvailabilityContext?
    /// What a started or continued Agent chat runs with.
    let agents: AppSavedAgentSessionExecution.ProviderEnvironment
    /// Starts the agent that collects context. Nil starts the one from the settings.
    var makeDiscovery: ((
        ContextBuilderResolvedRunAuthority, MCPRunRoutingCleanupReceipt,
        @escaping @MainActor @Sendable () async throws -> MCPRunRoutingCleanupReceipt
    ) -> HeadlessAgentProvider)?
}

extension MCPTabProviders {
    init(
        settings: APISettingsViewModel,
        makeDiscovery: ((
            ContextBuilderResolvedRunAuthority, MCPRunRoutingCleanupReceipt,
            @escaping @MainActor @Sendable () async throws -> MCPRunRoutingCleanupReceipt
        ) -> HeadlessAgentProvider)? = nil
    ) async throws {
        try await settings.awaitInitialCLIAvailability()
        let resources = await AppSavedAgentSessionExecution.liveProviderResources()
        self.init(
            isAvailable: { settings.oracleModelIsAvailable($0) },
            runtime: OracleHeadlessRuntime(aiQueriesService: settings.aiQueriesService),
            discoveryAgents: {
                await settings.validateCachedContextBuilderProvidersIfNeeded()
                return settings.isContextBuilderProviderValidationComplete ? settings.contextBuilderRestorationAvailabilityContext : nil
            },
            agents: .init(resources: resources, settings: settings),
            makeDiscovery: makeDiscovery
        )
    }
}

extension MCPBoundTab {
    var chatStorage: ChatDataService {
        ChatDataService(workspaceStorageDirectory: route.workspaceStorageDirectory)
    }

    // MARK: Sending

    func executeOracleSend(_ args: [String: Value], resources: MCPTabClientResources) async throws -> Value {
        guard let connection, let context else { throw MCPFileToolAuthorityFailure.unavailable }
        let request = try MCPOracleToolService.parseSend(args)
        let deadline = editorDeadline
        // The question can go on with another tab's chat, so note the open editors of every tab.
        let windows = MCPRoutingInventory.shared.snapshot.windows
        let original = try await content(resources).basis(lookupSource, resources: resources)
        let ticket = try await MCPTabContent.onMainActor(before: deadline) {
            try OracleHistoryAdmission.shared.capture(workspaceID: workspaceID)
        }
        guard let ticket else { throw MCPTabContent.editorTimeout }
        try await requireCurrent()
        let tab = if let chatID = request.chatID { try await moved(to: chatID, before: deadline, resources: resources) } else { self }
        let basis: MCPTabContent.Basis, reading: MCPTabContent.Reading
        do {
            basis = tab.context == context ? original : try await tab.content(resources).basis(tab.lookupSource, resources: resources)
            reading = try await tab.content(resources).read(
                flushingSelection: tab.lookupSource.worktreeBindings.isEmpty, deadline: deadline,
                editors: tab.content(resources).editorIDs(in: windows)
            )
            try await tab.content(resources).validate(basis, reading: reading)
        } catch {
            // Nothing was asked, so the client stays in the tab it had.
            if tab.context != context, let moved = tab.connection?.tab {
                route.undoMove(of: connection, clientName: invocation.metadata.clientName, to: moved)
            }
            throw error
        }
        return try await tab.send(request, ticket: ticket, reading: reading, basis: basis, resources: resources)
    }

    /// Going on with a chat of another tab moves the client to that tab. A call that names a tab
    /// stays there, and so does one for an Agent's chat; the send then refuses the chat.
    private func moved(
        to chatID: String, before deadline: ContinuousClock.Instant, resources: MCPTabClientResources
    ) async throws -> MCPBoundTab {
        guard let connection, let tabID, invocation.metadata.tabContextHint == nil else { return self }
        let workspace = try await content(resources).workspace()
        guard let chat = try await chatStorage.findSession(for: workspace, id: chatID),
              chat.agentModeSessionID == nil, chat.agentModeRunID == nil, chat.composeTabID != tabID,
              let tab = workspace.composeTabs.first(where: { $0.id == chat.composeTabID }) else { return self }
        let target = DomainContextIdentity(workspaceID: workspace.id, contextID: tab.id)
        let checkout: AgentSessionWorktreeBindingState = if let sessionID = tab.activeAgentSessionID {
            await resources.checkoutState(of: sessionID, in: target)
        } else {
            .notApplicable
        }
        try await requireCurrent()
        let next = route.tabSnapshot(tab, workspaceID: workspace.id, checkout: checkout)
        do {
            guard try await MCPTabContent.onMainActor(before: deadline, { await follow(next) }) != nil else {
                throw MCPTabContent.editorTimeout
            }
            guard case let .boundTab(moved) = await route.toolOrigin(invocation), moved.context == target else {
                throw MCPFileToolAuthorityFailure.superseded
            }
            return moved
        } catch {
            route.undoMove(of: connection, clientName: invocation.metadata.clientName, to: next)
            throw error
        }
    }

    /// Moves the client to another tab of the workspace. One that has moved on by itself stays there.
    @MainActor
    func follow(_ tab: MCPTabContextSnapshot) async {
        await route.bindTabClient(
            connectionID, clientName: invocation.metadata.clientName, to: tab,
            onlyIf: { holdsTab && (hasTab || route.runRouteBindings.tabContextByConnectionID[connectionID] == nil) }
        )
    }

    private func send(
        _ request: MCPOracleToolService.SendRequest, ticket: OracleHistoryAdmission.Ticket,
        reading: MCPTabContent.Reading, basis: MCPTabContent.Basis, resources: MCPTabClientResources
    ) async throws -> Value {
        guard let tabID else { throw MCPFileToolAuthorityFailure.unavailable }
        let content = content(resources)
        let source = try await source(resources, basis: basis)
        let workspace = try WorkspaceModel.sessionWorkspace(from: source.lease.snapshot.document)
        var context = try await OracleSendTabContext(
            tabID: tabID, workspaceID: workspace.id, origin: .oracleSend,
            packaging: .init(
                sourceTabID: tabID, sourceWorkspaceID: workspace.id,
                sourceSelectionRevision: source.lease.snapshot.revisions.workingRevision,
                sourceAgentSessionID: nil, sourceAgentRunID: nil,
                promptText: reading.text, selection: reading.selection, lookupContext: source.lookup,
                reviewGitContext: reviewGitContext(workspace, source: source, selection: reading.selection, resources: resources),
                provenance: .direct
            ),
            attachments: MCPOracleToolService.loadOracleImages(
                request.attachments, store: source.files, lookupContext: source.lookup, sessionAttachmentPaths: []
            )
        )
        context.historyTicket = ticket
        if let checkout = source.checkout {
            context.worktreeScopeIsCurrent = { @MainActor @Sendable in await checkout.isCurrent() }
        }
        let destination = try request.exportResponse ? GeneratedOracleExportFileWriter.makeOracleExportDestination(
            workspaceID: workspace.id, repoPaths: workspace.repoPaths, windowID: route.identity.routeID,
            tabID: tabID, lookupContext: source.lookup
        ) : nil

        let answer = try await ask(
            request, context: context, reading: reading, workspace: workspace, source: source, resources: resources
        )
        if let chatID = answer.chatID { try? await content.setActiveChat(chatID, from: self, basis: source.basis) }
        var reply = answer.reply
        if request.exportResponse {
            let writer = GeneratedOracleExportFileWriter(store: source.files, requireCreateAuthority: { try await requireCurrent(source) })
            reply = try await MCPOracleToolService.export(reply, of: request, to: destination) { try await writer.exportOracleResponse($0) }
        }
        await report("complete", "Oracle complete")
        try await requireCurrent(source)
        return .object(reply)
    }

    /// Oracle publishes its chats on the main actor, for Agents and outside apps alike. The files
    /// are read and the model is asked elsewhere.
    @MainActor
    private func ask(
        _ request: MCPOracleToolService.SendRequest, context: OracleSendTabContext, reading: MCPTabContent.Reading,
        workspace: WorkspaceModel, source: Source, resources: MCPTabClientResources
    ) async throws -> (reply: [String: Value], chatID: UUID?) {
        guard let tabID else { throw MCPFileToolAuthorityFailure.unavailable }
        // Chats of outside apps belong to no Agent.
        let history = OracleConversationHistory(
            workspace: workspace, data: chatStorage, tabID: tabID, sessionID: nil, runID: nil
        )
        var args = request.chatArgs
        args["chat_id"] = switch request.route {
        case .start: nil
        case let .continuation(chatID): .string(chatID)
        case .implicitContinuation: try await history.continued(from: reading.activeChatID).map { .string($0.id.uuidString) }
        }
        let providers = try await resources.providers()
        let requireSource: @MainActor @Sendable () async throws -> Void = { try await requireCurrent(source) }
        let execution = try await OracleConversationExecution(
            store: AppDomainRuntimeComposition.shared.oracleConversationStore,
            groupRuntime: AppDomainRuntimeComposition.shared.oracleGroupRuntime,
            history: history,
            resolver: oracleResolver(providers, reading: reading, workspace: workspace),
            runtime: providers.runtime, files: source.files, requireCurrent: requireSource,
            requireSavable: { try await requireSavable(source) }
        )
        try await requireSource()
        await report("starting", "Starting Oracle...")
        let chatArgs = args
        let reply = try await MCPToolHeartbeat.runProgress(
            connectionID: connectionID, tool: MCPWindowToolName.oracleSend, stage: "waiting",
            message: "Waiting for Oracle response...", invocation: invocation
        ) { try await execution.send(chatArgs, context: context) }
        let chat = try? await history.lookup(reply["chat_id"]?.stringValue)
        return (reply, chat?.id)
    }

    /// Uses the stored prompts that the tab's current chat has selected.
    @MainActor
    func oracleResolver(
        _ providers: MCPTabProviders, reading: MCPTabContent.Reading?, workspace: WorkspaceModel
    ) async throws -> OracleExecutionResolver {
        let chatPrompts: [UUID]? = if let selected = reading?.chatPromptIDs {
            selected
        } else if let activeChatID = reading?.activeChatID, let tabID {
            try await chatStorage.activeOraclePromptSelection(chatID: activeChatID, tabID: tabID, workspace: workspace)
        } else {
            nil
        }
        return OracleExecutionResolver(
            resolveModel: AIModel.fromModelName,
            isModelAvailable: providers.isAvailable,
            capturePromptConfiguration: { preset, mode in
                try OraclePromptPackaging.configuration(preset: preset, mode: mode, workspace: workspace, chatSelection: chatPrompts)
            }
        )
    }

    private func report(_ stage: String, _ message: String) async {
        await ServerNetworkManager.shared.sendProgress(
            for: connectionID, tool: MCPWindowToolName.oracleSend, kind: .stage, stage: stage, message: message
        )
    }

    // MARK: Models and chats

    func executeOracleUtils(_ args: [String: Value], resources: MCPTabClientResources) async throws -> Value {
        let utility = try MCPOracleToolService.parseUtility(args)
        try await requireCurrent()
        switch utility {
        case .models:
            return try await models(resources)
        case let .sessions(request):
            let content = content(resources)
            let workspace = try await content.workspace()
            let tabID = request.inTab ? request.tabID ?? self.tabID : nil
            if request.inTab, tabID == nil {
                throw MCPError.invalidParams("scope=tab requires an active compose tab or an explicit context_id")
            }
            let listed = try await chatStorage.recentSessions(for: workspace, limit: request.limit, composeTabID: tabID)
            let chats = await content.chats(in: workspace)
            try await requireCurrent()
            return .object(MCPOracleToolService.sessionsReply(
                listed, inTab: request.inTab, tabID: tabID, shown: chats.shown, active: { chats.active[$0] }
            ))
        }
    }

    @MainActor
    private func models(_ resources: MCPTabClientResources) async throws -> Value {
        let providers = try await resources.providers()
        let profile = resources.settings.effectiveAgentModelsProfile(workspaceID: workspaceID)
        return .string(MCPOracleToolService.modelsText(
            planningModelRaw: profile.planningModelRaw ?? "", workspaceID: workspaceID, isAvailable: providers.isAvailable
        ))
    }
}
