import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptMCPToolOutput
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// What a route needs to serve an outside app, which brings no Agent session of its own.
struct MCPTabClientResources {
    typealias ProvidersFactory = @MainActor () async throws -> MCPTabProviders

    let store: DomainWorkspaceStore
    let settings: GlobalSettingsStore
    /// The workspace's loaded folders. Whoever supplies the lease keeps and releases it.
    let lease: @Sendable (DomainContextIdentity) async throws -> AgentHostWorkspaceResources.Lease
    /// Published synchronously so a commit can check the generation without yielding.
    let checkout: @Sendable (_ sessionID: UUID, DomainContextIdentity) -> (state: AgentSessionWorktreeBindingState, generation: UInt64)
    /// Finds the checkout of a chat that isn't loaded, so that `checkout` knows it.
    var loadCheckout: @Sendable (_ sessionID: UUID, DomainContextIdentity) async -> Void = { _, _ in }
    let providers: ProvidersFactory
    /// The Git diff files that a client's own `git` calls offered it for selection.
    let gitArtifactAdvertisements = MCPGitArtifactAdvertisementRegistry()
    let tokenCounts = MCPTabTokenCounts()

    var pathDisplay: FilePathDisplay {
        FilePathDisplay(rawValue: settings.filePathDisplayOptionRaw()) ?? .full
    }

    /// The chat a tab has now, and the checkout that chat works in.
    func lookupSource(of tab: MCPTabContent) async throws -> AgentWorkspaceLookupContextSource {
        guard let context = tab.context, let chat = try await tab.chat() else {
            return .init(activeAgentSessionID: nil, worktreeBindingState: .notApplicable)
        }
        return await .init(activeAgentSessionID: chat, worktreeBindingState: checkoutState(of: chat, in: context))
    }

    func checkoutState(of chat: UUID, in context: DomainContextIdentity) async -> AgentSessionWorktreeBindingState {
        await loadCheckout(chat, context)
        return checkout(chat, context).state
    }
}

/// Caches `keepsAvailableFolders: true` workspace leases for outside-app calls on a window route,
/// renewing a lease when its roots change or a missing folder returns.
private actor MCPTabClientLeaseCache {
    private struct Entry {
        let lease: AgentHostWorkspaceResources.Lease
        let attachment: AgentHostWorkspaceResources.RuntimeAttachment?
        let paths: [String]
    }

    private let store: DomainWorkspaceStore
    private let contexts: DomainContextStore
    private let settings: GlobalSettingsStore
    private let workspaceRuntimeRegistry: WorkspaceRuntimeRegistry?
    private let fallbackFileStore: WorkspaceFileContextStore
    private var entries: [UUID: Entry] = [:]

    init(
        store: DomainWorkspaceStore,
        contexts: DomainContextStore,
        settings: GlobalSettingsStore,
        workspaceRuntimeRegistry: WorkspaceRuntimeRegistry?,
        fallbackFileStore: WorkspaceFileContextStore
    ) {
        self.store = store
        self.contexts = contexts
        self.settings = settings
        self.workspaceRuntimeRegistry = workspaceRuntimeRegistry
        self.fallbackFileStore = fallbackFileStore
    }

    func lease(for context: DomainContextIdentity) async throws -> AgentHostWorkspaceResources.Lease {
        let workspaceID = context.workspaceID
        let (snapshot, snapshotAuthority): (DomainWorkspaceSnapshot?, AgentHostWorkspaceResources.SnapshotAuthority) =
            if let canonical = await store.canonicalWorkspaceSnapshot(workspaceID) {
                (canonical, .canonical)
            } else {
                await (store.workspaceSnapshot(workspaceID), .readOverlay)
            }
        guard let snapshot, snapshot.health != .removed else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        let paths = snapshot.document.metadata.canonicalLoadableRepoPaths
        if let cached = entries[workspaceID],
           cached.lease.rootsAreCurrent,
           cached.lease.snapshotAuthority == snapshotAuthority,
           cached.paths == paths
        {
            if cached.lease.hasEveryFolder {
                return cached.lease
            }
            let loaded = Set(cached.lease.roots.compactMap { StandardizedPath.canonicalWorkspaceRootPath($0.fullPath) })
            let missing = paths.filter { !loaded.contains($0) }
            let probe = WorkspaceRootDirectoryProbe()
            var anyReturned = false
            for path in missing {
                if await (try? probe.run(paths: [path], attemptID: UUID(), checkpoint: nil)) == nil {
                    anyReturned = true
                    break
                }
            }
            if !anyReturned {
                return cached.lease
            }
        }
        let resources: AgentHostWorkspaceResources = if let workspaceRuntimeRegistry {
            await AgentHostWorkspaceResources.attach(
                workspaceID: workspaceID, rootPaths: paths, registry: workspaceRuntimeRegistry, contexts: contexts
            )
        } else {
            await AgentHostWorkspaceResources(files: fallbackFileStore, contexts: contexts)
        }
        let fileSystemSettings = settings.fileSystemSettingsSnapshot()
        do {
            let lease = try await resources.prepareVisibleWorkspace(
                snapshot, fileSystemSettings: fileSystemSettings, keepsAvailableFolders: true,
                authority: snapshotAuthority, isCurrent: { true }
            )
            let previous = await entries.updateValue(
                Entry(lease: lease, attachment: resources.runtimeAttachment, paths: paths),
                forKey: workspaceID
            )
            if let previous {
                await previous.lease.release()
                await previous.attachment?.release()
            }
            return lease
        } catch {
            await resources.releaseRuntimeAttachment()
            throw error
        }
    }

    func releaseAll() async {
        let drained = entries
        entries.removeAll()
        for entry in drained.values {
            await entry.lease.release()
            await entry.attachment?.release()
        }
    }
}

extension MCPTabClientResources {
    /// Serves the checkouts the app's own chats work in.
    init(
        store: DomainWorkspaceStore, settings: GlobalSettingsStore, chats: AgentSessionRuntimeStore,
        lease: @escaping @Sendable (DomainContextIdentity) async throws -> AgentHostWorkspaceResources.Lease,
        providers: @escaping ProvidersFactory
    ) {
        self.init(store: store, settings: settings, lease: lease, checkout: { sessionID, context in
            let checkout = chats.checkout(of: sessionID, in: context.workspaceID)
            return (checkout.state, checkout.generation)
        }, loadCheckout: { sessionID, context in
            _ = await chats.loadCheckout(of: sessionID, in: context.workspaceID) {
                let workspace = try await MCPTabContent(context: context, store: store, namedWindow: nil).workspace()
                return try await AgentSessionDataService.shared.savedWorktreeBindings(of: sessionID, for: workspace)
            }
        }, providers: providers)
    }

    /// Window-backed outside-app resources using cached `keepsAvailableFolders: true` leases.
    @MainActor
    static func window(
        store: DomainWorkspaceStore,
        contexts: DomainContextStore,
        settings: GlobalSettingsStore,
        chats: AgentSessionRuntimeStore = .shared,
        apiSettings: APISettingsViewModel,
        workspaceRuntimeRegistry: WorkspaceRuntimeRegistry?,
        fallbackFileStore: WorkspaceFileContextStore,
        contextBuilderProviderFactory: ContextBuilderAgentViewModel.ProviderFactory? = nil
    ) -> (resources: MCPTabClientResources, releaseLeases: @Sendable () async -> Void) {
        let cache = MCPTabClientLeaseCache(
            store: store,
            contexts: contexts,
            settings: settings,
            workspaceRuntimeRegistry: workspaceRuntimeRegistry,
            fallbackFileStore: fallbackFileStore
        )
        let makeDiscovery: ((
            ContextBuilderResolvedRunAuthority, MCPRunRoutingCleanupReceipt,
            @escaping @MainActor @Sendable () async throws -> MCPRunRoutingCleanupReceipt
        ) -> HeadlessAgentProvider)? = contextBuilderProviderFactory.map { factory in
            { authority, _, _ in
                factory(
                    authority.agentKind,
                    authority.modelRaw == AgentModel.defaultModel.rawValue ? nil : authority.modelRaw,
                    authority.configuration.providerWorkspacePath,
                    authority.modelParameterSelections
                )
            }
        }
        let resources = MCPTabClientResources(
            store: store,
            settings: settings,
            chats: chats,
            lease: { context in try await cache.lease(for: context) },
            providers: { try await MCPTabProviders(settings: apiSettings, makeDiscovery: makeDiscovery) }
        )
        return (resources, { await cache.releaseAll() })
    }
}

extension MCPHostRouteResources {
    /// Settles which tab an outside app's call works in, before the call is tied to it. A bound app
    /// works in its own tab. An unbound one names a tab for this call only, or runs a workspace-level
    /// tool without a tab. `context_builder` also binds the app to that tab, and works in a new one
    /// when none is named. Returns true when admitted as a tabless outside-app call.
    nonisolated func admitTabClient(
        _ invocation: ToolInvocationContext, args: [String: Value], workspaceID: UUID?, resources: MCPTabClientResources
    ) async throws -> Bool {
        let metadata = invocation.metadata, name = invocation.toolName
        guard let connectionID = metadata.connectionID,
              let tool = MCPIndependentHostCapabilities.TabClientTool(rawValue: name),
              runRouteBindings.connectionIDToRunID[connectionID] == nil,
              await ServerNetworkManager.shared.runPurpose(for: connectionID) == .unknown
        else {
            await followChat(invocation, resources: resources)
            return false
        }
        if let bound = runRouteBindings.tabContextByConnectionID[connectionID] {
            if bound.runID == nil, let hint = metadata.tabContextHint,
               hint.tabID != bound.tabID || hint.workspaceID.map({ $0 != bound.workspaceID }) == true
            {
                throw MCPError.invalidParams(MCPToolOrigin.tabContextConflictMessage(toolName: name, hint: hint, bound: bound))
            }
            await followChat(invocation, resources: resources)
            return false
        }
        guard let workspaceID else {
            throw MCPError.invalidParams(MCPBoundTab.unboundRefusalMessage(tool: tool, name: name))
        }
        let buildsContext = tool == .contextBuilder
        let isCurrent: @Sendable () async -> Bool = { [self] in
            await ServerNetworkManager.shared.validateToolInvocationContext(
                invocation, expectedWindowID: identity.routeID, expectedServerViewModelIdentity: ObjectIdentifier(self)
            )
        }
        var tab: ComposeTabState
        if let hint = metadata.tabContextHint {
            guard hint.workspaceID.map({ $0 == workspaceID }) ?? true else {
                throw MCPError.invalidParams("Tab context '\(hint.tabID)' is not available in this workspace.")
            }
            _ = await ensureWindowReadWorkspaceRegistered(workspaceID: workspaceID, tabID: hint.tabID)
            let content = MCPTabContent(
                context: .init(workspaceID: workspaceID, contextID: hint.tabID), store: resources.store, namedWindow: nil
            )
            guard let named = try await content.workspace().composeTabs.first(where: { $0.id == hint.tabID })
            else { throw MCPError.invalidParams("Tab context '\(hint.tabID)' is not available in this workspace.") }
            tab = named
        } else if buildsContext {
            // A call that is refused anyway must not leave an empty tab behind.
            _ = try MCPContextBuilderRequest(args)
            if let refusal = resources.settings.optionalFeatures().refusal(for: .contextBuilder) {
                throw MCPError.invalidRequest(refusal)
            }
            guard try await resources.lease(.init(workspaceID: workspaceID, contextID: UUID())).hasEveryFolder else {
                throw MCPFileToolAuthorityFailure.mismatchedProjection
            }
            tab = try await addBlankTab(to: workspaceID, connectionID: connectionID, store: resources.store, isCurrent: isCurrent)
        } else if MCPBoundTab.allowsUnboundCall(tool: tool, args: args) {
            _ = await ensureWindowReadWorkspaceRegistered(workspaceID: workspaceID)
            return true
        } else {
            throw MCPError.invalidParams(MCPBoundTab.unboundRefusalMessage(tool: tool, name: name))
        }
        guard let callID = metadata.invocationID else { throw MCPFileToolAuthorityFailure.unavailable }
        let source = try await resources.lookupSource(of: MCPTabContent(
            context: .init(workspaceID: workspaceID, contextID: tab.id), store: resources.store, namedWindow: nil
        ))
        tab.activeAgentSessionID = source.activeAgentSessionID
        // The call keeps its tab even if the app is bound to another one meanwhile.
        bindCall(callID, workspaceID: workspaceID, tab: tab, checkout: source.worktreeBindingState)
        guard buildsContext, await isCurrent() else { return false }
        await bindTabClient(
            connectionID, clientName: metadata.clientName,
            to: tabSnapshot(tab, workspaceID: workspaceID, checkout: source.worktreeBindingState)
        )
        return false
    }

    /// Runs Context Builder for an in-process local caller (such as remote control) in a fresh tab
    /// on the independent host route without requiring an MCP socket connection.
    nonisolated func executeUnboundContextBuilder(
        args: [String: Value],
        workspaceID: UUID,
        invocation: ToolInvocationContext,
        resources: MCPTabClientResources
    ) async throws -> Value {
        _ = try MCPContextBuilderRequest(args)
        if let refusal = resources.settings.optionalFeatures().refusal(for: .contextBuilder) {
            throw MCPError.invalidRequest(refusal)
        }
        guard try await resources.lease(.init(workspaceID: workspaceID, contextID: UUID())).hasEveryFolder else {
            throw MCPFileToolAuthorityFailure.mismatchedProjection
        }
        let callID = invocation.metadata.invocationID ?? invocation.invocationID
        let tab = try await addBlankTab(
            to: workspaceID,
            connectionID: callID,
            store: resources.store,
            isCurrent: { !self.isClosing }
        )
        let localInvocation = ToolInvocationContext.trustedLocal(
            toolName: MCPWindowToolName.contextBuilder,
            metadata: MCPRequestMetadata(
                connectionID: callID,
                clientName: invocation.metadata.clientName ?? "local-context-builder",
                windowID: identity.routeID,
                invocationID: callID
            )
        )
        bindCall(callID, workspaceID: workspaceID, tab: tab, checkout: .notApplicable)
        defer { releaseTab(of: localInvocation) }
        let connection = try fileReadConnection(metadata: localInvocation.metadata)
        let handle = try await fileReadHandle(for: connection)
        let boundTab = MCPBoundTab(route: self, invocation: localInvocation, connection: connection, handle: handle)
        return try await boundTab.executeContextBuilder(args, resources: resources)
    }

    /// Adds a blank tab to the saved workspace. Open windows show it too, but stay on the tab they have.
    private nonisolated func addBlankTab(
        to workspaceID: UUID, connectionID: UUID, store: DomainWorkspaceStore, isCurrent: @escaping @Sendable () async -> Bool
    ) async throws -> ComposeTabState {
        for _ in 0 ..< 4 {
            guard let snapshot = await store.canonicalWorkspaceSnapshot(workspaceID), snapshot.health.acceptsMutations,
                  var workspace = try? JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes),
                  !workspace.composeTabsDecodeWasLossy
            else { throw MCPError.invalidParams("No active workspace is available for a fresh Context Builder tab.") }
            let tab = ComposeTabState(name: ComposeTabState.nextDefaultName(in: workspace.composeTabs))
            workspace.composeTabs.append(tab)
            let outcome = try await store.replaceWorkingContext(
                document: .decode(documentBytes: JSONEncoder().encode(workspace), fileURL: snapshot.document.fileURL),
                workspaceRevision: snapshot.revisions.workingRevision, contextRevision: nil, connectionID: connectionID,
                validatesOrigin: isCurrent
            )
            if outcome.errorCode == nil { return tab }
            guard await isCurrent() else { throw MCPFileToolAuthorityFailure.superseded }
            guard outcome.errorCode == .stateConflict else { break }
        }
        throw AgentHostWorkspaceResources.Failure.contextChanged
    }

    /// The tab an outside app is bound to can have another chat, or checkout, since the last call.
    /// Do this before a call is tied to its binding: the new binding ends calls made under the old one.
    /// If the lookup fails, the call finds out by itself and is refused.
    nonisolated func followChat(_ invocation: ToolInvocationContext, resources: MCPTabClientResources) async {
        guard let connection = tabClientConnection(invocation.metadata) else { return }
        let tab = MCPTabContent(context: connection.context, store: resources.store, namedWindow: nil)
        guard let source = try? await resources.lookupSource(of: tab), source.identity != connection.lookupSource.identity,
              case .boundTab = await toolOrigin(invocation) else { return }
        rebind(connection, to: source)
    }
}

extension MCPBoundTab {
    /// Operations that work without a bound or named tab today. Every other call stays refused so
    /// switching routes never widens access.
    static func allowsUnboundCall(tool: MCPIndependentHostCapabilities.TabClientTool, args: [String: Value]) -> Bool {
        switch tool {
        case .git:
            let op = args["op"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "status"
            let hasPaths = !(args["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                || (args["paths"]?.arrayValue?.contains { !($0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) } ?? false)
            let scope = args["scope"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "all"
            return !(op == "diff" && args["artifacts"]?.boolValue == true && !hasPaths && scope == "selected")
        case .oracleUtils, .agentManage:
            return true
        case .agentRun:
            let op = AgentMCPToolHelpers.normalizedString(args["op"])?.lowercased() ?? "wait"
            return op != "start"
        case .manageWorktree:
            switch args["op"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "preview", "apply", "status", "continue", "abort": return false
            default: return true
            }
        case .getFileTree, .readFile, .fileSearch, .manageSelection, .prompt, .workspaceContext,
             .applyEdits, .fileActions, .oracleSend, .contextBuilder:
            return false
        }
    }

    static func unboundRefusalMessage(tool: MCPIndependentHostCapabilities.TabClientTool, name: String) -> String {
        if tool == .agentRun {
            return "agent_run.start requires an explicit tab context, an exact run-scoped tab, or an explicit request-scoped window route."
        }
        return MCPToolOrigin.tabContextRoutingErrorMessage(toolName: name)
    }

    func execute(name: String, args: [String: Value], resources: MCPTabClientResources) async throws -> Value {
        guard let tool = MCPIndependentHostCapabilities.TabClientTool(rawValue: name) else {
            throw MCPError.invalidRequest("Tool \(name) is not available to a tab client on this route")
        }
        guard hasTab || Self.allowsUnboundCall(tool: tool, args: args) else {
            throw MCPError.invalidParams(Self.unboundRefusalMessage(tool: tool, name: name))
        }
        let operation = MCPPromptContextOperation.parse(toolName: name, arguments: args)
        switch tool {
        case .getFileTree, .readFile, .fileSearch:
            guard let connection else { throw MCPFileToolAuthorityFailure.unavailable }
            return try await route.performRead(name, args: args, connection: { connection }) { name, _, args, effects in
                try await read(name, args: args, effects: effects, resources: resources)
            }
        case .git:
            return try await route.performRead(name, args: args, connectionID: connectionID, connection: { connection }) { _, domain, args, effects in
                try await executeGit(args, domain: domain, effects: effects, resources: resources)
            }
        case .manageSelection:
            return try await executeSelection(args, resources: resources)
        case .prompt:
            return try await executePrompt(operation, args: args, resources: resources)
        case .workspaceContext:
            switch operation {
            case .snapshot:
                return try await executeSnapshot(args, resources: resources)
            case .export, .listPresets, .selectPreset:
                return try await executePrompt(operation, args: args, resources: resources)
            case .get, .set, .append, .clear, .unknown:
                throw MCPError.invalidParams("Unsupported workspace_context op '\(operation.rawValue)'. Use snapshot, export, list_presets, or select_preset.")
            }
        case .applyEdits, .fileActions:
            let tab = content(resources)
            let basis = try await tab.basis(lookupSource, resources: resources)
            let reply: Value = if tool == .applyEdits {
                try await MCPTabFiles.applyEdits(args) { try await files(resources, basis: basis) }
            } else {
                try await MCPTabFiles.performFileAction(args) { try await files(resources, basis: basis) }
            }
            try await tab.validate(basis)
            return reply
        case .oracleSend:
            return try await executeOracleSend(args, resources: resources)
        case .oracleUtils:
            return try await executeOracleUtils(args, resources: resources)
        case .manageWorktree:
            return try await Value(MCPWorktreeToolProvider(tab: self, resources: resources).executeManageWorktree(args: args, invocationContext: invocation))
        case .agentRun:
            return try await AgentRunHostAdmission(tab: self, resources: resources).executeAgentRun(args)
        case .agentManage:
            return try await executeAgentManage(args, resources: resources)
        case .contextBuilder:
            return try await executeContextBuilder(args, resources: resources)
        }
    }

    /// The folders and checkout one call works on.
    struct Source {
        let lease: AgentHostWorkspaceResources.Lease
        let lookup: WorkspaceLookupContext
        let basis: MCPTabContent.Basis
        var chat: UUID? {
            basis.source.activeAgentSessionID
        }

        /// Set when the chat works in its own checkout.
        var checkout: WorkspaceSessionRootLifetimeSnapshot? {
            basis.checkout
        }

        let resources: MCPTabClientResources

        var files: WorkspaceFileContextStore {
            lease.resources.files
        }

        /// Reads, searches and exports are refused while a project folder is missing, as in a window.
        /// Otherwise an incomplete answer would look complete.
        func requireEveryFolder() throws {
            guard lease.hasEveryFolder else { throw MCPFileToolAuthorityFailure.mismatchedProjection }
        }
    }

    func source(_ resources: MCPTabClientResources, basis captured: MCPTabContent.Basis? = nil) async throws -> Source {
        var basis: MCPTabContent.Basis = if let captured { captured }
        else { try await content(resources).basis(lookupSource, resources: resources) }
        let held = try await resources.lease(.init(workspaceID: workspaceID, contextID: tabID ?? UUID()))
        let lease: AgentHostWorkspaceResources.Lease = if let context {
            try await held.capture(context: context)
        } else {
            try await held.capture(workspaceID: workspaceID) { _ in true }
        }
        let lookup: WorkspaceLookupContext
        do {
            lookup = try await lease.lookupContext(for: lookupSource)
        } catch is AgentWorkspaceLookupContextResolutionError {
            throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
        }
        if let projection = lookup.bindingProjection {
            basis.checkout = await lease.resources.files.sessionBoundRootScopeValidationSnapshot(
                lookup.rootScope, expectedPhysicalRoots: projection.physicalRootRefs
            )
            guard basis.checkout != nil else { throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable }
        }
        basis.roots = lease
        guard lease.snapshot.document.metadata.repoPaths == basis.folders else { throw MCPFileToolAuthorityFailure.superseded }
        return .init(lease: lease, lookup: lookup, basis: basis, resources: resources)
    }

    /// Do this before every change and every reply.
    func requireCurrent(_ source: Source) async throws {
        try await requireCurrent()
        try await requireSavable(source)
        guard holdsTab else { throw MCPFileToolAuthorityFailure.superseded }
    }

    /// Enough to save a finished answer, also when the client is gone by now.
    func requireSavable(_ source: Source) async throws {
        if let checkout = source.checkout, await !checkout.isCurrent() { throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable }
        guard await source.lease.retainedRootsAreCurrent() else { throw MCPFileToolAuthorityFailure.superseded }
        try await content(source.resources).validate(source.basis)
    }

    func content(_ resources: MCPTabClientResources) -> MCPTabContent {
        .init(workspaceID: workspaceID, tabID: tabID, store: resources.store, namedWindow: namedWindow, staging: staging)
    }

    // MARK: Files

    private func files(_ resources: MCPTabClientResources, basis: MCPTabContent.Basis) async throws -> MCPTabFiles {
        try await requireCurrent()
        guard let tabID else { throw MCPFileToolAuthorityFailure.unavailable }
        if case .unhydrated = lookupSource.worktreeBindingState { throw MCPMutationRetryableFailure.worktreeScopeHydrating() }
        let content = content(resources)
        let source: Source
        do {
            source = try await self.source(resources, basis: basis)
        } catch let failure as MCPFileToolAuthorityFailure {
            throw MCPMutationRetryableFailure(failure)
        }
        let selection = try await content.selection(for: source.basis)
        return MCPTabFiles(
            metadata: invocation.metadata, workspaceID: workspaceID, tabID: tabID,
            store: source.files, lookup: source.lookup,
            selectedPaths: { Set(source.lookup.physicalizeSelection(selection).selectedPaths) },
            requireCurrent: { try await requireCurrent(source) },
            changeSelection: { change in try? await content.changeSelection(from: self, madeFor: source.basis, change) }
        )
    }

    private func read(
        _ name: String, args: [String: Value], effects: MCPDomainReadSideEffectEmitter, resources: MCPTabClientResources
    ) async throws -> Value {
        do {
            let source = try await source(resources)
            try source.requireEveryFolder()
            let validate: @Sendable () async throws -> Void = { try await requireCurrent(source) }
            if name == MCPIndependentHostCapabilities.TabClientTool.getFileTree.rawValue {
                let selection = try await content(resources).selection(for: source.basis, flushingSelection: lookupSource.worktreeBindings.isEmpty)
                let display = resources.pathDisplay
                let reply = try await MCPFileToolProvider.executeDomainRead(args: args, tree: .init(
                    store: source.files, lookupContext: source.lookup, filePathDisplay: display,
                    isGenuinelyRootless: source.lease.snapshot.document.metadata.canonicalLoadableRepoPaths.isEmpty,
                    validate: validate,
                    build: { mode, depth, path, lookup in
                        try await MCPFileReadResources.build(
                            store: source.files, selection: selection, display: display,
                            mode: mode, maxDepth: depth, startPath: path, lookupContext: lookup,
                            workspaceMessage: {
                                await MCPFileReadResources.workspaceMessage(store: source.files, rootScope: .visibleWorkspace, path: $0)
                            }
                        )
                    }
                ))
                try await validate()
                return reply
            }
            let isRunlessOneShotHint = connection.map { !$0.isRegistered && $0.runID == nil } ?? false
            let reply = try await MCPFileToolProvider.executeContentRead(toolName: name, args: args, authority: .init(
                metadata: invocation.metadata, lookupContext: source.lookup, store: source.files,
                isRunlessOneShotHint: isRunlessOneShotHint, validate: validate,
                readFile: MCPFileReadResources.readFile(in: source.files, messageScope: .visibleWorkspace),
                readArtifact: { requested, translated, start, count, _, lookup, worktreeScope in
                    try await MCPWorkspaceFileRead.selectedGitArtifact(
                        requested: requested, translated: translated, start: start, count: count,
                        lookup: lookup, worktreeScope: worktreeScope
                    ) { try await gitArtifacts(source, resources: resources) }
                },
                search: MCPFileReadResources.search(in: source.files),
                selectRead: { try await selectRead($0, requestedPath: $1, physicalPath: $2, source: source, resources: resources) },
                selectSearch: nil
            ), sideEffects: effects)
            try await validate()
            return reply
        } catch let failure as MCPFileToolAuthorityFailure {
            return try MCPFileToolProvider.authorityFailureValue(toolName: name, args: args, failure: failure)
        } catch is AgentHostWorkspaceResources.Failure {
            return try MCPFileToolProvider.authorityFailureValue(toolName: name, args: args, failure: .superseded)
        }
    }

    /// Selects what was just read, before its reply returns. Best effort: nothing is selected when
    /// the tab, its binding or its checkout changed since, or when the lines may still move.
    private func selectRead(
        _ reply: ToolResultDTOs.ReadFileReply, requestedPath: String, physicalPath: String,
        source: Source, resources: MCPTabClientResources
    ) async throws {
        // A helper chooses the files itself.
        guard staging == nil, let read = MCPTabFiles.SelectedRead(reply, requestedPath: requestedPath, physicalPath: physicalPath) else { return }
        let content = content(resources)
        let lookup = source.lookup
        let linesHold = await content.settledLines(in: read.linePaths(lookup))
        guard await (try? requireCurrent(source)) != nil else { return try Task.checkCancellation() }
        _ = try? await content.changeSelection(from: self, madeFor: source.basis, onlyIf: linesHold) { read.added(to: $0, lookup: lookup) }
    }

    private func gitArtifacts(
        _ source: Source, resources: MCPTabClientResources
    ) async throws -> MCPWorkspaceFileRead.GitArtifactSource {
        let workspace = try WorkspaceModel.sessionWorkspace(from: source.lease.snapshot.document)
        let selection = try await content(resources).selection(for: source.basis)
        return .init(
            directory: directory(of: workspace), selection: selection, store: source.files,
            capability: { await reviewGitContext(workspace, source: source, selection: selection, resources: resources).artifactCapability },
            requireCurrent: { try await requireCurrent(source) }
        )
    }

    private func directory(of workspace: WorkspaceModel) -> URL {
        WorkspaceSessionSidecarMigration.workspaceDirectory(for: workspace, root: route.workspaceStorageDirectory)
    }

    private func gitDataRoot(
        of workspace: WorkspaceModel, source: Source, resources: MCPTabClientResources
    ) async throws -> WorkspaceRootRef {
        guard !workspace.isSystemWorkspace else {
            throw WorkspaceFilesViewModel.GitDataRootLoadError.systemWorkspace(workspaceID: workspace.id)
        }
        return try await source.lease.gitDataRoot(
            at: directory(of: workspace).appendingPathComponent("_git_data", isDirectory: true).path,
            fileSystemSettings: resources.settings.fileSystemSettingsSnapshot()
        )
    }

    /// A diff selected earlier can only be used once its folder is loaded.
    func reviewGitContext(
        _ workspace: WorkspaceModel, source: Source, selection: StoredSelection, resources: MCPTabClientResources
    ) async -> FrozenPromptGitReviewContext {
        if selection.selectedPaths.contains(where: { $0.contains("/_git_data/") }) {
            _ = try? await gitDataRoot(of: workspace, source: source, resources: resources)
        }
        return await .make(
            workspaceID: workspace.id,
            workspaceDirectoryPath: directory(of: workspace).path,
            workspaceRootPaths: workspace.repoPaths,
            tabID: tabID ?? UUID(),
            sessionID: lookupSource.activeAgentSessionID,
            bindings: lookupSource.worktreeBindings,
            base: "HEAD",
            selectedRootPath: workspace.repoPaths.first,
            store: source.files
        )
    }

    // MARK: Git

    private func executeGit(
        _ args: [String: Value], domain: DomainReadInvocationContext, effects: MCPDomainReadSideEffectEmitter,
        resources: MCPTabClientResources
    ) async throws -> Value {
        let content = content(resources)
        let source = try await source(resources)
        let workspace = try WorkspaceModel.sessionWorkspace(from: source.lease.snapshot.document)
        let selection: StoredSelection = if hasTab {
            try await content.selection(for: source.basis, flushingSelection: lookupSource.worktreeBindings.isEmpty)
        } else {
            StoredSelection()
        }
        let identity = tabID.map { WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: $0) }
        let reply = try await MCPGitToolProvider().executeDomainRead(context: domain, appContext: nil, args: args, sideEffects: effects, host: .init(
            workspaceID: workspace.id, workspaceDirectory: directory(of: workspace), repoPaths: workspace.repoPaths,
            tabID: tabID, selection: selection, lookup: source.lookup, bindingSource: lookupSource,
            files: source.files,
            requireCurrent: { try await requireCurrent(source) },
            // Only Context Builder's own runs have a review target.
            validateArtifactSelection: { _ in throw MCPFileToolAuthorityFailure.unavailable },
            ensureGitDataRoot: { try await gitDataRoot(of: workspace, source: source, resources: resources) },
            commitArtifacts: { candidates in
                guard hasTab else {
                    throw MCPError.invalidParams(MCPToolOrigin.tabContextRoutingErrorMessage(toolName: MCPWindowToolName.git))
                }
                let merge: MCPTabFiles.SelectionChange = {
                    WorkspaceGitDiffArtifactSelectionService().mergePrimaryArtifacts(existing: $0, candidates: candidates).selection
                }
                let before = try await content.selection(for: source.basis)
                _ = try await content.changeSelection(from: self, madeFor: source.basis, merge)
                let added = WorkspaceGitDiffArtifactSelectionService().mergePrimaryArtifacts(existing: before, candidates: candidates)
                return .init(aliases: added.newlyAddedArtifacts.compactMap(\.clientAlias), selectionRevision: 0)
            },
            // The diff is already saved, so a client that can't be offered it for selection still gets its reply.
            advertiseArtifacts: { artifacts, _ in
                guard let identity else { return }
                let offers = resources.gitArtifactAdvertisements
                guard !artifacts.isEmpty, await (try? requireCurrent(source)) != nil,
                      let capability = await reviewGitContext(workspace, source: source, selection: selection, resources: resources).artifactCapability,
                      (try? offers.replace(identity: identity, capability: capability, artifacts: artifacts)) != nil
                else { return offers.invalidate(identity: identity) }
            }
        ))
        try await requireCurrent(source)
        return reply
    }

    // MARK: Selection

    private func executeSelection(_ args: [String: Value], resources: MCPTabClientResources) async throws -> Value {
        let op = (args["op"]?.stringValue ?? "get").lowercased()
        let mode = (args["mode"]?.stringValue ?? "full").lowercased()
        try MCPSelectionArguments.rejectRemovedCodeMapRequest(op: op, mode: mode)
        let input = MCPSelectionArguments.parse(
            rawPaths: args["paths"]?.arrayValue?.compactMap(\.stringValue) ?? [], slicesValue: args["slices"]
        )
        let source = try await capture([:], resources: resources)
        let files = source.files, lookup = source.lookup
        if op != "get" { _ = await files.awaitAppliedIngress(rootScope: lookup.rootScope) }

        var latest = source.tab.selection
        var result: (selection: StoredSelection, invalid: [String])?
        for _ in 0 ..< 4 where result == nil {
            let base = latest
            let physical = lookup.physicalizeSelection(base)
            var artifacts: MCPManageSelectionArtifactResolution?
            if ["add", "remove", "set", "preview"].contains(op) {
                artifacts = await MCPManageSelectionArtifactResolver(store: files, registry: resources.gitArtifactAdvertisements).resolve(.init(
                    paths: input.paths, sliceInputs: input.sliceInputs, use: op == "remove" ? .remove : .insert, mode: mode,
                    physicalSelection: physical, identity: .init(workspaceID: workspaceID, tabID: source.tab.id),
                    capability: source.reviewGitContext.artifactCapability
                ))
            }
            let computed = try await MCPSelectionArguments.applying(
                op: op, mode: mode, strict: args["strict"]?.boolValue == true, to: physical, inputs: input,
                artifacts: artifacts, lookup: lookup, service: .init(store: files)
            ) { await MCPSelectionArguments.unmatchedPathsHint($0, operation: $1, lookupContext: lookup, store: files) }
            if let fence = artifacts?.fence, await !fence.isCurrent(in: files, advertisements: resources.gitArtifactAdvertisements) { continue }
            let next = lookup.logicalizeSelection(computed.selection)
            if op != "get", op != "preview" {
                // Someone else may have changed the selection since. Then work it out again from theirs.
                latest = try await content(resources).changeSelection(from: self, madeFor: source.origin.basis) { $0 == base ? next : $0 }
                guard latest == next else { continue }
            }
            result = (next, computed.invalid)
        }
        guard let result else {
            throw MCPError.internalError("Canonical selection changed concurrently. Retry manage_selection.")
        }

        var include: Set = ["selection", "tokens"]
        if args["view"]?.stringValue?.lowercased() == "content" { include.insert("files") }
        var reply = try await resources.tokenCounts.reply(to: .init(
            settings: source.settings, selection: result.selection, prompt: source.prompt.text, tabID: source.tab.id,
            lookup: lookup, reviewGitContext: source.reviewGitContext, include: include,
            display: requestedDisplay(args), diffBlocks: false
        ), from: source.origin.lease)
        try await requireCurrent(source.origin)
        reply.selection?.copyPresetProjection = nil
        reply.tokenStatsNote = nil
        return try Value(reply.selectionReply(
            status: op == "preview" ? "preview" : "ok",
            invalid: reply.unresolvedPaths + result.invalid + MCPSelectionArguments.ignoredCodeMapNotice(for: result.selection)
                + (op == "get" ? [source.prompt.note].compactMap(\.self) : [])
        ))
    }

    // MARK: Prompt

    private func executePrompt(
        _ operation: MCPPromptContextOperation, args: [String: Value], resources: MCPTabClientResources
    ) async throws -> Value {
        if operation == .export { return try await executeExport(args, resources: resources) }
        let prompt = content(resources)
        let basis = try await prompt.basis(lookupSource, resources: resources)
        func requiredText() throws -> String {
            guard let text = args["text"]?.stringValue else {
                throw MCPError.invalidParams("text required for \(operation.rawValue)")
            }
            return text
        }
        let reading: MCPTabContent.Reading
        switch operation {
        case .get:
            reading = try await prompt.read()
        case .set:
            let text = try requiredText()
            reading = try await prompt.edit(from: self, basis: basis) { $0 = text }
        case .append:
            let text = try requiredText()
            reading = try await prompt.edit(from: self, basis: basis) { $0 += text }
        case .clear:
            reading = try await prompt.edit(from: self, basis: basis) { $0 = "" }
        case .listPresets:
            let presets = await MCPCopyPresets.list()
            try await requireCurrent()
            try await prompt.validate(basis)
            return try Value(ToolResultDTOs.PromptToolEnvelope.forPresetsList(presets))
        case .selectPreset:
            guard handle?.bindingKind == .explicit else {
                throw MCPError.invalidParams("select_preset requires an explicitly bound tab (bind_context or _tabID). It is disabled for run-based bindings; use copy_preset override in workspace_context or export instead.")
            }
            let preset = try await MCPCopyPresets.required(args["preset"])
            try await prompt.selectPreset(preset.id, from: self, basis: basis)
            try await prompt.validate(basis)
            return try Value(ToolResultDTOs.PromptToolEnvelope.forSelectPreset(MCPCopyPresets.descriptor(preset)))
        case .export, .snapshot, .unknown:
            throw MCPError.invalidParams("Unsupported op '\(operation.rawValue)' for prompt when tab context is active")
        }
        try await requireCurrent()
        try await prompt.validate(basis, reading: operation == .get ? reading : nil)
        var reply = MCPPromptContextToolProvider.simplePromptReply(reading.text, op: operation.rawValue)
        reply.note = reading.note
        return try Value(reply)
    }

    // MARK: Workspace context and export

    /// Everything one snapshot or export is built from, taken once before the slow work starts.
    struct Capture {
        let origin: Source
        let workspace: WorkspaceModel
        let tab: ComposeTabState
        let prompt: MCPTabContent.Reading
        let activePreset: CopyPreset
        let effectivePreset: CopyPreset
        let settings: CapturedSelectionContext
        let reviewGitContext: FrozenPromptGitReviewContext

        var lookup: WorkspaceLookupContext {
            origin.lookup
        }

        var files: WorkspaceFileContextStore {
            origin.files
        }
    }

    private func executeSnapshot(_ args: [String: Value], resources: MCPTabClientResources) async throws -> Value {
        let include = Set(args["include"]?.arrayValue?.compactMap { $0.stringValue?.lowercased() } ?? ["prompt", "selection", "tokens"])
        let source = try await capture(args, resources: resources)
        var reply = try await resources.tokenCounts.reply(to: .init(
            settings: source.settings, selection: source.tab.selection, prompt: source.prompt.text, tabID: source.tab.id,
            lookup: source.lookup, reviewGitContext: source.reviewGitContext, include: include,
            display: requestedDisplay(args), listDisplay: .relative,
            treeDisplay: resources.pathDisplay
        ), from: source.origin.lease)
        reply.copyPreset = MCPCopyPresets.context(active: source.activePreset, effective: source.effectivePreset)
        if include.contains("prompt") { reply.promptNote = source.prompt.note }
        try await requireCurrent(source.origin)
        return try Value(reply)
    }

    private func executeExport(_ args: [String: Value], resources: MCPTabClientResources) async throws -> Value {
        guard let path = args["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else {
            throw MCPError.invalidParams("path required for export")
        }
        let source = try await capture(args, resources: resources)
        try source.origin.requireEveryFolder()
        let display = resources.pathDisplay
        let clipboard = try await source.settings.clipboard(
            selection: source.tab.selection, prompt: source.prompt.text, tabID: source.tab.id,
            files: source.files, lookup: source.lookup, reviewGitContext: source.reviewGitContext, display: display,
            settings: resources.settings
        )
        let scope = source.lookup.rootScope
        let mappings = await source.lookup.domainMutationPhysicalRootMappings(store: source.files)
        try await requireCurrent(source.origin)
        let written = try await MCPDomainMutationCommitContext.checking({ try await requireCurrent(source.origin) }) {
            try await MCPPromptContextToolProvider.writeExport(
                path: source.lookup.translateInputPath(path), content: clipboard.text,
                with: MCPFileActionExecution(
                    store: source.files,
                    selectedPaths: { Set(source.lookup.physicalizeSelection(source.tab.selection).selectedPaths) }
                ),
                lookupRootScope: scope, mutationRootMappings: mappings
            )
        }
        let roots = await source.files.rootRefs(scope: scope)
        if let root = roots.first(where: { $0.id == written.rootID }) {
            _ = await source.files.awaitAppliedIngress(rootRefs: [root])
        }
        var reply = await ToolResultDTOs.PromptToolEnvelope.forExport(.init(
            path: display == .full ? written.absolutePath : MCPPromptContextToolProvider.formattedRelativeExportPath(for: written, rootRefs: roots),
            tokens: TokenCalculationService.estimateTokens(for: clipboard.text),
            bytes: clipboard.text.utf8.count,
            files: clipboard.files,
            copyPreset: MCPCopyPresets.descriptor(source.effectivePreset)
        ))
        reply.note = source.prompt.note
        try await requireCurrent(source.origin)
        return try Value(reply)
    }

    var editorDeadline: ContinuousClock.Instant {
        (invocation.budget?.ingressInstant ?? .now).advanced(by: MCPTabContent.longRunWait)
    }

    /// What an Oracle review inside a run started from this tab looks at.
    func freezeOracleReviewSource(_ resources: MCPTabClientResources) async throws -> AgentRunOracleReviewSource.Captured {
        let source = try await capture([:], deadline: editorDeadline, resources: resources)
        try await requireCurrent(source.origin)
        return .init(
            sourceTabID: source.tab.id, workspaceID: source.workspace.id,
            sourceSelectionRevision: source.origin.lease.snapshot.revisions.workingRevision,
            promptText: source.prompt.text, selection: source.tab.selection, lookupContext: source.lookup,
            reviewGitContext: source.reviewGitContext, sourceAgentSessionID: source.origin.chat, sourceAgentRunID: nil,
            sourceWorktreeBindings: lookupSource.worktreeBindings
        )
    }

    private func requestedDisplay(_ args: [String: Value]) -> FilePathDisplay {
        args["path_display"]?.stringValue?.lowercased() == "full" ? .full : .relative
    }

    func capture(_ args: [String: Value], deadline: ContinuousClock.Instant? = nil, resources: MCPTabClientResources) async throws -> Capture {
        let content = content(resources)
        // A tab made for this call appears in the open windows a moment later.
        let isOwnTab = connection?.isRegistered != true && invocation.metadata.tabContextHint == nil
        let editors = isOwnTab ? nil : content.editorIDs()
        let basis = try await content.basis(lookupSource, resources: resources)
        let prompt = try await content.read(
            flushingSelection: lookupSource.worktreeBindings.isEmpty, deadline: deadline, editors: editors
        )
        try await content.validate(basis, reading: prompt)
        try await requireCurrent()
        let override = try await MCPCopyPresets.named(args["copy_preset"])
        let source = try await source(resources, basis: basis)
        let workspace = try WorkspaceModel.sessionWorkspace(from: source.lease.snapshot.document)
        let tab = prompt.tab
        let git = await reviewGitContext(workspace, source: source, selection: prompt.selection, resources: resources)
        var active = BuiltInCopyPresets.standard
        if let id = prompt.copyPresetID, let chosen = await MCPCopyPresets.preset(for: .init(id: id)) { active = chosen }
        let effective = override ?? active
        return try Capture(
            origin: source, workspace: workspace, tab: tab, prompt: prompt, activePreset: active, effectivePreset: effective,
            settings: CapturedSelectionContext(
                workspaceID: workspace.id, preset: effective, customizations: prompt.copyCustomizations,
                selectedPromptIDs: tab.selectedMetaPromptIDs, settings: resources.settings
            ),
            reviewGitContext: git.capturingCompleteDiffRoot(git.completeDiffRootPath.map(GitRepoRootAuthorization.canonicalPath))
        )
    }
}

/// The prompt and file selection of one tab. An open editor can be ahead of the saved workspace
/// record, so reads ask it first and changes go through it. Without an open window, the record is
/// used directly.
struct MCPTabContent {
    struct Reading {
        var tab: ComposeTabState
        var folders: [String] = []
        var chatPromptIDs: [UUID]?
        var copyPresetID: UUID?
        var copyCustomizations: CopyCustomizations?
        var text: String {
            tab.promptText
        }

        var selection: StoredSelection {
            tab.selection
        }

        var agentSessionID: UUID? {
            tab.activeAgentSessionID
        }

        var activeChatID: UUID? {
            tab.activeChatSessionID
        }

        var note: String?
    }

    struct Basis {
        let workspaceID: UUID
        let tabID: UUID?
        let source: AgentWorkspaceLookupContextSource
        let folders: [String]
        let checkoutIsCurrent: @Sendable () -> Bool
        var roots: AgentHostWorkspaceResources.Lease?
        var checkout: WorkspaceSessionRootLifetimeSnapshot?

        var context: DomainContextIdentity? {
            tabID.map { .init(workspaceID: workspaceID, contextID: $0) }
        }

        init(
            workspaceID: UUID, tabID: UUID?, source: AgentWorkspaceLookupContextSource, folders: [String],
            checkoutIsCurrent: @escaping @Sendable () -> Bool
        ) {
            self.workspaceID = workspaceID
            self.tabID = tabID
            self.source = source
            self.folders = folders
            self.checkoutIsCurrent = checkoutIsCurrent
        }

        init(
            context: DomainContextIdentity, source: AgentWorkspaceLookupContextSource, folders: [String],
            checkoutIsCurrent: @escaping @Sendable () -> Bool
        ) {
            self.init(
                workspaceID: context.workspaceID, tabID: context.contextID, source: source, folders: folders,
                checkoutIsCurrent: checkoutIsCurrent
            )
        }
    }

    func basis(_ source: AgentWorkspaceLookupContextSource, resources: MCPTabClientResources) async throws -> Basis {
        let chat = source.activeAgentSessionID
        let lookup = resources.checkout
        let generation = chat.flatMap { id in context.map { lookup(id, $0).generation } }
        let workspace: WorkspaceModel = if let open = holders.first?.workspaces.first(where: { $0.id == workspaceID }) { open }
        else { try await self.workspace() }
        let basis = Basis(workspaceID: workspaceID, tabID: tabID, source: source, folders: workspace.repoPaths, checkoutIsCurrent: {
            guard let chat, let context else { return true }
            let current = lookup(chat, context)
            return current.generation == generation && current.state == source.worktreeBindingState
        })
        try check(basis, in: workspace)
        return basis
    }

    /// The same check runs inside the editor transform, at the record's commit fence and before replies.
    func check(_ basis: Basis, in workspace: WorkspaceModel?, reading: Reading? = nil) throws {
        let chat = basis.source.activeAgentSessionID
        func matches(_ workspace: WorkspaceModel) -> Bool {
            guard workspace.id == workspaceID, workspace.repoPaths == basis.folders else { return false }
            guard let tabID else { return chat == nil }
            guard let tab = workspace.composeTabs.first(where: { $0.id == tabID }),
                  tab.activeAgentSessionID == chat else { return false }
            return true
        }
        let open = holders
        guard workspaceID == basis.workspaceID, tabID == basis.tabID, workspace.map(matches) ?? !open.isEmpty,
              open.allSatisfy({ $0.workspaces.contains(where: matches) }),
              reading.map({ $0.tab.id == tabID && $0.agentSessionID == chat && $0.folders == basis.folders }) ?? true,
              basis.roots?.rootsAreCurrent != false, basis.checkout?.isGenerationCurrent() != false,
              basis.checkoutIsCurrent() else { throw MCPFileToolAuthorityFailure.superseded }
    }

    func validate(_ basis: Basis, reading: Reading? = nil) async throws {
        let record: WorkspaceModel? = hasEditor ? nil : try await workspace()
        try check(basis, in: record, reading: reading)
    }

    func selection(for basis: Basis, flushingSelection: Bool = false) async throws -> StoredSelection {
        let reading = try await read(flushingSelection: flushingSelection)
        try await validate(basis, reading: reading)
        return reading.selection
    }

    /// Asked on the main actor, in the same turn as the change it allows.
    typealias EditorCheck = @MainActor @Sendable () -> Bool

    static let editorWait: Duration = .milliseconds(250)
    /// For Oracle and Context Builder. They work for minutes, so they need the newest text and files.
    static let longRunWait: Duration = .seconds(10)
    static let savedVersionNote = "The open editor did not answer in time. This is the last saved version; newer changes may be missing."
    static let unsavedNote = "The prompt was changed, but it has not been saved yet. Do not repeat the change."

    let workspaceID: UUID
    let tabID: UUID?
    let store: DomainWorkspaceStore
    let namedWindow: MCPExplicitWindowRoutingHint?
    /// Reads and changes this run's copy of the tab instead of the tab.
    var staging: TabContextBuilderRun?

    init(
        workspaceID: UUID, tabID: UUID?, store: DomainWorkspaceStore,
        namedWindow: MCPExplicitWindowRoutingHint?, staging: TabContextBuilderRun? = nil
    ) {
        self.workspaceID = workspaceID
        self.tabID = tabID
        self.store = store
        self.namedWindow = namedWindow
        self.staging = staging
    }

    init(
        context: DomainContextIdentity, store: DomainWorkspaceStore,
        namedWindow: MCPExplicitWindowRoutingHint?, staging: TabContextBuilderRun? = nil
    ) {
        self.init(workspaceID: context.workspaceID, tabID: context.contextID, store: store, namedWindow: namedWindow, staging: staging)
    }

    var context: DomainContextIdentity? {
        tabID.map { .init(workspaceID: workspaceID, contextID: $0) }
    }

    private var identity: WorkspaceSelectionIdentity? {
        tabID.map { .init(workspaceID: workspaceID, tabID: $0) }
    }

    private var unavailable: MCPError {
        .invalidParams("The bound tab is no longer available for prompt")
    }

    // MARK: Reading

    /// `flushingSelection` includes a selection the user made a moment ago. Files that exist only in
    /// a chat's own checkout aren't in the editor. Long runs require a live answer from an original editor.
    /// `editors` are those open when the call arrived. One that opened since may have newer text.
    func read(
        flushingSelection: Bool = false, deadline: ContinuousClock.Instant? = nil, editors: Set<ObjectIdentifier>? = nil
    ) async throws -> Reading {
        if let staging { return await staging.staged }
        let initial = editors ?? editorIDs()
        guard !initial.isEmpty else {
            let saved = try await readRecord()
            guard editors == nil || !hasEditor else { throw MCPFileToolAuthorityFailure.superseded }
            return saved
        }
        let reading = try await Self.onMainActor(before: deadline ?? .now.advanced(by: Self.editorWait)) {
            guard let window = holdingWindows().filter({ initial.contains(ObjectIdentifier($0)) }).max(by: { rank($0) < rank($1) }),
                  let reading = editorReading(in: window, flushingSelection: flushingSelection)
            else { throw MCPFileToolAuthorityFailure.superseded }
            return reading
        }
        if namedWindow?.isOpen == false { throw MCPFileToolAuthorityFailure.superseded }
        if let reading { return reading }
        if deadline != nil { throw Self.editorTimeout }
        var saved = try await readRecord()
        saved.note = Self.savedVersionNote
        return saved
    }

    /// Nil when the main actor didn't finish `work` before `end`. Work that hasn't begun by then never does.
    static func onMainActor<Answer: Sendable>(
        before end: ContinuousClock.Instant, _ work: @escaping @MainActor @Sendable () async throws -> Answer
    ) async throws -> Answer? {
        let (answers, answer) = AsyncStream<Result<Answer, Error>>.makeStream()
        let asking = Task { @MainActor in
            guard !Task.isCancelled, ContinuousClock.now < end else { return }
            do { try await answer.yield(.success(work())) } catch { answer.yield(.failure(error)) }
        }
        let limit = Task {
            try? await Task.sleep(until: end, clock: .continuous)
            answer.finish()
        }
        defer {
            asking.cancel()
            limit.cancel()
        }
        for await result in answers {
            return try result.get()
        }
        try Task.checkCancellation()
        return nil
    }

    static var editorTimeout: MCPError {
        .internalError("The open editor did not answer in time, so its newest text and files are unknown. Try again.")
    }

    func editorIDs(in windows: [MCPRoutingInventory.Window] = MCPRoutingInventory.shared.snapshot.windows) -> Set<ObjectIdentifier> {
        Set(holders(in: windows).map(\.windowIdentity))
    }

    @MainActor
    private func editorReading(in window: WindowState, flushingSelection: Bool) -> Reading? {
        guard var tab = editorTab(in: window, flushingSelection: flushingSelection),
              let workspace = window.workspaceManager.workspace(withID: workspaceID) else { return nil }
        let showsWorkspace = window.workspaceManager.activeWorkspaceID == workspaceID
        let builder = window.contextBuilderAgentViewModel
        if showsTab(window), builder.currentTabID == tab.id {
            tab.contextBuilder.selectedContextBuilderPromptIDs = builder.selectedContextBuilderPromptIDs.sorted { $0.uuidString < $1.uuidString }
        }
        let chat = window.oracleViewModel.currentSession
        let ownsChat = showsTab(window) && chat?.id == tab.activeChatSessionID
            && chat?.workspaceID == workspaceID && chat?.composeTabID == tab.id
            && chat?.agentModeSessionID == nil && chat?.agentModeRunID == nil
        return .init(
            tab: tab, folders: workspace.repoPaths,
            chatPromptIDs: ownsChat ? Array(window.promptManager.selectedPromptIDsForChat) : nil,
            copyPresetID: showsWorkspace ? window.promptManager.selectedCopyPresetID : workspace.copyPresetId,
            copyCustomizations: showsWorkspace ? window.promptManager.workingCopyCustomizations : workspace.copyCustomizations
        )
    }

    /// The saved workspace.
    func workspace() async throws -> WorkspaceModel {
        // Only the read overlay knows a workspace that isn't saved to disk.
        var snapshot = await store.canonicalWorkspaceSnapshot(workspaceID)
        if snapshot == nil { snapshot = await store.workspaceSnapshot(workspaceID) }
        guard let snapshot, snapshot.health != .removed,
              let workspace = try? WorkspaceModel.sessionWorkspace(from: snapshot.document) else { throw unavailable }
        return workspace
    }

    /// The tab's Agent chat. Open windows publish it, so this never needs the main thread.
    func chat() async throws -> UUID? {
        guard let tabID else { return nil }
        let windows = holders
        guard let first = windows.first else { return try await readRecord().agentSessionID }
        func active(_ window: MCPRoutingInventory.Window) -> UUID? {
            window.workspaces.first { $0.id == workspaceID }?.composeTabs.first { $0.id == tabID }?.activeAgentSessionID
        }
        let chat = active(first)
        guard windows.allSatisfy({ active($0) == chat }) else { throw MCPFileToolAuthorityFailure.superseded }
        return chat
    }

    private func readRecord() async throws -> Reading {
        guard let tabID else { throw unavailable }
        let workspace = try await workspace()
        guard let tab = workspace.composeTabs.first(where: { $0.id == tabID }) else { throw unavailable }
        return .init(tab: tab, folders: workspace.repoPaths, copyPresetID: workspace.copyPresetId, copyCustomizations: workspace.copyCustomizations)
    }

    // MARK: Changing

    /// Applies `change` to the newest text. A window that holds the tab saves its own copy over the
    /// record, so the change goes through that window when there is one.
    func edit(from origin: MCPBoundTab, basis: Basis, _ change: @escaping @Sendable (inout String) -> Void) async throws -> Reading {
        guard let tabID else { throw unavailable }
        try await prepareChange(from: origin)
        let edited: Reading? = try await inEditor { window in
            guard origin.holdsTab else { throw MCPFileToolAuthorityFailure.superseded }
            try check(basis, in: window.workspaceManager.workspace(withID: workspaceID))
            return try await edit(in: window, change)
        }
        if let edited { return edited }
        let workspace = try await commitToRecord(from: origin, basis: basis, onlyIf: { !hasEditor }) { workspace, index in
            Self.edit(&workspace.composeTabs[index], change)
        }
        guard let tab = workspace.composeTabs.first(where: { $0.id == tabID }) else { throw unavailable }
        return .init(tab: tab)
    }

    private static func edit(_ tab: inout ComposeTabState, _ change: (inout String) -> Void) {
        let previous = tab.promptText
        change(&tab.promptText)
        if tab.promptText != previous, tab.hasDefaultName, let title = ComposeTabState.taskTitle(from: tab.promptText) { tab.name = title }
        tab.lastModified = Date()
    }

    func selectPreset(_ id: UUID, from origin: MCPBoundTab, basis: Basis) async throws {
        try await prepareChange(from: origin)
        let selected: Void? = try await inEditor { window in
            guard origin.holdsTab else { throw MCPFileToolAuthorityFailure.superseded }
            try check(basis, in: window.workspaceManager.workspace(withID: workspaceID))
            guard window.workspaceManager.activeWorkspaceID == workspaceID else { return nil }
            return window.promptManager.selectCopyPreset(id)
        }
        if selected == nil {
            _ = try await commitToRecord(from: origin, basis: basis) { workspace, _ in workspace.copyPresetId = id }
        }
    }

    /// Waits for earlier edits to move the selected lines of `paths`. The result says whether those
    /// lines still hold. Nil when no open window can move them.
    func settledLines(in paths: [String]) async -> EditorCheck? {
        guard !paths.isEmpty else { return nil }
        return await inEditor { window in
            let files = window.workspaceFilesViewModel
            let fence = await files.waitForPendingSliceRebasesAndCaptureFence(affectingCandidatePaths: paths)
            return { files.isSliceRebaseFenceCurrent(fence) }
        }
    }

    /// Applies `change` to the newest selection and returns the result. `holds` counts even when the
    /// window it came from has closed since.
    func changeSelection(
        from origin: MCPBoundTab, madeFor basis: Basis, onlyIf holds: EditorCheck? = nil,
        _ change: @escaping MCPTabFiles.SelectionChange
    ) async throws -> StoredSelection {
        if let staging { return try await staging.stage(change, from: origin) }
        guard let tabID else { throw unavailable }
        try await origin.requireCurrent()
        let shown: StoredSelection? = try await inEditor { window in
            try await changeSelection(in: window, from: origin, madeFor: basis, onlyIf: holds, change)
        }
        if let shown { return shown }
        let workspace = try await commitToRecord(from: origin, basis: basis, onlyIf: {
            if let holds, await !holds() { return false }
            return !hasEditor
        }) { workspace, index in
            workspace.composeTabs[index].selection = change(workspace.composeTabs[index].selection)
        }
        guard let tab = workspace.composeTabs.first(where: { $0.id == tabID }) else { throw unavailable }
        if let connection = origin.connection {
            origin.route.updateBoundSelection(tab.selection, for: connection)
        }
        return tab.selection
    }

    @MainActor
    private func changeSelection(
        in window: WindowState, from origin: MCPBoundTab, madeFor basis: Basis, onlyIf holds: EditorCheck? = nil,
        _ change: MCPTabFiles.SelectionChange
    ) async throws -> StoredSelection {
        guard let identity else { throw unavailable }
        let saved = try await window.selectionCoordinator.transformSelection(
            for: identity, source: .mcpTabContext,
            mirrorToUIIfActive: origin.lookupSource.worktreeBindings.isEmpty
        ) { latest in
            guard origin.holdsTab, holds?() != false else { throw MCPFileToolAuthorityFailure.superseded }
            try check(basis, in: window.workspaceManager.workspace(withID: workspaceID))
            return change(latest)
        }
        guard let saved else { throw MCPFileToolAuthorityFailure.superseded }
        if let connection = origin.connection {
            origin.route.updateBoundSelection(saved.after, revision: saved.revision, for: connection)
        }
        return saved.after
    }

    /// Saves the prompt and selection that Context Builder collected, and returns the saved tab.
    /// A selection the user changed since `start` stays as they left it. `clearsOverride` makes
    /// the new prompt the one in use.
    func save(
        _ built: ComposeTabState, replacing start: StoredSelection, clearsOverride: Bool,
        from origin: MCPBoundTab, madeFor basis: Basis
    ) async throws -> ComposeTabState {
        guard let identity, let tabID else { throw unavailable }
        try await prepareChange(from: origin)
        let selected = built.selection, text = built.promptText
        let select: MCPTabFiles.SelectionChange = { $0 == start ? selected : $0 }
        let shown: ComposeTabState? = try await inEditor { window in
            let selection = try await changeSelection(in: window, from: origin, madeFor: basis, select)
            guard origin.holdsTab else { throw MCPFileToolAuthorityFailure.superseded }
            try check(basis, in: window.workspaceManager.workspace(withID: workspaceID))
            _ = try await edit(in: window, clearsOverride: clearsOverride) { $0 = text }
            guard var tab = window.workspaceManager.composeTab(for: identity) else { throw unavailable }
            tab.selection = selection
            return tab
        }
        if let shown { return shown }
        let workspace = try await commitToRecord(from: origin, basis: basis, onlyIf: { !hasEditor }) { workspace, index in
            workspace.composeTabs[index].selection = select(workspace.composeTabs[index].selection)
            Self.edit(&workspace.composeTabs[index]) { $0 = text }
            if clearsOverride { workspace.composeTabs[index].contextOverrides = .init() }
        }
        guard let tab = workspace.composeTabs.first(where: { $0.id == tabID }) else { throw unavailable }
        return tab
    }

    /// Makes an Oracle chat the tab's current one. A window that shows the tab opens the chat,
    /// unless another answer is still arriving there.
    func setActiveChat(_ id: UUID, from origin: MCPBoundTab, basis: Basis) async throws {
        guard let identity else { throw unavailable }
        try await origin.requireCurrent()
        let shown: Void? = try await inEditor { window in
            guard origin.holdsTab else { throw MCPFileToolAuthorityFailure.superseded }
            try check(basis, in: window.workspaceManager.workspace(withID: workspaceID))
            window.workspaceManager.setActiveChatSessionID(id, for: identity)
            let oracle = window.oracleViewModel
            if showsTab(window), !oracle.isSessionStreaming(oracle.currentSessionID) { await oracle.switchToSession(id) }
            return ()
        }
        if shown == nil {
            _ = try await commitToRecord(from: origin, basis: basis, onlyIf: { !hasEditor }) { $0.composeTabs[$1].activeChatSessionID = id }
        }
    }

    /// The chat that a window displays, and every tab's current chat.
    func chats(in workspace: WorkspaceModel) async -> (shown: UUID?, active: [UUID: UUID]) {
        let open: (UUID?, [ComposeTabState])? = await inEditor { window in
            let manager = window.workspaceManager
            return (
                manager.activeWorkspaceID == workspace.id ? window.oracleViewModel.currentSessionID : nil,
                workspace.composeTabs.map { manager.composeTab(for: .init(workspaceID: workspace.id, tabID: $0.id)) ?? $0 }
            )
        }
        let (shown, tabs) = open ?? (nil, workspace.composeTabs)
        return (shown, Dictionary(tabs.compactMap { tab in tab.activeChatSessionID.map { (tab.id, $0) } }, uniquingKeysWith: { $1 }))
    }

    private func prepareChange(from origin: MCPBoundTab) async throws {
        try await origin.requireCurrent()
        try await MCPDomainMutationCommitContext.willCommit()
    }

    @MainActor
    private func edit(
        in window: WindowState, clearsOverride: Bool = false, _ change: (inout String) -> Void
    ) async throws -> Reading {
        guard let tabID, let identity else { throw unavailable }
        let manager = window.workspaceManager
        guard let previous = editorTab(in: window)?.promptText else { throw unavailable }
        var text = previous
        change(&text)
        if text != previous, manager.composeTab(for: identity)?.hasDefaultName == true, let title = ComposeTabState.taskTitle(from: text) {
            if manager.activeWorkspaceID == workspaceID {
                window.promptManager.renameComposeTab(tabID, to: title)
            } else {
                _ = manager.updateComposeTabPresentation(workspaceID: workspaceID, tabIDs: [tabID]) { _, tab in
                    tab.name = title
                    tab.lastModified = Date()
                }
            }
        }
        guard var tab = manager.composeTab(for: identity) else { throw unavailable }
        tab.promptText = text
        if clearsOverride { tab.contextOverrides = .init() }
        guard manager.updateComposeTabStoredOnly(tab, inWorkspaceID: workspaceID) else { throw unavailable }
        // Another window can show the same tab. Update it unless the user has typed something else there.
        for open in holdingWindows() where showsTab(open) && (open === window || open.promptManager.promptText == previous) {
            open.promptManager.promptText = text
        }
        var reading = Reading(tab: tab)
        if case .rejected = await manager.pollAndSaveStateWithOutcomeAsync(workspaceID: workspaceID) {
            reading.note = Self.unsavedNote
        }
        return reading
    }

    /// Reapplies the change when another writer got in first, so neither change is lost.
    func commitToRecord(
        from origin: MCPBoundTab, basis: Basis, onlyIf holds: @escaping @Sendable () async -> Bool = { true },
        _ change: @Sendable (inout WorkspaceModel, Int) throws -> Void
    ) async throws -> WorkspaceModel {
        let connectionID = origin.connectionID
        for _ in 0 ..< 4 {
            guard let snapshot = await store.canonicalWorkspaceSnapshot(workspaceID),
                  snapshot.health.acceptsMutations,
                  var workspace = try? JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes),
                  !workspace.composeTabsDecodeWasLossy
            else { throw unavailable }
            let index: Int
            let contextRevision: UInt64?
            if let context {
                guard let revisions = snapshot.contexts.first(where: { $0.metadata.identity == context })?.revisions,
                      workspace.composeTabs.count(where: { $0.id == context.contextID }) == 1,
                      !workspace.stashedTabs.contains(where: { $0.tab.id == context.contextID }),
                      let found = workspace.composeTabs.firstIndex(where: { $0.id == context.contextID })
                else { throw unavailable }
                index = found
                contextRevision = revisions.workingRevision
            } else {
                index = -1
                contextRevision = nil
            }
            let before = workspace
            try check(basis, in: before)
            try change(&workspace, index)
            guard workspace != before else { return workspace }
            // The store only accepts a tab's own revision for a change to that tab alone.
            let changedTabs = zip(before.composeTabs, workspace.composeTabs).filter { $0 != $1 }.map(\.0.id)
            let document = try DomainWorkspaceDocument.decode(
                documentBytes: JSONEncoder().encode(workspace), fileURL: snapshot.document.fileURL
            )
            let outcome = await store.replaceWorkingContext(
                document: document, workspaceRevision: snapshot.revisions.workingRevision,
                contextRevision: tabID.flatMap { changedTabs == [$0] ? contextRevision : nil }, connectionID: connectionID,
                validatesOrigin: {
                    guard await origin.isCurrent() else { return false }
                    return await holds()
                },
                isCurrent: { origin.holdsTab && (try? check(basis, in: before)) != nil }
            )
            try check(basis, in: before)
            if outcome.errorCode == nil, outcome.workspace?.document.contentDigest == document.contentDigest { return workspace }
            guard origin.holdsTab, await holds() else { throw MCPFileToolAuthorityFailure.superseded }
            guard outcome.errorCode == .stateConflict else { throw AgentHostWorkspaceResources.Failure.contextChanged }
        }
        throw AgentHostWorkspaceResources.Failure.contextChanged
    }

    // MARK: Windows

    /// The open windows that hold the tab (or its workspace, when tabless), known without a visit
    /// to the main thread. The list changes in the same main-actor turn as the windows and their tabs.
    private var holders: [MCPRoutingInventory.Window] {
        holders(in: MCPRoutingInventory.shared.snapshot.windows)
    }

    private func holders(in windows: [MCPRoutingInventory.Window]) -> [MCPRoutingInventory.Window] {
        windows.filter { window in
            !window.isClosing && window.workspaces.contains { workspace in
                workspace.id == workspaceID && (tabID.map { id in workspace.composeTabs.contains { $0.id == id } } ?? true)
            }
        }
    }

    var hasEditor: Bool {
        !holders.isEmpty
    }

    /// Runs `work` with the window that edits the tab. Without one, the answer is nil and the main
    /// thread isn't needed.
    func inEditor<Answer>(
        _ work: @MainActor @Sendable (WindowState) async throws -> Answer?
    ) async rethrows -> Answer? {
        guard hasEditor else { return nil }
        return try await visitEditor(work)
    }

    @MainActor
    private func visitEditor<Answer>(
        _ work: @MainActor @Sendable (WindowState) async throws -> Answer?
    ) async rethrows -> Answer? {
        guard let window = holdingWindows().max(by: { rank($0) < rank($1) }) else { return nil }
        return try await work(window)
    }

    @MainActor
    private func holdingWindows() -> [WindowState] {
        holders.compactMap { WindowStatesManager.shared.window(withID: $0.windowID) }
    }

    @MainActor
    private func showsTab(_ window: WindowState) -> Bool {
        guard let tabID else { return false }
        return window.workspaceManager.activeWorkspaceID == workspaceID && window.promptManager.activeComposeTabID == tabID
    }

    /// The window that shows the tab, else one that has its workspace open, else any that holds it.
    /// The window the client named only breaks a tie.
    @MainActor
    private func rank(_ window: WindowState) -> Int {
        (showsTab(window) ? 4 : 0)
            + (window.workspaceManager.activeWorkspaceID == workspaceID ? 2 : 0)
            + (ObjectIdentifier(window) == namedWindow?.windowStateIdentity ? 1 : 0)
    }

    @MainActor
    private func editorTab(in window: WindowState, flushingSelection: Bool = false) -> ComposeTabState? {
        guard let tabID else { return nil }
        return window.workspaceManager.collectMCPTabContextComposeSnapshot(
            tabID: tabID, workspaceID: workspaceID, captureActiveUIState: true, flushPendingUISelection: flushingSelection
        )?.snapshot
    }
}
