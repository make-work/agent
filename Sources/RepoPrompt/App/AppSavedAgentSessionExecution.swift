import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// App composition for a saved Agent carrier. Dependencies describe app authority, not an
/// active presenter. Runtime publication still happens only through the canonical store.
@AgentSessionActor
enum AppSavedAgentSessionExecution {
    private static let workspaceActivationLog = Logger(subsystem: "com.repoprompt.agents", category: "WorkspaceActivation")

    typealias Target = AgentSavedSessionTargetLoader.Target
    typealias InstallRoute = @AgentSessionActor (AgentSessionRuntimeHost) async throws -> Void

    static func liveProviderResources() async -> AgentRunProviderComposition {
        .live()
    }

    struct ApprovedLinkOrigin {
        let observer: DomainAgentSessionLinkEndpointIdentity
        let target: AgentSessionRuntimeStore.WriterIdentity
        let canonicalWriters: [AgentSessionRuntimeStore.WriterIdentity]
    }

    /// Retain both admitted incarnations across the asynchronous administration call.
    static let approvedLinkOrigin = BoxedTaskLocal<ApprovedLinkOrigin?>(nil)

    /// The admission continuation can read canonical bytes asynchronously; the membership
    /// projector stays synchronous and joins this proof to the still-current exact writer.
    static func captureApprovedLinkOrigin(
        observer: DomainAgentSessionLinkEndpointIdentity, writer: AgentSessionRuntimeStore.Writer
    ) async -> ApprovedLinkOrigin {
        let candidates = [writer] + [exactLinkObserverWriter(observer)].compactMap(\.self)
        let allowed = await canonicalLinkWriters(candidates, expectedObserver: observer)
        return .init(observer: observer, target: writer.identity, canonicalWriters: allowed)
    }

    static func revalidateApprovedLinkOrigin(_ origin: ApprovedLinkOrigin, writer: AgentSessionRuntimeStore.Writer) async -> Bool {
        guard origin.target == writer.identity else { return false }
        let candidates = [writer] + [exactLinkObserverWriter(origin.observer)].compactMap(\.self)
        let expected = origin.canonicalWriters
        guard !expected.isEmpty else { return true } // This transaction did not use a canonical fallback.
        let current = await canonicalLinkWriters(candidates.filter { expected.contains($0.identity) }, expectedObserver: origin.observer)
        return expected.allSatisfy { current.contains($0) }
    }

    private static func exactLinkObserverWriter(_ observer: DomainAgentSessionLinkEndpointIdentity) -> AgentSessionRuntimeStore.Writer? {
        guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
            sessionID: observer.sessionID, expectedWorkspaceID: observer.workspaceID
        ), writer.scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: observer.tabID) == observer else { return nil }
        return writer
    }

    private static func canonicalLinkWriters(
        _ writers: [AgentSessionRuntimeStore.Writer], expectedObserver: DomainAgentSessionLinkEndpointIdentity
    ) async -> [AgentSessionRuntimeStore.WriterIdentity] {
        let receipts = writers.compactMap { writer in
            writer.scope.executableHost.map { (writer: writer, host: $0, activation: $0.workspaceActivation) }
        }
        guard let runtime = receipts.first?.host.route,
              receipts.allSatisfy({ $0.host.route.domainRuntimeIdentity == runtime.domainRuntimeIdentity })
        else { return [] }
        let snapshots = await runtime.canonicalWorkspaceSnapshots(Set(receipts.map(\.writer.identity.workspaceID)))
        guard !Task.isCancelled else { return [] }
        return receipts.compactMap { receipt -> AgentSessionRuntimeStore.WriterIdentity? in
            let identity = receipt.writer.identity
            let host = receipt.host
            let tabID = receipt.writer.session.tabID
            guard let snapshot = snapshots[identity.workspaceID], snapshot.health != .removed,
                  !host.route.isClosing, host.workspaceActivation === receipt.activation,
                  (try? receipt.writer.admitCommand().get()) != nil,
                  identity.sessionID != expectedObserver.sessionID
                  || receipt.writer.scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: tabID) == expectedObserver
            else { return nil }
            if let activation = receipt.activation {
                guard activation.owns(scope: receipt.writer.scope, route: host.route),
                      activation.executionTab(in: snapshot, workspaceID: identity.workspaceID, tabID: tabID, sessionID: identity.sessionID) != nil
                else { return nil }
            } else {
                let matches = snapshot.contexts.filter { $0.metadata.identity.contextID == tabID && $0.health != .removed }
                let tab = matches.first.flatMap { try? JSONDecoder().decode(ComposeTabState.self, from: $0.metadata.documentBytes) }
                guard matches.count == 1, tab?.id == tabID, tab?.activeAgentSessionID == identity.sessionID else { return nil }
            }
            return identity
        }
    }

    struct ProviderEnvironment {
        let resources: AgentRunProviderComposition
        let settings: APISettingsViewModel
        var claudeControllerFactory: ClaudeAgentModeCoordinator.ClaudeControllerFactory?
        var mcpTransport: MCPService?
        var modelRouterSettings: GlobalSettingsStore?

        nonisolated init(
            resources: AgentRunProviderComposition,
            settings: APISettingsViewModel,
            claudeControllerFactory: ClaudeAgentModeCoordinator.ClaudeControllerFactory? = nil,
            mcpTransport: MCPService? = nil,
            modelRouterSettings: GlobalSettingsStore? = nil
        ) {
            self.resources = resources
            self.settings = settings
            self.claudeControllerFactory = claudeControllerFactory
            self.mcpTransport = mcpTransport
            self.modelRouterSettings = modelRouterSettings
        }
    }

    struct Lookup {
        let target: Target
        let catalog: AgentSavedSessionTargetLoader.Catalog
    }

    static func resolve(
        _ sessionID: UUID, domain: MCPDomainRuntime, workspaceID: UUID? = nil,
        isStillAuthorized: @AgentSessionActor () -> Bool
    ) async throws -> Lookup {
        try await resolve(sessionID, store: domain.workspaceStore, workspaceID: workspaceID, isStillAuthorized: isStillAuthorized)
    }

    /// A caller with an already-proven workspace can resolve within it. The unscoped
    /// lookup still requires a complete catalog before it can rule out duplicate targets.
    static func resolve(
        _ sessionID: UUID, store: DomainWorkspaceStore, workspaceID: UUID? = nil,
        isStillAuthorized: @AgentSessionActor () -> Bool
    ) async throws -> Lookup {
        let snapshots: [DomainWorkspaceSnapshot]
        let catalogRevision: UInt64?
        let unavailableIDs: Set<UUID>
        if let workspaceID {
            guard let exact = await store.canonicalWorkspaceSnapshot(workspaceID), exact.health.acceptsMutations else {
                throw AgentSavedSessionTargetLoader.Failure.changed
            }
            snapshots = [exact]
            catalogRevision = nil
            unavailableIDs = []
        } else {
            let catalog = await store.snapshot()
            guard catalog.isBootstrapped else { throw AgentSavedSessionTargetLoader.Failure.changed }
            unavailableIDs = catalog.unavailableWorkspaceIDs
            if !unavailableIDs.isEmpty, await !store.unavailableWorkspacesAreProvenAbsent(unavailableIDs) {
                guard !Task.isCancelled, isStillAuthorized() else { throw AgentSavedSessionTargetLoader.Failure.changed }
                throw AgentSavedSessionTargetLoader.Failure.catalogIncomplete
            }
            snapshots = catalog.workspaces.filter { $0.health != .removed }
            catalogRevision = catalog.catalogRevision
        }
        guard !Task.isCancelled, isStillAuthorized() else { throw AgentSavedSessionTargetLoader.Failure.changed }
        let workspaces = try snapshots.map { try WorkspaceModel.sessionWorkspace(from: $0.document) }
        func workspace(_ id: UUID) -> WorkspaceModel? {
            workspaces.first { $0.id == id }
        }
        let target = try await AgentSavedSessionTargetLoader.load(
            sessionID: sessionID, workspaces: workspaces,
            readRecord: { try await AgentSessionDataService.shared.metadataRecordForSessionID($0, for: $1) },
            currentMetadata: { _ in nil }, currentWorkspace: workspace,
            isAvailable: { !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: sessionID) },
            isCurrent: { _ in isStillAuthorized() }
        ).get()
        let validate: @AgentSessionActor (Target) async -> Bool = { candidate in
            let current: DomainWorkspaceSnapshot?
            if let catalogRevision {
                // A temporary folder can return without a catalog revision change. Re-prove
                // absence and check the same membership after the probe suspends.
                if !unavailableIDs.isEmpty, await !store.unavailableWorkspacesAreProvenAbsent(unavailableIDs) { return false }
                let latest = await store.snapshot()
                guard latest.catalogRevision == catalogRevision, latest.unavailableWorkspaceIDs == unavailableIDs else { return false }
                if !unavailableIDs.isEmpty {
                    let loadedIDs = latest.workspaces.lazy.filter { $0.health != .removed }.map(\.document.workspaceID)
                    guard latest.health.acceptsMutations, Set(loadedIDs) == Set(workspaces.map(\.id)) else { return false }
                }
                current = latest.workspaces.first { $0.document.workspaceID == candidate.workspace.id }
            } else {
                current = await store.canonicalWorkspaceSnapshot(candidate.workspace.id)
            }
            guard let original = snapshots.first(where: { $0.document.workspaceID == candidate.workspace.id }),
                  let current, current.health != .removed,
                  current.document.fileURL == original.document.fileURL,
                  workspaceID == nil || current.health.acceptsMutations,
                  let decoded = try? WorkspaceModel.sessionWorkspace(from: current.document) else { return false }
            return candidate.carrier(in: decoded) != nil
        }
        guard await validate(target), !Task.isCancelled, isStillAuthorized() else {
            throw AgentSavedSessionTargetLoader.Failure.changed
        }
        return Lookup(target: target, catalog: .init(
            workspaces: { workspaces }, currentWorkspace: workspace, currentMetadata: { _, _ in nil },
            isCurrent: { candidate in workspace(candidate.workspace.id).flatMap { candidate.carrier(in: $0) } != nil },
            validateCanonicalTarget: validate
        ))
    }

    static func hydrateOriginal(
        _ writer: AgentSessionRuntimeStore.Writer, lookup: Lookup,
        isStillAuthorized: @escaping @AgentSessionActor () -> Bool
    ) async throws -> AgentSavedSessionTargetLoader.RuntimeLoad {
        guard let host = writer.scope.executableHost, !host.route.isClosing,
              writer.identity.workspaceID == lookup.target.workspace.id else { throw AgentSavedSessionTargetLoader.Failure.changed }
        let workspace = lookup.target.workspace
        let storage = AgentSessionStorageInputs(
            workspaceID: workspace.id, workspaceWithID: { $0 == workspace.id ? workspace : nil },
            displayName: { _ in lookup.target.entry.name }, isSuppressed: { AppLaunchConfiguration.current.suppressesAgentSessionPersistence },
            attachmentWorkspaceDirectory: { FileManager.default.temporaryDirectory }
        )
        let availability: AgentModelCatalog.AvailabilityContext = if let available = host.workspaceActivation?.modelAvailability {
            available
        } else {
            await W25AppHostMainActorBridge.agentModeAvailabilityContext(settings: try await makeProviderSettings())
        }
        try Task.checkCancellation()
        guard isStillAuthorized(), writer.isCurrent, !host.route.isClosing else {
            throw AgentSavedSessionTargetLoader.Failure.changed
        }
        return try await AgentSavedSessionTargetLoader.loadRuntime(
            sessionID: writer.identity.sessionID, scope: writer.scope, catalog: lookup.catalog, storage: storage,
            selection: { AgentSessionHydrationRuntime.selection(for: $0, availability: availability, codexDynamicModels: nil) },
            codexPolicy: { host.codexCoordinator.selectionPolicy(forModelRaw: $0.modelRaw, includeGlobalFallback: true) },
            isStillAuthorized: { isStillAuthorized() && !host.route.isClosing }, originalColdWriter: writer
        ).get()
    }

    static func compose(
        target: Target, catalog: AgentSavedSessionTargetLoader.Catalog,
        domain: MCPDomainRuntime, installRoute: InstallRoute, providerEnvironment: ProviderEnvironment?,
        rootProbeCheckpoint: WorkspaceRootDirectoryProbe.Checkpoint?, isStillAuthorized: @escaping @AgentSessionActor () -> Bool
    ) async throws -> AgentSavedSessionTargetLoader.RuntimeLoad {
        try Task.checkCancellation()
        guard isStillAuthorized(), !AppLaunchConfiguration.current.suppressesAgentSessionPersistence else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }

        let workspace = target.workspace
        let loadablePaths = StandardizedPath.canonicalWorkspaceRootPaths(
            await W25AppHostMainActorBridge.loadableRepoPaths(for: workspace)
        )
        if !loadablePaths.isEmpty {
            let failure = try await WorkspaceRootDirectoryProbe().run(paths: loadablePaths, attemptID: UUID(), checkpoint: rootProbeCheckpoint)
            try Task.checkCancellation()
            guard isStillAuthorized() else { throw AgentSavedSessionTargetLoader.Failure.changed }
            if let failure { throw AgentSavedSessionTargetLoader.Failure.rootsUnavailable(failure) }
        }
        let providerSettings = if let providerEnvironment { providerEnvironment.settings } else { try await makeProviderSettings() }
        try Task.checkCancellation()
        guard isStillAuthorized() else { throw AgentSavedSessionTargetLoader.Failure.changed }
        let routeIdentity = await W25AppHostMainActorBridge.allocateHostRouteIdentity()
        let owner = MCPHostRouteResources.LeaseOwner(
            identity: routeIdentity, coordinator: domain.routingCoordinator, runtime: domain
        )
        guard let routeLease = owner.acquire(.execution) else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        let route = owner.route
        let settings = await resolveModelRouterSettings(providerEnvironment)
        let diagnostics = AppAgentSessionLinkCatalogEventSink()
        let perf = AppAgentModePerfRecorder()
        let paths = AgentSessionRuntimeHost.makeSessionWorkspaceProviders {
            StandardizedPath.canonicalWorkspaceRootPaths(
                workspace.isSystemWorkspace ? [] : workspace.repoPaths
            ).first
        }
        let host = AgentSessionRuntimeHost(
            route: route, executionRouteLease: routeLease,
            workspacePath: paths.sessionWorkspacePath, runtimeWorkspacePaths: paths.codexRuntimeWorkspacePaths,
            connectionPolicyInstaller: AgentSessionRuntimeHost.defaultConnectionPolicyInstaller,
            modelRouterSettingsStore: settings, catalogDiagnosticsSink: diagnostics, perfRecorder: perf,
            providerResources: providerEnvironment?.resources, claudeControllerFactory: providerEnvironment?.claudeControllerFactory
        )
        // A saved carrier does not attach a presenter to this physical route. Disposal is
        // requested exactly once, and waits for the transferred execution lease's release.
        await owner.requestTerminalDisposal()
        let authority = route.workspaceAuthority
        let canonicalStorage = AgentSessionPersistenceRuntime.CanonicalStorage(workspaceID: workspace.id) { id in
            guard let snapshot = await authority.canonicalWorkspaceSnapshot(id), snapshot.health != .removed else { return nil }
            return AgentSessionWorkspaceDescriptor(document: snapshot.document)
        }
        let storage = AgentSessionStorageInputs(
            workspaceID: workspace.id, workspaceWithID: { $0 == workspace.id ? workspace : nil },
            displayName: { [weak host] _ in host?.workspaceActivation?.savedTitle ?? target.entry.name }, isSuppressed: { AppLaunchConfiguration.current.suppressesAgentSessionPersistence },
            attachmentWorkspaceDirectory: { FileManager.default.temporaryDirectory }
        )
        host.scope.persistence.composition = storage.persistenceComposition(scope: host.scope, canonicalStorage: canonicalStorage)
        let registry = await W25AppHostMainActorBridge.workspaceRuntimeRegistry(for: domain)
        let resources = await AgentHostWorkspaceResources.attach(
            workspaceID: workspace.id, rootPaths: workspace.repoPaths, registry: registry, contexts: domain.contextStore
        )
        let files = resources.files
        let index = await W25AppHostMainActorBridge.makeSessionIndexStore(workspace: workspace)
        let loaded: AgentSavedSessionTargetLoader.RuntimeLoad
        var pendingRetentions: [WorkspaceFileContextStore.RootRetention] = []
        do {
            guard isStillAuthorized() else { throw AgentSavedSessionTargetLoader.Failure.changed }
            guard let settingsLease = await W25AppHostMainActorBridge.acquireAPISettingsLease(from: providerSettings) else {
                throw AgentHostWorkspaceResources.Failure.authorityUnavailable
            }
            do {
                try await host.installWorkspaceActivation(.init(
                    windowID: route.identity.routeID, authority: authority, activations: index,
                    resources: resources, settings: settingsLease, savedTarget: target
                ), attachmentWorkspaceDirectory: FileManager.default.temporaryDirectory, suppressesAttachmentPersistence: false)
            } catch {
                await W25AppHostMainActorBridge.releaseAPISettingsLease(settingsLease)
                throw error
            }
            let fileSystemSettings = settings.fileSystemSettingsSnapshot()
            var rootIDs: [UUID] = []
            rootIDs.reserveCapacity(loadablePaths.count)
            for path in loadablePaths {
                try Task.checkCancellation()
                guard isStillAuthorized() else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
                do {
                    let retained = try await files.loadOrJoinAndRetainPrimaryRoot(path: path, fileSystemSettings: fileSystemSettings)
                    pendingRetentions.append(retained.retention)
                    rootIDs.append(retained.root.id)
                } catch {
                    guard isStillAuthorized(), !Task.isCancelled else { throw AgentSavedSessionTargetLoader.Failure.changed }
                    throw AgentSavedSessionTargetLoader.Failure.rootsUnavailable(.loadFailed)
                }
            }
            guard let activation = host.workspaceActivation, isStillAuthorized() else {
                throw AgentHostWorkspaceResources.Failure.authorityUnavailable
            }
            try await activation.retainHostFileResources(rootIDs: rootIDs)
            for retention in pendingRetentions {
                await files.releaseRootRetention(retention)
            }
            pendingRetentions.removeAll()
            guard isStillAuthorized(), !Task.isCancelled else { throw AgentSavedSessionTargetLoader.Failure.changed }
            let skillCatalogEntries = await W25AppHostMainActorBridge.sharedSkillCatalogEntries()
            try host.installHostRunExecution(
                sessionTitle: { [weak activation] _ in activation?.savedTitle ?? target.entry.name },
                settings: settings, perf: perf, diagnostics: diagnostics,
                skillCatalogEntries: skillCatalogEntries
            )
            try await installRoute(host)
            var catalog = catalog
            let validateCatalog = catalog.validateCanonicalTarget
            catalog.validateCanonicalTarget = { candidate in
                if let validateCatalog, await !validateCatalog(candidate) { return false }
                guard candidate.workspace.id == workspace.id, candidate.entry.id == target.entry.id,
                      candidate.tab.id == target.tab.id, candidate.stashedTabID == target.stashedTabID,
                      let snapshot = await authority.canonicalWorkspaceSnapshot(workspace.id), snapshot.health != .removed,
                      let current = try? WorkspaceModel.sessionWorkspace(from: snapshot.document)
                else { return false }
                return target.carrier(in: current) != nil
            }
            loaded = try await AgentSavedSessionTargetLoader.loadRuntime(
                sessionID: target.entry.id, scope: host.scope, catalog: catalog, storage: storage,
                selection: { payload in
                    AgentSessionHydrationRuntime.selection(for: payload, availability: activation.modelAvailability ?? .none, codexDynamicModels: nil)
                }, codexPolicy: { host.codexCoordinator.selectionPolicy(forModelRaw: $0.modelRaw, includeGlobalFallback: true) },
                isStillAuthorized: isStillAuthorized
            ).get()
        } catch {
            for retention in pendingRetentions {
                await files.releaseRootRetention(retention)
            }
            if host.workspaceActivation == nil { await resources.releaseRuntimeAttachment() }
            host.beginRetirement().startIfNeeded()
            throw error
        }
        guard loaded.writer.scope === host.scope else {
            host.beginRetirement().startIfNeeded()
            return loaded
        }
        host.scope.retainExecutableHost()
        return loaded
    }

    static func prepareVisibleAgentHost(
        workspace: WorkspaceModel,
        owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner,
        activations: AgentWorkspaceSessionIndexStore,
        resourcesWithContexts: AgentHostWorkspaceResources,
        settingsLease: APISettingsRuntimeLease,
        settingsStore: GlobalSettingsStore,
        runtime: MCPDomainRuntime,
        providerResources: AgentRunProviderComposition?,
        claudeControllerFactory: ClaudeAgentModeCoordinator.ClaudeControllerFactory?,
        installExecutionAndCatalog: @Sendable (AgentSessionRuntimeHost, AgentHostWorkspaceResources.Lease) async throws -> Void
    ) async throws -> AgentSessionRuntimeHost {
        let routeIdentity = await W25AppHostMainActorBridge.allocateHostRouteIdentity()
        let leases = MCPHostRouteResources.LeaseOwner(
            identity: routeIdentity, coordinator: runtime.routingCoordinator, runtime: runtime
        )
        guard let executionLease = leases.acquire(.execution) else {
            workspaceActivationLog.error("Execution route lease refused. epoch=\(owner.activationEpoch)")
            await W25AppHostMainActorBridge.releaseAPISettingsLease(settingsLease)
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        let route = leases.route
        let authority = route.workspaceAuthority
        let paths = AgentSessionRuntimeHost.makeSessionWorkspaceProviders {
            StandardizedPath.canonicalWorkspaceRootPaths(
                workspace.isSystemWorkspace ? [] : workspace.repoPaths
            ).first
        }
        let host = AgentSessionRuntimeHost(
            route: route, executionRouteLease: executionLease,
            workspacePath: paths.sessionWorkspacePath, runtimeWorkspacePaths: paths.codexRuntimeWorkspacePaths,
            connectionPolicyInstaller: AgentSessionRuntimeHost.defaultConnectionPolicyInstaller,
            modelRouterSettingsStore: settingsStore, catalogDiagnosticsSink: AppAgentSessionLinkCatalogEventSink(),
            perfRecorder: AppAgentModePerfRecorder(), providerResources: providerResources,
            claudeControllerFactory: claudeControllerFactory
        )
        // This physical route is exclusive to the activation; the UI attaches to the scope,
        // not the route. Disposal now waits for the one execution lease's acknowledgement.
        await leases.requestTerminalDisposal()
        var stage = "check presenter epoch"
        do {
            try Task.checkCancellation()
            guard await W25AppHostMainActorBridge.isLatestSessionIndexOwner(owner, in: activations) else {
                throw AgentHostWorkspaceResources.Failure.authorityUnavailable
            }
            if !workspace.isEphemeral, await authority.canonicalWorkspaceSnapshot(workspace.id) == nil {
                stage = "bootstrap canonical workspace store"
                _ = await runtime.workspaceStore.snapshot()
                try Task.checkCancellation()
                guard await W25AppHostMainActorBridge.isLatestSessionIndexOwner(owner, in: activations) else {
                    throw AgentHostWorkspaceResources.Failure.authorityUnavailable
                }
            }
            stage = "compose workspace activation"
            let activation = try AgentSessionHostWorkspaceActivation(
                windowID: host.routeID, authority: authority, activations: activations,
                resources: resourcesWithContexts, settings: settingsLease
            )
            stage = "install workspace activation"
            try await host.installWorkspaceActivation(
                activation, attachmentWorkspaceDirectory: FileManager.default.temporaryDirectory,
                suppressesAttachmentPersistence: AppLaunchConfiguration.current.suppressesAgentSessionPersistence
            )
            try Task.checkCancellation()
            stage = "check installed presenter currency"
            guard activation.isPresenterCurrent else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
            stage = "prepare Agent workspace resources"
            let workspaceLease = try await activation.prepareVisibleWorkspace(
                fileSystemSettings: settingsStore.fileSystemSettingsSnapshot()
            )
            stage = "install execution and model catalog"
            try await installExecutionAndCatalog(host, workspaceLease)
            stage = "validate composed host"
            let current = await authority.canonicalWorkspaceSnapshot(workspace.id)
            try Task.checkCancellation()
            let checks = [
                ("workspace present", current.map { $0.health != .removed } == true),
                ("workspace paths match", current?.document.metadata.canonicalLoadableRepoPaths == workspaceLease.snapshot.document.metadata.canonicalLoadableRepoPaths),
                ("presenter current", activation.isPresenterCurrent),
                ("workspace resources current", workspaceLease.rootsAreCurrent),
                ("no sessions admitted", host.scope.sessions.isEmpty),
                ("execution installed", host.scope.execution != nil),
                ("link execution installed", host.scope.linkExecution != nil),
                ("interactions installed", host.scope.installedInteractions != nil),
                ("persistence installed", host.scope.persistence.composition != nil),
                ("model catalog route current", route.hasCurrentModelCatalogRoute)
            ]
            let failedChecks = checks.filter { !$0.1 }.map(\.0)
            guard failedChecks.isEmpty else {
                stage = "validate composed host: \(failedChecks.joined(separator: ", "))"
                throw AgentHostWorkspaceResources.Failure.authorityUnavailable
            }
            if let current { _ = activation.acceptOversightMetadata(current) }
            return host
        } catch {
            let failure = (error as? AgentHostWorkspaceResources.Failure).map { String(describing: $0) }
                ?? String(describing: type(of: error))
            workspaceActivationLog.error(
                "Host preparation failed. route=\(host.routeID) epoch=\(owner.activationEpoch) stage=\(stage, privacy: .public) failure=\(failure, privacy: .public)"
            )
            await host.discardUnpublishedVisibleCandidate()
            if host.workspaceActivation == nil { await W25AppHostMainActorBridge.releaseAPISettingsLease(settingsLease) }
            throw error
        }
    }

    static func installVisibleExecution(
        _ host: AgentSessionRuntimeHost, workspaceLease: AgentHostWorkspaceResources.Lease,
        settings: GlobalSettingsStore, service: MCPService
    ) async throws {
        guard let activation = host.workspaceActivation, activation.workspaceLease === workspaceLease,
              let workspace = try? WorkspaceModel.sessionWorkspace(from: workspaceLease.snapshot.document)
        else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        let storage = AgentSessionStorageInputs(
            workspaceID: workspace.id, workspaceWithID: { $0 == workspace.id ? workspace : nil },
            displayName: { _ in AgentSessionRestoreSupport.normalizedSessionTitle(nil) }, isSuppressed: { AppLaunchConfiguration.current.suppressesAgentSessionPersistence },
            attachmentWorkspaceDirectory: { FileManager.default.temporaryDirectory }
        )
        var persistence = storage.persistenceComposition(
            scope: host.scope,
            canonicalStorage: .init(workspaceID: workspace.id, snapshot: activation.authority.canonicalWorkspaceSnapshot)
        )
        persistence.canonicalDisplayName = { workspace, tabID in
            guard let workspace = workspace as? WorkspaceModel else { return nil }
            let tab = workspace.composeTabs.first { $0.id == tabID }
                ?? workspace.stashedTabs.first { $0.tab.id == tabID }?.tab
            return tab.map { AgentSessionRestoreSupport.normalizedSessionTitle($0.name) }
        }
        host.scope.persistence.composition = persistence
        host.scope.persistence.observeRetainedVisibleDrain = { drain in
            Task { await W25AppHostMainActorBridge.observeAgentHostDrainRecovery(drain) }
        }
        let perf = AppAgentModePerfRecorder()
        host.scope.persistence.perfRecorder = perf
        let skillCatalogEntries = await W25AppHostMainActorBridge.sharedSkillCatalogEntries()
        try host.installHostRunExecution(
            sessionTitle: { [weak activation, weak host] session in
                if let activation,
                   let endpoint = host?.scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: session.tabID),
                   let title = activation.executionSessionTitle(for: endpoint)
                {
                    return title
                }
                return persistence.displayName(for: session.tabID, in: workspace)
            }, settings: settings,
            perf: perf, diagnostics: AppAgentSessionLinkCatalogEventSink(),
            skillCatalogEntries: skillCatalogEntries
        )
        host.scope.mcp.codexCoordinator = host.codexCoordinator
        host.scope.mcp.claudeCoordinator = host.claudeCoordinator
        _ = host.scope.interactions(routeID: host.routeID, approvalStore: .shared)
        try await host.registerHostCatalog(service: service)
    }

    private static func resolveModelRouterSettings(_ providerEnvironment: ProviderEnvironment?) async -> GlobalSettingsStore {
        if let configured = providerEnvironment?.modelRouterSettings {
            return configured
        }
        return await W25AppHostMainActorBridge.sharedGlobalSettingsStore()
    }

    private static func makeProviderSettings() async throws -> APISettingsViewModel {
        try await W25AppHostMainActorBridge.makeSavedSessionProviderSettings()
    }
}

extension AgentSessionRuntimeHost {
    private static let fallbackSkillCatalogEntries = AgentSkillCatalog.Entries()

    /// Shared execution composition for app-resident canonical hosts. Installation needs no
    /// session, window, or presenter; each request supplies its original host resources.
    func installHostRunExecution(
        sessionTitle: @escaping @AgentSessionActor (AgentTabSession) -> String, settings: GlobalSettingsStore,
        perf: any AgentModePerfRecording, diagnostics: any AgentSessionLinkCatalogEventSink,
        skillCatalogEntries: AgentSkillCatalog.Entries? = nil
    ) throws {
        let skillCatalog = AgentSkillCatalog(sharing: skillCatalogEntries ?? Self.fallbackSkillCatalogEntries)
        let links = try installCanonicalLinkExecution(skillCatalog: skillCatalog, perfRecorder: perf, diagnostics: diagnostics)
        scope.mcp.installRunRoute(id: routeID, bindings: route.runRouteBindings)
        let enable: AgentRunExecutionContracts.MCPServerEnabler = { [route] in await route.ensureHostProviderTransport() }
        installCodexRuntime(codexCoordinator, routeID: routeID, approvalStore: .shared, links: links, mcpServerEnabler: enable)
        let input = makeCanonicalInputEnvironment()
        claudeCoordinator.installHostCapabilities(
            makeClaudeCapabilities(links: links, inputEnvironmentForSession: input, sessionTitle: sessionTitle),
            providerBindingService: providerBindingService
        )
        let tools = route.toolExecutionRuntime
        let publication = scope.mcp
        let dependencies = AgentModeRunService.Dependencies(
            windowID: routeID, connectionPolicyInstaller: Self.defaultConnectionPolicyInstaller,
            expectedPIDPolicyArmer: { _ in false }, mcpServerEnabler: enable,
            codexCoordinator: codexCoordinator, claudeCoordinator: claudeCoordinator, shouldManageCodexTooling: true,
            providerRuntimePermissionResolver: { [providerBindingService] in providerBindingService.runtimePermission(for: $0, profile: $1) },
            bindPendingOracleReviewContext: { publication.mcpBindPendingAgentRunOracleReviewContext(tabID: $0, runID: $1) },
            cancelMCPToolsForRun: { _ = tools.cancelActiveToolsForRun(runID: $0, reason: $1) },
            awaitNoActiveMCPTools: { try await tools.awaitNoActiveToolExecutions(runID: $0) },
            activeAgentRunWaitQuery: { tools.hasActiveChildAgentRunWaits(runID: $0) },
            childAgentRunWaitDrainTimeoutSeconds: Self.childAgentRunWaitDrainTimeoutSeconds
        )
        scope.installExecution(makeExecution(
            dependencies: dependencies, inputEnvironmentForSession: input,
            sessionTitle: sessionTitle, prepareLaunch: { nil }, perfRecorder: perf
        ))
    }
}
