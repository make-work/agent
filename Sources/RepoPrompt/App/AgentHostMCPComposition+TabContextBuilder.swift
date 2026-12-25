import Foundation
import MCP
import os
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

extension MCPBoundTab {
    /// Collects context for the tab, saves it there and, if asked, answers from it.
    func executeContextBuilder(_ args: [String: Value], resources: MCPTabClientResources) async throws -> Value {
        let request = try MCPContextBuilderRequest(args)
        if let refusal = resources.settings.optionalFeatures().refusal(for: .contextBuilder) {
            throw MCPError.invalidRequest(refusal)
        }
        let captured = try await capture([:], deadline: editorDeadline, resources: resources)
        // Its helper reads and searches.
        try captured.origin.requireEveryFolder()
        try await requireCurrent(captured.origin)
        let reply = try await ContextBuilderExecutionService.whileSwitchedOn(settings: resources.settings) {
            try await build(request, from: captured, resources: resources)
        }
        try await requireCurrent(captured.origin)
        return reply
    }

    /// Runs on the main actor, as it does for Agents. The files are read and the models work elsewhere.
    @MainActor
    private func build(
        _ request: MCPContextBuilderRequest, from captured: Capture, resources: MCPTabClientResources
    ) async throws -> Value {
        let workspace = captured.workspace
        let tab = captured.tab
        let destination = try request.exportResponse ? GeneratedOracleExportFileWriter.makeOracleExportDestination(
            workspaceID: workspace.id, repoPaths: workspace.repoPaths, windowID: route.identity.routeID,
            tabID: tab.id, lookupContext: captured.lookup
        ) : nil
        let providers = try await resources.providers()
        let resolver = try await oracleResolver(
            providers, reading: request.responseType?.wantsResponse == true ? captured.prompt : nil, workspace: workspace
        )
        let agents = await providers.discoveryAgents()
        let snapshot = MCPTabContextSnapshot(
            tabID: tab.id, windowID: route.identity.routeID, workspaceID: workspace.id, promptText: tab.promptText,
            selection: tab.selection, selectedMetaPromptIDs: tab.selectedMetaPromptIDs,
            selectedContextBuilderPromptIDs: tab.contextBuilder.selectedContextBuilderPromptIDs, tabName: tab.name, runID: nil,
            activeAgentSessionID: lookupSource.activeAgentSessionID,
            worktreeBindingState: lookupSource.worktreeBindingState, explicitlyBound: false
        )
        // The helper can only ask the user something in a chat that is open.
        let interactiveChat = await AgentRunHostAdmission.admittedInteractiveWriterIdentity(
            workspaceID: workspace.id, sessionID: lookupSource.activeAgentSessionID
        )
        let authority = try await ContextBuilderExecutionService.reportingModelErrors {
            try await ContextBuilderExecutionService.resolveAuthority(
                identity: .init(workspaceID: workspace.id, tabID: tab.id), nestedTabContext: snapshot, workspaceContext: nil,
                workspace: workspace, providerRoot: workspace.repoPaths.first.map(captured.lookup.translateInputPath),
                settingsManager: resources.settings,
                validationComplete: agents != nil, availability: agents ?? AgentModelCatalog.AvailabilityContext.none,
                reconciliationGuidance: resources.settings.effectiveAgentModelsProfile(workspaceID: workspace.id).oracleReconciliationGuidance,
                targetIsActive: interactiveChat != nil, responseType: request.responseType?.rawValue, oraclePreset: request.oraclePreset, resolver: resolver
            )
        }
        try await requireCurrent(captured.origin)
        guard !route.contextBuilderRuns.values.contains(where: { ($0 as? TabContextBuilderRun)?.client.tabID == tab.id }) else {
            throw MCPError.invalidRequest("Context Builder is already running for this tab")
        }
        let run = TabContextBuilderRun(
            client: self, captured: captured, tab: tab, snapshot: snapshot, interactiveChat: interactiveChat, authority: authority, resources: resources
        )
        route.contextBuilderRuns[run.id] = run
        defer {
            run.markDiscoveryClosed()
            route.contextBuilderRuns.removeValue(forKey: run.id)
        }
        return try await MCPToolHeartbeat.runProgress(
            connectionID: connectionID, tool: MCPWindowToolName.contextBuilder, stage: "running",
            message: "Context Builder is running...", invocation: invocation
        ) {
            try await run.perform(
                request, destination: destination, contextSource: run.providerContextSource(), callBudget: invocation.budget,
                makeProvider: { receipt, replacement in
                    guard let start = providers.makeDiscovery else {
                        return run.makeProvider(receipt) { [weak run] in
                            let next = try await replacement()
                            run?.resetDiscoveryConnectionForReplacement()
                            return next
                        }
                    }
                    return start(authority, receipt) { [weak run] in
                        let next = try await replacement()
                        run?.resetDiscoveryConnectionForReplacement()
                        return next
                    }
                },
                commitCarrier: run.commitCarrier, validateCommit: { try await run.validateCommit(exact: $0) }
            ) { execution, mode, prompt in
                try await run.generate(execution, mode: mode, prompt: prompt, resolver: resolver, providers: providers)
            }
        }
    }
}

/// Context Builder for an outside app. The helper works on a copy of the tab, which is saved once
/// at the end.
@MainActor
final class TabContextBuilderRun: HostContextBuilderRun, MCPDiscoveryRegistration {
    nonisolated let client: MCPBoundTab
    private let captured: MCPBoundTab.Capture
    private let snapshot: MCPTabContextSnapshot
    private let interactiveChat: AgentSessionRuntimeStore.WriterIdentity?
    private let resources: MCPTabClientResources
    private nonisolated let expectedContext: DomainContextIdentity
    private nonisolated let sourceLease: AgentHostWorkspaceResources.Lease
    private nonisolated let admissionMirror = W25DiscoveryAdmissionMirror()
    private nonisolated let registeredRunIDLock: OSAllocatedUnfairLock<UUID>
    /// The tab's selection once the result was saved. It differs from the run's if the user changed it meanwhile.
    private var savedSelection: StoredSelection?

    init(
        client: MCPBoundTab, captured: MCPBoundTab.Capture, tab: ComposeTabState, snapshot: MCPTabContextSnapshot,
        interactiveChat: AgentSessionRuntimeStore.WriterIdentity?, authority: ContextBuilderResolvedRunAuthority, resources: MCPTabClientResources
    ) {
        self.client = client
        self.captured = captured
        self.snapshot = snapshot
        self.interactiveChat = interactiveChat
        self.resources = resources
        let source = captured.origin
        expectedContext = DomainContextIdentity(workspaceID: client.workspaceID, contextID: tab.id)
        sourceLease = source.lease
        registeredRunIDLock = OSAllocatedUnfairLock(initialState: UUID())
        super.init(
            copyContext: captured.settings, route: client.route, tab: tab, files: source.files, lookup: source.lookup,
            parentConnectionID: client.connectionID,
            originIsCurrent: { source.lease.rootsAreCurrent && client.holdsTab },
            requireCurrent: { try await client.requireCurrent(source) },
            reviewGitContext: captured.reviewGitContext, authority: authority
        )
        registeredRunIDLock.withLock { $0 = id }
    }

    // MARK: The helper

    func markDiscoveryClosed() {
        admissionMirror.markClosed()
    }

    func resetDiscoveryConnectionForReplacement() {
        admissionMirror.resetConnectionForReplacement()
    }

    override func didCommit(connectionID: UUID, receipt: MCPRunRoutingCleanupReceipt) {
        super.didCommit(connectionID: connectionID, receipt: receipt)
        admissionMirror.sync(
            admittedConnectionID: admittedConnectionID,
            detachedConnectionID: detachedConnectionID,
            closedDiscovery: closedDiscovery
        )
    }

    override func detach(
        connectionID: UUID,
        close: MCPConnectionCloseContext,
        delivery: MCPResponseDeliverySnapshot?
    ) -> Bool {
        let detached = super.detach(connectionID: connectionID, close: close, delivery: delivery)
        admissionMirror.sync(
            admittedConnectionID: admittedConnectionID,
            detachedConnectionID: detachedConnectionID,
            closedDiscovery: closedDiscovery
        )
        return detached
    }

    private nonisolated func isAdmitted(_ connection: MCPHostRouteResources.FileReadConnection) -> Bool {
        let runID = registeredRunIDLock.withLock { $0 }
        return !Task.isCancelled
            && client.route.contextBuilderRuns[runID] === self
            && admissionMirror.admits(connection.connectionID)
            && client.route.runRouteBindings.connectionIDByRunID[runID] == connection.connectionID
            && sourceLease.rootsAreCurrent
            && client.holdsTab
            && connection.context == expectedContext
    }

    func accepts(_ connection: MCPHostRouteResources.FileReadConnection) -> Bool {
        isAdmitted(connection)
    }

    func blocksSettlement(of _: ObjectIdentifier) -> Bool {
        false
    }

    func validatedLookup() async throws -> WorkspaceLookupContext {
        try await requireCurrent()
        return lookup
    }

    func providerContextSource() -> MCPHostRouteResources.ProviderContextSource {
        providerContextSource { [unowned self] in
            var helper = snapshot
            helper.runID = id
            return helper
        }
    }

    func execute(name: String, args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        try await executeDiscoveryTool(name: name, args: args, invocation: invocation) {
            if name == MCPWindowToolName.askUser {
                let timeout = authority.configuration.runBehavior.questionTimeoutSeconds
                return try await route.askUser(args, invocation: invocation, defaultTimeout: timeout, comesFromItsRun: false) { [interactiveChat] in
                    await AgentRunHostAdmission.currentInteractiveCommand(for: interactiveChat)
                }
            }
            let connection = try route.fileReadConnection(metadata: invocation.metadata)
            let helper = try await MCPBoundTab(
                route: route, invocation: invocation, connection: connection,
                handle: route.fileReadHandle(for: connection), staging: self
            )
            return try await helper.execute(name: name, args: args, resources: resources)
        }
    }

    /// The run's copy of the tab.
    var staged: MCPTabContent.Reading {
        var reading = captured.prompt
        reading.tab = tab
        return reading
    }

    func stage(_ change: MCPTabFiles.SelectionChange, from helper: MCPBoundTab) async throws -> StoredSelection {
        try await requireCurrent()
        guard helper.holdsTab, let helperConnection = helper.connection, isAdmitted(helperConnection) else {
            throw MCPFileToolAuthorityFailure.superseded
        }
        tab.selection = change(tab.selection)
        return tab.selection
    }

    // MARK: The result

    func commitCarrier() async throws {
        admissionMirror.markClosed()
        try await requireCurrent()
        let chosen = tab.selection
        tab = try await client.content(resources).save(
            tab, replacing: captured.prompt.selection, clearsOverride: usedOutput, from: client, madeFor: captured.origin.basis
        )
        // The answer is about the files the helper chose, whatever the user has selected by now.
        savedSelection = tab.selection
        tab.selection = chosen
    }

    /// Nobody may change the tab's files between saving a review's context and its end.
    func validateCommit(exact: Bool) async throws {
        try await requireCurrent()
        guard current else { throw MCPFileToolAuthorityFailure.superseded }
        guard exact else { return }
        let content = client.content(resources)
        let reading = try await content.read(deadline: .now.advanced(by: MCPTabContent.longRunWait))
        try await content.validate(captured.origin.basis, reading: reading)
        guard reading.selection == savedSelection else { throw MCPFileToolAuthorityFailure.superseded }
    }

    /// The chat belongs to no Agent. It is named after the tab and becomes the tab's current one.
    func generate(
        _ execution: ResolvedOracleExecution, mode: HeadlessMode, prompt: String,
        resolver: OracleExecutionResolver, providers: MCPTabProviders
    ) async throws -> ChatSendReply {
        try execution.validateAvailability(using: providers.isAvailable)
        let workspace = captured.workspace
        let name = tab.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let reply = try await answer(
            execution, mode: mode, prompt: prompt, chatName: name.isEmpty ? "Plan – \(workspace.name)" : name,
            history: OracleConversationHistory(workspace: workspace, data: client.chatStorage, tabID: tab.id, sessionID: nil, runID: nil),
            resolver: resolver, runtime: providers.runtime,
            selectionRevision: captured.origin.lease.snapshot.revisions.workingRevision,
            requireSavable: { [client, origin = captured.origin] in try await client.requireSavable(origin) },
            requireCommit: { try await self.validateCommit(exact: mode == .review) }
        )
        try? await client.content(resources).setActiveChat(reply.chatId, from: client, basis: captured.origin.basis)
        return reply
    }
}
