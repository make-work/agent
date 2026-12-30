import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptPersistence
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

@MainActor
struct WindowStateComposition {
    let workspaceResources: AgentHostWorkspaceResources
    let workspaceFileContextStore: WorkspaceFileContextStore
    let workspaceSearchService: WorkspaceSearchService
    let selectionCoordinator: WorkspaceSelectionCoordinator
    let workspaceFilesViewModel: WorkspaceFilesViewModel
    let settingsManager: WindowSettingsManager
    let promptManager: PromptViewModel
    let oracleViewModel: OracleViewModel
    let apiSettingsViewModel: APISettingsViewModel
    let contextBuilderAgentViewModel: ContextBuilderAgentViewModel
    let agentModeViewModel: AgentModeViewModel
    #if DEBUG
        let agentChatStressHarness: AgentChatStressHarness?
    #endif
    let mcpServer: MCPServerViewModel
    let closeCoordinator: WindowCloseCoordinator
    let keyManager: KeyManager
    let aiQueriesService: AIQueriesService
    let chatDataService: ChatDataService
    let workspaceManager: WorkspaceManagerViewModel
    let workspaceCatalogStore: WorkspaceCatalogStore?
    let workspaceRuntimeRegistry: WorkspaceRuntimeRegistry?
    let domainWorkspacePresentationBridge: DomainWorkspacePresentationBridge?
}

@MainActor
enum WindowStateCompositionFactory {
    typealias AgentModeViewModelFactory = (Int, PromptViewModel, WorkspaceManagerViewModel, MCPServerViewModel) -> AgentModeViewModel
    typealias VisibleAgentInstaller = @MainActor (AgentSessionRuntimeHost, AgentHostWorkspaceResources.Lease) async throws -> Void

    /// Prepare one unpublished visible activation. Execution and the catalog live on its
    /// independent route; the physical window route remains for non-Agent tools.
    static func prepareVisibleAgentHost(
        workspace: WorkspaceModel,
        owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner,
        activations: AgentWorkspaceSessionIndexStore,
        resources: AgentHostWorkspaceResources,
        apiSettings: APISettingsViewModel,
        settingsStore: GlobalSettingsStore,
        runtime: MCPDomainRuntime,
        providerResources: AgentRunProviderComposition? = nil,
        claudeControllerFactory: ClaudeAgentModeCoordinator.ClaudeControllerFactory? = nil,
        installExecutionAndCatalog: VisibleAgentInstaller
    ) async throws -> AgentSessionRuntimeHost {
        guard !Task.isCancelled, owner.workspaceID == workspace.id, activations.latestSessionIndexOwner == owner,
              let settings = APISettingsRuntimeLease.acquire(from: apiSettings)
        else {
            AgentModeViewModel.workspaceActivationLog.error(
                "Host admission refused. epoch=\(owner.activationEpoch) cancelled=\(Task.isCancelled) ownerMatchesWorkspace=\(owner.workspaceID == workspace.id) ownerIsLatest=\(activations.latestSessionIndexOwner == owner)"
            )
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        let resourcesWithContexts = resources.withContexts(runtime.contextStore)
        return try await AppSavedAgentSessionExecution.prepareVisibleAgentHost(
            workspace: workspace,
            owner: owner,
            activations: activations,
            resourcesWithContexts: resourcesWithContexts,
            settingsLease: settings,
            settingsStore: settingsStore,
            runtime: runtime,
            providerResources: providerResources,
            claudeControllerFactory: claudeControllerFactory,
            installExecutionAndCatalog: installExecutionAndCatalog
        )
    }

    private static func installVisibleExecution(
        _ host: AgentSessionRuntimeHost, workspaceLease: AgentHostWorkspaceResources.Lease,
        settings: GlobalSettingsStore, service: MCPService
    ) async throws {
        try await AppSavedAgentSessionExecution.installVisibleExecution(
            host,
            workspaceLease: workspaceLease,
            settings: settings,
            service: service
        )
    }

    static func make(
        windowID: Int,
        sharedMCPService: MCPService,
        windowRegistry: WindowStatesManager? = nil,
        deferWindowTools: Bool = false,
        restoredToolsRequest: Bool? = nil,
        restoredToolsExplicitlyDisabled: Bool = false,
        settingsStore: GlobalSettingsStore? = nil,
        domainRuntime: MCPDomainRuntime? = nil,
        contextBuilderProviderFactory: ContextBuilderAgentViewModel.ProviderFactory? = nil,
        keyManager injectedKeyManager: KeyManager? = nil,
        aiQueriesServiceFactory: ((_ keyManager: KeyManager) -> AIQueriesService)? = nil,
        workspaceFileContextStore injectedWorkspaceFileContextStore: WorkspaceFileContextStore? = nil,
        workspaceSearchService injectedWorkspaceSearchService: WorkspaceSearchService? = nil,
        storedPromptPersistence: (any StoredPromptPersistenceServing)? = nil,
        workspaceSwitchTimingPolicy: WorkspaceSwitchTimingPolicy = .production,
        loadStoredAPISettingsDataOnInit: Bool = true,
        automaticProviderModelDiscoveryEnabled: Bool = true,
        codexModelPollingService: CodexModelPollingService = .shared,
        agentModeViewModelFactory: AgentModeViewModelFactory? = nil,
        visibleAgentProviderResources: AgentRunProviderComposition? = nil,
        visibleClaudeControllerFactory: ClaudeAgentModeCoordinator.ClaudeControllerFactory? = nil
    ) -> WindowStateComposition {
        let windowRegistry = windowRegistry ?? .shared
        let settingsStore = settingsStore ?? .shared
        WorkspaceContextStartupInstrumentation.install(AppWorkspaceStartupEventRecorder())
        WorkspaceExternalReadWorkHooks.install(AppWorkspaceExternalReadWorkRecorder())
        VCSAppIntegration.installHooks()
        #if DEBUG
            WorkspacePreparationInstrumentation.install(AppWorkspacePreparationRecorderProvider())
            WorkspaceRootLoadFieldHooks.install(AppWorkspaceRootLoadFieldProvider())
            WorkspaceApplyEditsRebaseProbeHooks.install(AppWorkspaceApplyEditsRebaseProbeRecorder())
        #endif
        // 1) Workspace file context store + thin root/selection facade
        let workspaceResources = AgentHostWorkspaceResources(
            files: injectedWorkspaceFileContextStore ?? AgentHostWorkspaceResources.makeFiles(),
            contexts: domainRuntime?.contextStore
        )
        let workspaceFileContextStore = workspaceResources.files
        let workspaceSearchService = injectedWorkspaceSearchService ?? WorkspaceSearchService()
        let workspaceFilesViewModel = WorkspaceFilesViewModel(
            workspaceFileContextStore: workspaceFileContextStore,
            settingsStore: settingsStore,
            restorePerfRecorder: AppWorkspaceRestorePerfRecorder()
        )

        // 2) AI queries
        let keyManager = injectedKeyManager ?? KeyManager()
        let aiQueriesService = aiQueriesServiceFactory?(keyManager)
            ?? AIQueriesService(keyManager: keyManager)

        // 3) API Settings
        let apiSettingsViewModel = APISettingsViewModel(
            aiQueriesService: aiQueriesService,
            keyManager: keyManager,
            loadStoredDataOnInit: loadStoredAPISettingsDataOnInit && automaticProviderModelDiscoveryEnabled,
            claudeAccountProbe: windowRegistry.claudeAccountProbe,
            codexModelPollingService: codexModelPollingService
        )

        // 5) Settings Manager (per-window overlay)
        let settingsManager = WindowSettingsManager(windowID: windowID, store: settingsStore)

        // 6) Prompt
        let promptManager = PromptViewModel(
            fileManager: workspaceFilesViewModel,
            aiQueriesService: aiQueriesService,
            apiSettingsViewModel: apiSettingsViewModel,
            windowID: windowID,
            settingsManager: settingsManager,
            storedPromptPersistence: storedPromptPersistence,
            refreshAvailableModelsOnInit: loadStoredAPISettingsDataOnInit && automaticProviderModelDiscoveryEnabled,
            perfRecorder: AppAgentModePerfRecorder()
        )

        // 7) The workspace manager projects the domain's workspace authority into this presenter,
        // while process-owned WorkspaceCatalogStore and WorkspaceRuntimeRegistry serve lightweight
        // metadata and shared active workspace runtimes across windows.
        let workspaceCatalogStore = domainRuntime.map {
            AppDomainRuntimeComposition.shared.workspaceCatalogStore(for: $0)
        }
        workspaceCatalogStore?.start()
        let workspaceRuntimeRegistry = domainRuntime.map {
            AppDomainRuntimeComposition.shared.workspaceRuntimeRegistry(for: $0)
        }
        let domainWorkspaceClient = domainRuntime.map {
            DomainWorkspaceAuthorityClient(store: $0.workspaceStore, windowID: windowID, metadataPathPolicy: $0.configuration.metadataPathPolicy)
        }
        let workspaceManager = WorkspaceManagerViewModel(
            fileManager: workspaceFilesViewModel,
            promptViewModel: promptManager,
            workspaceSearchService: workspaceSearchService,
            domainWorkspaceAuthorityClient: domainWorkspaceClient,
            workspaceCatalogStore: workspaceCatalogStore,
            windowRegistry: windowRegistry,
            switchTimingPolicy: workspaceSwitchTimingPolicy,
            restorePerfRecorder: AppWorkspaceRestorePerfRecorder()
        )
        let domainWorkspacePresentationBridge = domainWorkspaceClient.map {
            DomainWorkspacePresentationBridge(
                workspaceManager: workspaceManager,
                client: $0,
                catalogStore: workspaceCatalogStore
            )
        }
        if let bridge = domainWorkspacePresentationBridge {
            // Weak captures: the Bridge already holds the manager weakly; no retain cycle or new owner.
            workspaceManager.installDomainCatalogRefresh(
                request: { [weak bridge] isRetry in bridge?.requestCatalogRefresh(isRetry: isRetry) },
                cancel: { [weak bridge] in bridge?.cancelCatalogRefresh() },
                awaitRefresh: { [weak bridge] in await bridge?.refreshForAgentAdmission() ?? false }
            )
        }
        domainWorkspacePresentationBridge?.start()
        let selectionCoordinator = WorkspaceSelectionCoordinator(
            workspaceManager: workspaceManager,
            store: workspaceFileContextStore
        )
        workspaceFilesViewModel.attachSelectionCoordinator(selectionCoordinator)
        workspaceManager.attachSelectionCoordinator(selectionCoordinator)
        promptManager.attachSelectionCoordinator(selectionCoordinator)

        // 10) Chat
        let chatDataService = ChatDataService()
        let oracleViewModel = OracleViewModel(
            aiQueriesService: aiQueriesService,
            promptViewModel: promptManager,
            workspaceManager: workspaceManager,
            chatData: chatDataService,
            restorePerfRecorder: AppWorkspaceRestorePerfRecorder()
        )

        // 11) MCP server (one listener app-wide, this window may be owner)
        let applyEditsApprovalStore = ApplyEditsApprovalStore.shared
        let resolvedDomainRuntime = domainRuntime ?? AppDomainRuntimeComposition.shared.runtime
        let routeResources = MCPHostRouteResources(
            identity: MCPHostRouteIdentity(id: UUID(), routeID: windowID, kind: .independent),
            coordinator: resolvedDomainRuntime.routingCoordinator,
            runtime: resolvedDomainRuntime
        )
        let windowTabClient = MCPTabClientResources.window(
            store: resolvedDomainRuntime.workspaceStore,
            contexts: resolvedDomainRuntime.contextStore,
            settings: settingsStore,
            apiSettings: apiSettingsViewModel,
            workspaceRuntimeRegistry: workspaceRuntimeRegistry,
            fallbackFileStore: workspaceFileContextStore,
            contextBuilderProviderFactory: contextBuilderProviderFactory
        )
        let mcpServer = MCPServerViewModel(
            service: sharedMCPService,
            deferWindowTools: deferWindowTools,
            restoredToolsRequest: restoredToolsRequest,
            restoredToolsExplicitlyDisabled: restoredToolsExplicitlyDisabled,
            perfRecorder: AppAgentModePerfRecorder(),
            promptVM: promptManager,
            oracleVM: oracleViewModel,
            workspaceManager: workspaceManager,
            selectionCoordinator: selectionCoordinator,
            windowID: windowID,
            workspaceSearch: { [workspaceFilesViewModel, workspaceManager] pattern, mode, isRegex, caseInsensitive, maxPaths, maxMatches, paths, includeExtensions, excludePatterns, contextLines, wholeWord, countOnly, fuzzySpaceMatching, rootScope in
                let store = workspaceFilesViewModel.workspaceFileContextStore
                let result = try await StoreBackedWorkspaceSearch.search(
                    pattern: pattern,
                    mode: mode,
                    isRegex: isRegex,
                    caseInsensitive: caseInsensitive,
                    maxPaths: maxPaths,
                    maxMatches: maxMatches,
                    paths: paths,
                    includeExtensions: includeExtensions,
                    excludePatterns: excludePatterns,
                    contextLines: contextLines,
                    wholeWord: wholeWord,
                    countOnly: countOnly,
                    fuzzySpaceMatching: fuzzySpaceMatching,
                    rootScope: rootScope,
                    store: store,
                    workspaceManager: workspaceManager
                )
                guard store === workspaceFilesViewModel.workspaceFileContextStore else {
                    throw StoreBackedWorkspaceSearchError.workspaceReadinessSuperseded
                }
                return result
            },
            ensureGitDataRootLoaded: { [fileManager = workspaceFilesViewModel] workspace, workspaceManager in
                try await fileManager.ensureGitDataRootLoaded(
                    workspace: workspace,
                    workspaceManager: workspaceManager
                )
            },
            domainRoutingCoordinator: resolvedDomainRuntime.routingCoordinator,
            routeResources: routeResources,
            domainWorkspaceAuthorityClient: domainWorkspaceClient,
            domainReadSideEffectCoordinator: resolvedDomainRuntime.readSideEffectCoordinator,
            domainReadRuntimeIdentity: resolvedDomainRuntime.identity,
            tabClientResources: windowTabClient.resources,
            releaseTabClientLeases: windowTabClient.releaseLeases
        )
        let closeCoordinator = WindowCloseCoordinator()

        // 12) Context Builder agent (needs mcpServer reference)
        let contextBuilderAgentViewModel = ContextBuilderAgentViewModel(
            promptManager: promptManager,
            workspaceManager: workspaceManager,
            mcpServer: mcpServer,
            oracleViewModel: oracleViewModel,
            settingsManager: settingsStore,
            providerFactory: contextBuilderProviderFactory,
            codexModelPollingService: codexModelPollingService,
            automaticModelPollingEnabled: automaticProviderModelDiscoveryEnabled,
            perfRecorder: AppAgentModePerfRecorder()
        )

        let canonicalWorkspaceHostPreparation: AgentModeViewModel.CanonicalWorkspaceHostPreparation? = if agentModeViewModelFactory == nil, let domainRuntime {
            { workspace, owner, activations in
                let resources = if let workspaceRuntimeRegistry, injectedWorkspaceFileContextStore == nil {
                    await AgentHostWorkspaceResources.attach(
                        workspaceID: workspace.id, rootPaths: workspace.repoPaths, registry: workspaceRuntimeRegistry, contexts: domainRuntime.contextStore
                    )
                } else {
                    workspaceResources
                }
                do {
                    return try await prepareVisibleAgentHost(
                        workspace: workspace, owner: owner, activations: activations,
                        resources: resources, apiSettings: apiSettingsViewModel, settingsStore: settingsStore,
                        runtime: domainRuntime, providerResources: visibleAgentProviderResources,
                        claudeControllerFactory: visibleClaudeControllerFactory
                    ) { host, roots in
                        try await installVisibleExecution(host, workspaceLease: roots, settings: settingsStore, service: sharedMCPService)
                    }
                } catch {
                    await resources.releaseRuntimeAttachment()
                    throw error
                }
            }
        } else {
            nil
        }

        // 13) Bootstrap the presenter. A real workspace activation replaces the empty bootstrap
        // scope with an independent canonical host before restoring or creating its sessions.
        let agentModeViewModel: AgentModeViewModel
        if let agentModeViewModelFactory {
            agentModeViewModel = agentModeViewModelFactory(windowID, promptManager, workspaceManager, mcpServer)
        } else {
            let paths = AgentSessionRuntimeHost.makeSessionWorkspaceProviders {
                MCPRoutingInventory.shared.snapshot.window(withID: windowID)?.activeWorkspace?.repoPaths.first
            }
            let runtimeHost = AgentSessionRuntimeHost(
                bootstrapRoute: routeResources,
                workspacePath: paths.sessionWorkspacePath,
                runtimeWorkspacePaths: paths.codexRuntimeWorkspacePaths,
                connectionPolicyInstaller: AgentSessionRuntimeHost.defaultConnectionPolicyInstaller,
                modelRouterSettingsStore: settingsStore,
                catalogDiagnosticsSink: AppAgentSessionLinkCatalogEventSink(),
                perfRecorder: AppAgentModePerfRecorder()
            )
            agentModeViewModel = AgentModeViewModel(
                windowID: windowID,
                runtimeHost: runtimeHost,
                promptManager: promptManager,
                workspaceManager: workspaceManager,
                mcpServer: mcpServer,
                attachmentPersistenceIsSuppressed: { AppLaunchConfiguration.current.suppressesAgentSessionPersistence },
                oracleViewModel: oracleViewModel,
                applyEditsApprovalStore: applyEditsApprovalStore,
                modelRouterSettingsStore: settingsStore,
                usesProductionAgentDefaultsAndModelPolling: automaticProviderModelDiscoveryEnabled,
                catalogDiagnosticsSink: AppAgentSessionLinkCatalogEventSink(),
                restorePerfRecorder: AppWorkspaceRestorePerfRecorder(),
                perfRecorder: AppAgentModePerfRecorder(),
                canonicalWorkspaceHostPreparation: canonicalWorkspaceHostPreparation
            )
        }
        agentModeViewModel.ui.sharedSession.resolveActions = AgentWindowSessionActions.live
        agentModeViewModel.preparedSessionRuntimes = WindowStatesManager.shared.agentSessionLinksHost
        let allowDebugCensusFallback = domainRuntime == nil || agentModeViewModelFactory != nil
        agentModeViewModel.providerSwitchExactOwnerProbe = { session in
            AgentMCPCanonicalSessionResolver.isExactProviderSwitchOwner(
                session,
                allowDebugCensusFallback: allowDebugCensusFallback
            )
        }

        #if DEBUG
            let agentChatStressHarness: AgentChatStressHarness? = if let stressConfiguration = AppLaunchConfiguration.current.agentChatStress {
                AgentChatStressHarness(
                    configuration: stressConfiguration,
                    agentModeViewModel: agentModeViewModel,
                    promptManager: promptManager,
                    workspaceManager: workspaceManager,
                    windowID: windowID
                )
            } else {
                nil
            }
        #endif

        // 14) Register workspace switch session providers
        workspaceManager.registerSwitchSessionProvider(
            ChatWorkspaceSwitchSessionProvider(
                workspaceManager: workspaceManager,
                oracleViewModel: oracleViewModel
            )
        )
        workspaceManager.registerSwitchSessionProvider(
            ContextBuilderWorkspaceSwitchSessionProvider(
                contextBuilderAgentViewModel: contextBuilderAgentViewModel
            )
        )
        workspaceManager.registerSwitchSessionProvider(
            AgentModeWorkspaceSwitchSessionProvider(
                agentModeViewModel: agentModeViewModel
            )
        )

        #if DEBUG
            return WindowStateComposition(
                workspaceResources: workspaceResources,
                workspaceFileContextStore: workspaceFileContextStore,
                workspaceSearchService: workspaceSearchService,
                selectionCoordinator: selectionCoordinator,
                workspaceFilesViewModel: workspaceFilesViewModel,
                settingsManager: settingsManager,
                promptManager: promptManager,
                oracleViewModel: oracleViewModel,
                apiSettingsViewModel: apiSettingsViewModel,
                contextBuilderAgentViewModel: contextBuilderAgentViewModel,
                agentModeViewModel: agentModeViewModel,
                agentChatStressHarness: agentChatStressHarness,
                mcpServer: mcpServer,
                closeCoordinator: closeCoordinator,
                keyManager: keyManager,
                aiQueriesService: aiQueriesService,
                chatDataService: chatDataService,
                workspaceManager: workspaceManager,
                workspaceCatalogStore: workspaceCatalogStore,
                workspaceRuntimeRegistry: workspaceRuntimeRegistry,
                domainWorkspacePresentationBridge: domainWorkspacePresentationBridge
            )
        #else
            return WindowStateComposition(
                workspaceResources: workspaceResources,
                workspaceFileContextStore: workspaceFileContextStore,
                workspaceSearchService: workspaceSearchService,
                selectionCoordinator: selectionCoordinator,
                workspaceFilesViewModel: workspaceFilesViewModel,
                settingsManager: settingsManager,
                promptManager: promptManager,
                oracleViewModel: oracleViewModel,
                apiSettingsViewModel: apiSettingsViewModel,
                contextBuilderAgentViewModel: contextBuilderAgentViewModel,
                agentModeViewModel: agentModeViewModel,
                mcpServer: mcpServer,
                closeCoordinator: closeCoordinator,
                keyManager: keyManager,
                aiQueriesService: aiQueriesService,
                chatDataService: chatDataService,
                workspaceManager: workspaceManager,
                workspaceCatalogStore: workspaceCatalogStore,
                workspaceRuntimeRegistry: workspaceRuntimeRegistry,
                domainWorkspacePresentationBridge: domainWorkspacePresentationBridge
            )
        #endif
    }
}
