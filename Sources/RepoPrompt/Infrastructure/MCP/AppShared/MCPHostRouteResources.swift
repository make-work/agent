import Foundation
import Logging
import MCP
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptWorkspaceContext

@AgentSessionActor
protocol MCPDiscoveryRegistration: AnyObject {
    var policyID: UUID? { get }
    var toolSupport: MCPRouteToolSupport { get async }
    func accepts(_ connection: MCPHostRouteResources.FileReadConnection) -> Bool
    func blocksSettlement(of owner: ObjectIdentifier) -> Bool
    func validatedLookup() async throws -> WorkspaceLookupContext
    func execute(name: String, args: [String: Value], invocation: ToolInvocationContext) async throws -> Value
    func didCommit(connectionID: UUID, receipt: MCPRunRoutingCleanupReceipt) async
    func detach(connectionID: UUID, close: MCPConnectionCloseContext, delivery: MCPResponseDeliverySnapshot?) async -> Bool
}

/// Concrete route resources, independent of a server/presentation VM. DomainRoutingCoordinator
/// and the domain tool registry remain the authorities; this owner retains their exact receipts.
/// Closing admission never cancels tools or claims that a run has drained.
@AgentSessionActor
final class MCPHostRouteResources {
    enum RegistrationFailure: Error { case closing, wrongRoute, differentCatalog }

    struct ConnectionKey: Hashable {
        let owner: ObjectIdentifier
        let connectionID: UUID
    }

    nonisolated func connectionKey(_ connectionID: UUID) -> ConnectionKey {
        .init(owner: ObjectIdentifier(self), connectionID: connectionID)
    }

    struct ProviderContext {
        let snapshot: MCPTabContextSnapshot
        let isCurrent: @AgentSessionActor @Sendable () -> Bool
        let validateCarrier: @AgentSessionActor @Sendable () async -> Bool
    }

    typealias ProviderContextResolver = @AgentSessionActor @Sendable () async -> ProviderContext?
    typealias ProviderContextSource = @AgentSessionActor @Sendable (_ runID: UUID, _ tabID: UUID?) -> ProviderContextResolver?

    enum ProviderContextAdmission {
        case compatibility
        case refused
        case canonical(ProviderContextResolver)
    }

    struct PolicyContextInstallation {
        let token: MCPRunRouteBindings.PendingPolicyToken
        let workspaceID: UUID?
        let tabID: UUID?
    }

    /// The catalog's actual context owner supplies these operations. No window lookup is part of
    /// registration or teardown; the original route and token are passed to every operation.
    /// Closures stay `@MainActor` at W4 because they bridge `MCPServerViewModel` UI routing.
    struct RunRouting {
        let install: @MainActor (MCPHostRouteResources, MCPRunRoutingCleanupReceipt, UUID, String?, UUID?) -> PolicyContextInstallation?
        let rollback: @MainActor (MCPHostRouteResources, MCPRunRouteBindings.PendingPolicyToken, String?, UUID?) -> MCPRunRouteBindings.PendingPolicyRollbackResult?
        let removeContext: @MainActor (MCPHostRouteResources, MCPRunRoutingCleanupReceipt, UUID) -> Void
    }

    private struct RetainedConnection {
        let registration: DomainConnectionRegistration
        let policyID: UUID?
    }

    private struct InstalledCatalog {
        let registration: MCPAppToolCatalogRegistration
        let routeToolSupport: MCPRouteToolSupport
        let ownsHostInteractions: Bool
        let hostTransport: MCPService?
    }

    typealias ModelEndpointResolver = @AgentSessionActor (UUID) -> ModelEndpoint?
    #if DEBUG
        typealias TestCleanupReceiptHook = @AgentSessionActor (MCPRunRoutingCleanupReceipt) async -> Void
        typealias TestDeferredCleanupJoinHook = @AgentSessionActor () -> Void
        typealias TestProcessConnectionTransferHook = @AgentSessionActor @Sendable (MCPRunRoutingCleanupReceipt) async -> Void
        typealias TestBootstrapProcessHook = @AgentSessionActor @Sendable (MCPBootstrapLeaseSpec) async -> MCPRunRoutingProcessRegistration?
        typealias TestExpectedPIDPolicyHook = @AgentSessionActor @Sendable (MCPBootstrapLeaseSpec, MCPRunRoutingCleanupReceipt) async -> Bool
    #endif

    /// Route-owned tables guarded by one lock so `ServerNetworkManager`, tool dispatch, and
    /// publication tasks can read and update route state without touching the main actor.
    private struct RouteState {
        var isClosing = false
        var descriptor: DomainWindowDescriptor?
        var catalogHandle: MCPDomainToolRegistrationHandle?
        var connections: [UUID: RetainedConnection] = [:]
        var contextBuilderRuns: [UUID: any MCPDiscoveryRegistration] = [:]
        var ownerLifetime: MCPRunRouteBindings.OwnerLifetime?
        var registrationTask: Task<DomainWindowDescriptor?, Never>?
        var closeTask: Task<Void, Never>?
        var catalogTransitionTail: Task<Void, Never>?
        var installedCatalog: InstalledCatalog?
        var runRouting: RunRouting?
        var providerContextSource: ProviderContextSource?
        var modelEndpointForTab: ModelEndpointResolver?
        var contextCleanupOwner: AnyObject?
        var historyProvider: MCPHistoryToolProvider?
        var presentationRevision: UInt64 = 0
        var routingPublicationTail: Task<Void, Never>?
        #if DEBUG
            var test_beforeDeferredTransportPublication: TestCleanupReceiptHook?
            var test_beforeConsumeRoutingCleanup: TestCleanupReceiptHook?
            var test_onDeferredCleanupJoin: TestDeferredCleanupJoinHook?
            var test_afterProcessConnectionTransfer: TestProcessConnectionTransferHook?
            var test_existingProcessForBootstrap: TestBootstrapProcessHook?
            var test_afterExpectedPIDPolicyArmed: TestExpectedPIDPolicyHook?
            var test_windowRunContextBuilderHandler: (@Sendable ([String: Value], ToolInvocationContext) async throws -> Value)?
        #endif
    }

    #if DEBUG
        nonisolated var test_windowRunContextBuilderHandler: (@Sendable ([String: Value], ToolInvocationContext) async throws -> Value)? {
            get { routeState.withLockUnchecked { $0.test_windowRunContextBuilderHandler } }
            set { routeState.withLockUnchecked { $0.test_windowRunContextBuilderHandler = newValue } }
        }
    #endif

    nonisolated let identity: MCPHostRouteIdentity
    nonisolated let coordinator: DomainRoutingCoordinator?
    private nonisolated let domainRuntime: MCPDomainRuntime
    private nonisolated let logger = Logger(label: "com.repoprompt.mcp.host-route")
    nonisolated let runRouteBindings: MCPRunRouteBindings
    nonisolated let toolExecutionRuntime: MCPToolExecutionRuntime
    private nonisolated let routeState: OSAllocatedUnfairLock<RouteState>

    nonisolated var contextBuilderRuns: [UUID: any MCPDiscoveryRegistration] {
        get { routeState.withLockUnchecked { $0.contextBuilderRuns } }
        set { routeState.withLockUnchecked { $0.contextBuilderRuns = newValue } }
    }

    private(set) nonisolated var isClosing: Bool {
        get { routeState.withLockUnchecked { $0.isClosing } }
        set {
            if newValue {
                runRouteBindings.withdrawStartupCatalog()
            }
            routeState.withLockUnchecked { $0.isClosing = newValue }
        }
    }

    nonisolated var descriptor: DomainWindowDescriptor? {
        get { routeState.withLockUnchecked { $0.descriptor } }
        set {
            let shouldWithdraw = routeState.withLockUnchecked { state -> Bool in
                let withdraw = newValue?.generation != state.descriptor?.generation || newValue?.isClosing == true
                state.descriptor = newValue
                return withdraw
            }
            if shouldWithdraw {
                runRouteBindings.withdrawStartupCatalog()
            }
        }
    }

    struct ModelEndpoint {
        let endpoint: DomainAgentSessionLinkEndpointIdentity
        let writer: AgentSessionRuntimeStore.WriterIdentity
    }

    private(set) var modelEndpointForTab: ModelEndpointResolver? {
        get { routeState.withLockUnchecked { $0.modelEndpointForTab } }
        set { routeState.withLockUnchecked { $0.modelEndpointForTab = newValue } }
    }

    func installModelEndpointResolver(_ resolve: @escaping ModelEndpointResolver) {
        precondition(identity.kind == .independent && modelEndpointForTab == nil && !isClosing)
        precondition(!runRouteBindings.hasRetainedCleanupOwnership)
        modelEndpointForTab = resolve
    }

    private nonisolated var connections: [UUID: RetainedConnection] {
        routeState.withLockUnchecked { $0.connections }
    }

    @discardableResult
    private nonisolated func replaceConnection(_ connectionID: UUID, with retained: RetainedConnection?) -> RetainedConnection? {
        let previous = routeState.withLockUnchecked { state -> RetainedConnection? in
            if let retained {
                state.connections.updateValue(retained, forKey: connectionID)
            } else {
                state.connections.removeValue(forKey: connectionID)
            }
        }
        if let sample = runRouteBindings.startupCatalogs.withLock({ $0[connectionID] }),
           retained?.policyID != sample.policyID
        {
            runRouteBindings.withdraw(sample)
        }
        return previous
    }

    private(set) nonisolated var catalogHandle: MCPDomainToolRegistrationHandle? {
        get { routeState.withLockUnchecked { $0.catalogHandle } }
        set {
            runRouteBindings.withdrawStartupCatalog()
            routeState.withLockUnchecked { $0.catalogHandle = newValue }
        }
    }

    nonisolated var usesHostCapabilities: Bool {
        routeState.withLockUnchecked { $0.installedCatalog?.ownsHostInteractions == true }
    }

    private(set) var providerContextSource: ProviderContextSource? {
        get { routeState.withLockUnchecked { $0.providerContextSource } }
        set { routeState.withLockUnchecked { $0.providerContextSource = newValue } }
    }

    private nonisolated var hasProviderContextSource: Bool {
        routeState.withLockUnchecked { $0.providerContextSource != nil }
    }

    nonisolated var readSideEffectCoordinator: DomainReadSideEffectCoordinator {
        domainRuntime.readSideEffectCoordinator
    }

    nonisolated func fileReadContextIsCurrent(_ original: MCPTabContextSnapshot, connectionID: UUID) -> Bool {
        guard !isClosing, let current = runRouteBindings.tabContextByConnectionID[connectionID] else { return false }
        return current.windowID == original.windowID && current.workspaceID == original.workspaceID
            && current.tabID == original.tabID && current.runID == original.runID
            && current.savedCarrierSessionID == original.savedCarrierSessionID
            && current.runAttemptIDAtBinding == original.runAttemptIDAtBinding
            && current.modelWriterAtBinding == original.modelWriterAtBinding
            && current.bindingGeneration == original.bindingGeneration
            && current.routeOwnerIdentity == original.routeOwnerIdentity
            && current.fileToolAuthoritySourceIdentity == original.fileToolAuthoritySourceIdentity
    }

    struct FileReadConnection {
        let context: DomainContextIdentity
        let connectionID: UUID
        /// See `bindingID(for:)`.
        fileprivate let bindingID: UUID
        /// Nil for a call that brought its own tab.
        fileprivate let registration: DomainConnectionRegistration?
        let policyID: UUID?
        let tab: MCPTabContextSnapshot

        var savedCarrierSessionID: UUID? {
            tab.savedCarrierSessionID
        }

        var runID: UUID? {
            tab.runID
        }

        var runAttemptIDAtBinding: UUID? {
            tab.runAttemptIDAtBinding
        }

        /// Whether the app itself is bound to the tab, rather than this one call.
        var isRegistered: Bool {
            registration != nil
        }

        var writerAtBinding: AgentSessionRuntimeStore.WriterIdentity? {
            if case let .captured(identity) = tab.modelWriterAtBinding {
                return identity
            }
            return nil
        }

        var lookupSource: AgentWorkspaceLookupContextSource {
            .init(activeAgentSessionID: tab.activeAgentSessionID, worktreeBindingState: tab.worktreeBindingState)
        }
    }

    /// Where the tab of a call is kept: under its connection or, when the app is bound to no tab,
    /// under the call itself until it ends.
    nonisolated func bindingID(for metadata: MCPRequestMetadata) -> UUID? {
        guard let call = metadata.invocationID, let tab = runRouteBindings.tabContextByConnectionID[call],
              !tab.explicitlyBound, tab.runID == nil else { return metadata.connectionID }
        return call
    }

    /// Capture the current connection before selection or domain reads can suspend, and use its
    /// bound tab for the entire invocation. The route's active presentation is irrelevant here.
    nonisolated func fileReadConnection(metadata: MCPRequestMetadata, workspaceID expectedWorkspaceID: UUID? = nil) throws -> FileReadConnection {
        guard !isClosing, let connectionID = metadata.connectionID, let bindingID = bindingID(for: metadata),
              let routed = runRouteBindings.tabContextByConnectionID[bindingID],
              metadata.windowID == identity.routeID,
              routed.windowID == identity.routeID, routed.routeOwnerIdentity == ObjectIdentifier(self),
              let workspaceID = routed.workspaceID, expectedWorkspaceID.map({ $0 == workspaceID }) ?? true,
              runRouteBindings.connectionIDToRunID[connectionID].map({ $0 == routed.runID }) ?? true,
              metadata.tabContextHint.map({ $0.tabID == routed.tabID && ($0.workspaceID == nil || $0.workspaceID == workspaceID) }) ?? true
        else { throw MCPFileToolAuthorityFailure.unavailable }
        let retained = bindingID == connectionID ? connections[connectionID] : nil
        guard retained != nil || bindingID != connectionID else { throw MCPFileToolAuthorityFailure.unavailable }
        return FileReadConnection(
            context: .init(workspaceID: workspaceID, contextID: routed.tabID), connectionID: connectionID, bindingID: bindingID,
            registration: retained?.registration, policyID: retained?.policyID, tab: routed
        )
    }

    func discoveryRun(_ metadata: MCPRequestMetadata) -> (any MCPDiscoveryRegistration)? {
        guard !contextBuilderRuns.isEmpty, let connection = try? fileReadConnection(metadata: metadata) else { return nil }
        return discoveryRun(connection)
    }

    func discoveryRun(_ connection: FileReadConnection) -> (any MCPDiscoveryRegistration)? {
        guard let id = connection.runID, let registration = contextBuilderRuns[id],
              let policyID = registration.policyID, policyID == connection.policyID,
              fileReadConnectionIsCurrent(connection), registration.accepts(connection) else { return nil }
        return registration
    }

    nonisolated func fileReadConnectionIsCurrent(_ connection: FileReadConnection) -> Bool {
        if let registration = connection.registration {
            guard let retained = connections[connection.connectionID], retained.registration == registration,
                  retained.policyID == connection.policyID else { return false }
        }
        return fileReadContextIsCurrent(connection.tab, connectionID: connection.bindingID)
            && (runRouteBindings.connectionIDToRunID[connection.connectionID].map { $0 == connection.tab.runID } ?? true)
    }

    /// The chat of a bound tab, or its checkout, changed. The client's next calls work there, and
    /// the calls it had running end.
    nonisolated func rebind(_ connection: FileReadConnection, to source: AgentWorkspaceLookupContextSource) {
        runRouteBindings.withStableMappings {
            guard fileReadConnectionIsCurrent(connection) else { return }
            var tab = connection.tab
            tab.activeAgentSessionID = source.activeAgentSessionID
            tab.worktreeBindingState = source.worktreeBindingState
            tab.bindingGeneration = runRouteBindings.takeBindingGeneration()
            runRouteBindings.tabContextByConnectionID[connection.bindingID] = tab
        }
    }

    /// Refreshes the bound tab snapshot's selection immediately after a verified commit on the
    /// same binding generation, without altering the binding generation itself.
    nonisolated func updateBoundSelection(
        _ selection: StoredSelection,
        revision: UInt64? = nil,
        for connection: FileReadConnection
    ) {
        runRouteBindings.withStableMappings {
            guard fileReadConnectionIsCurrent(connection),
                  var tab = runRouteBindings.tabContextByConnectionID[connection.bindingID]
            else { return }
            tab.selection = selection
            if let revision {
                tab.selectionRevision = revision
            }
            runRouteBindings.tabContextByConnectionID[connection.bindingID] = tab
        }
    }

    nonisolated func fileReadHandle(for connection: FileReadConnection) async throws -> DomainReadContextHandle {
        guard let coordinator else { throw MCPFileToolAuthorityFailure.unavailable }
        guard fileReadConnectionIsCurrent(connection) else { throw MCPFileToolAuthorityFailure.superseded }
        guard let registration = connection.registration else {
            let runtime = domainRuntime.identity
            guard let workspace = await domainRuntime.workspaceStore.workspaceSnapshot(connection.context.workspaceID),
                  let tab = workspace.contexts.first(where: { $0.metadata.identity == connection.context }), tab.health != .removed,
                  fileReadConnectionIsCurrent(connection) else { throw MCPFileToolAuthorityFailure.superseded }
            return DomainReadContextHandle(
                runtimeID: runtime.runtimeID, runtimeGeneration: runtime.lifecycleGeneration,
                connectionID: connection.bindingID, connectionGeneration: 1, context: connection.context,
                workspaceRevision: workspace.revisions.workingRevision, contextRevision: tab.revisions.workingRevision,
                routingRevision: 0, bindingKind: .appPresentation
            )
        }
        let handle = try await coordinator.resolveReadContext(connection: registration)
        guard fileReadConnectionIsCurrent(connection), handle.context == connection.context,
              MCPServerViewModel.domainReadBindingSatisfiesRequestedRun(requestedRunID: connection.tab.runID, resolvedBindingKind: handle.bindingKind)
        else { throw MCPFileToolAuthorityFailure.superseded }
        if let sessionID = connection.savedCarrierSessionID, let runID = connection.runID {
            guard handle.bindingKind == .savedRunScoped(runID: runID, sessionID: sessionID) else {
                throw MCPFileToolAuthorityFailure.superseded
            }
        }
        return handle
    }

    nonisolated var hasCurrentModelCatalogRoute: Bool {
        !isClosing && catalogHandle != nil && AppDomainRuntimeComposition.shared.hasRecordedRouteResources(self, in: domainRuntime)
    }

    /// Reads and changes the saved workspaces in this route's name.
    nonisolated var workspaceAuthority: DomainWorkspaceAuthorityClient {
        .init(
            store: domainRuntime.workspaceStore, windowID: identity.routeID,
            metadataPathPolicy: domainRuntime.configuration.metadataPathPolicy
        )
    }

    nonisolated var historyWorkspaceLocations: HistoryWorkspaceLocationResolver {
        .init(workspaceStore: { [domainRuntime] in domainRuntime.workspaceStore })
    }

    /// Built on the first `history` call, then kept because its scanner caches.
    nonisolated var historyProvider: MCPHistoryToolProvider {
        routeState.withLockUnchecked { state in
            if let existing = state.historyProvider {
                return existing
            }
            let created = MCPHistoryToolProvider(workspaceLocations: historyWorkspaceLocations)
            state.historyProvider = created
            return created
        }
    }

    /// Only an entered context/mapping producer retains its original physical cleanup adapter.
    /// Catalog construction alone must not keep a presentation VM alive.
    nonisolated func retainContextCleanupOwner(_ owner: AnyObject) -> Bool {
        routeState.withLockUnchecked { state in
            guard state.contextCleanupOwner == nil || state.contextCleanupOwner === owner else { return false }
            state.contextCleanupOwner = owner
            return true
        }
    }

    nonisolated let isLeaseManaged: Bool

    convenience nonisolated init(
        identity: MCPHostRouteIdentity,
        coordinator: DomainRoutingCoordinator?,
        runtime: MCPDomainRuntime = AppDomainRuntimeComposition.shared.runtime
    ) {
        self.init(identity: identity, coordinator: coordinator, runtime: runtime, isLeaseManaged: false)
    }

    private nonisolated init(
        identity: MCPHostRouteIdentity, coordinator: DomainRoutingCoordinator?,
        runtime: MCPDomainRuntime, isLeaseManaged: Bool
    ) {
        self.isLeaseManaged = isLeaseManaged
        self.identity = identity
        self.coordinator = coordinator
        precondition(coordinator == nil || coordinator === runtime.routingCoordinator, "A route must use one domain runtime")
        domainRuntime = runtime
        let lifetime = MCPRunRouteBindings.OwnerLifetime()
        var initialState = RouteState()
        initialState.ownerLifetime = lifetime
        routeState = OSAllocatedUnfairLock(uncheckedState: initialState)
        runRouteBindings = MCPRunRouteBindings(ownerLifetime: lifetime)
        let scheduleChange: (@Sendable (@escaping @Sendable () -> Void) -> Void)? = if !isLeaseManaged {
            { notify in
                if Thread.isMainThread {
                    notify()
                } else {
                    Task { @MainActor in notify() }
                }
            }
        } else {
            nil
        }
        toolExecutionRuntime = MCPToolExecutionRuntime(scheduleChange: scheduleChange)
    }

    /// The domain protocol still calls its route slots "windows". This allocates only a routing
    /// descriptor, never a WindowState, UI registration, workspace projection or window selector.
    nonisolated func scheduleRegistration(workspaceID: UUID?, contextID: UUID?, revision: UInt64) {
        guard let coordinator else { return }
        let routeID = identity.routeID
        routeState.withLockUnchecked { state in
            guard !state.isClosing, state.descriptor == nil, state.registrationTask == nil else { return }
            state.registrationTask = Task {
                let outcome = await coordinator.openWindow(
                    windowID: routeID, activeWorkspaceID: workspaceID, activeContextID: contextID,
                    presentationRevision: revision, operationID: UUID()
                )
                return outcome.snapshot.windows.first { $0.windowID == routeID }
            }
        }
    }

    nonisolated func ensureRegistered(workspaceID: UUID?, contextID: UUID?, revision: UInt64) async -> DomainWindowDescriptor? {
        if let existing = routeState.withLockUnchecked({ state -> DomainWindowDescriptor?? in
            if state.isClosing {
                return .some(nil)
            }
            if let descriptor = state.descriptor {
                return .some(descriptor)
            }
            return nil
        }) {
            return existing
        }
        scheduleRegistration(workspaceID: workspaceID, contextID: contextID, revision: revision)
        guard let task = routeState.withLockUnchecked({ $0.registrationTask }) else { return nil }
        let registered = await task.value
        // Close joins this very task and retracts its receipt. A late waiter cannot resurrect it.
        let outcome = routeState.withLockUnchecked { state -> (recorded: Bool, shouldWithdraw: Bool) in
            guard !state.isClosing else { return (false, false) }
            if state.registrationTask == task {
                state.registrationTask = nil
            }
            let shouldWithdraw = registered?.generation != state.descriptor?.generation || registered?.isClosing == true
            state.descriptor = registered
            return (true, shouldWithdraw)
        }
        guard outcome.recorded else { return nil }
        if outcome.shouldWithdraw {
            runRouteBindings.withdrawStartupCatalog()
        }
        AppDomainRuntimeComposition.shared.recordRouteResources(self, in: domainRuntime)
        return registered
    }

    /// Publish against this route's descriptor, never a successor presentation's route.
    /// The tail serializes binding and release effects and is joined by route teardown.
    func publishBinding(connectionID: UUID, context: MCPTabContextSnapshot, cleanupReceipt: MCPRunRoutingCleanupReceipt? = nil) {
        let ownership = cleanupReceipt?.mappingOwnership ?? runRouteBindings.cleanupOwnership(for: connectionID)
        guard !isClosing, ownership?.isConsumed != true else { return }
        if let cleanupReceipt {
            recordModelWriterForBinding(cleanupReceipt, connectionID: connectionID, published: context)
        }
        enqueueBindingPublication(connectionID: connectionID, context: context, ownership: ownership)
    }

    /// Off-main publication path for `@MainActor` window-side tab context bindings.
    /// Window routes never install an independent-host `modelEndpointForTab` resolver; when a
    /// cleanup receipt is present without one, mark `modelWriterAtBinding = .unavailable`
    /// synchronously under `runRouteBindings` and enqueue domain publication without crossing actors.
    nonisolated func publishWindowBinding(
        connectionID: UUID,
        context: MCPTabContextSnapshot,
        cleanupReceipt: MCPRunRoutingCleanupReceipt? = nil
    ) {
        let ownership = cleanupReceipt?.mappingOwnership ?? runRouteBindings.cleanupOwnership(for: connectionID)
        guard !isClosing, ownership?.isConsumed != true else { return }
        if let cleanupReceipt {
            let hasResolver = routeState.withLockUnchecked { $0.modelEndpointForTab != nil }
            if hasResolver {
                Task { await self.recordModelWriterForBinding(cleanupReceipt, connectionID: connectionID, published: context) }
            } else if cleanupReceipt.routeOwner === self, !cleanupReceipt.isConsumed, cleanupReceipt.routeID == identity.routeID {
                runRouteBindings.withStableMappings {
                    guard runRouteBindings.cleanupOwnership(for: connectionID)?.policyID == cleanupReceipt.policyID,
                          var current = runRouteBindings.tabContextByConnectionID[connectionID],
                          current.runID == cleanupReceipt.runID, case .unrecorded = current.modelWriterAtBinding,
                          current.routeOwnerIdentity == ObjectIdentifier(self), current.windowID == identity.routeID,
                          current.tabID == context.tabID, current.workspaceID == context.workspaceID,
                          current.bindingGeneration == context.bindingGeneration
                    else { return }
                    current.modelWriterAtBinding = .unavailable
                    runRouteBindings.tabContextByConnectionID[connectionID] = current
                }
            }
        }
        enqueueBindingPublication(connectionID: connectionID, context: context, ownership: ownership)
    }

    /// Async session-actor bridge helpers for nonisolated / `ServerNetworkManager` callers.
    func validatedDiscoveryLookup(for connection: FileReadConnection) async throws -> WorkspaceLookupContext? {
        guard let discovery = discoveryRun(connection) else { return nil }
        return try await discovery.validatedLookup()
    }

    func captureDeferredTransportBinding(
        registration: MCPRunRoutingCleanupReceipt,
        connectionID: UUID,
        expectedEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) async -> ServerNetworkManager.DeferredTransport.Binding? {
        guard registeredModelObserverEndpoint(
            registration: registration,
            connectionID: connectionID,
            workspaceID: expectedEndpoint.workspaceID,
            tabID: expectedEndpoint.tabID
        ) == expectedEndpoint else { return nil }
        return ServerNetworkManager.DeferredTransport.Binding(runRouteBindings.tabContextByConnectionID[connectionID])
    }

    func didCommitDiscoveryRun(
        runID: UUID,
        connectionID: UUID,
        receipt: MCPRunRoutingCleanupReceipt
    ) async {
        await contextBuilderRuns[runID]?.didCommit(connectionID: connectionID, receipt: receipt)
    }

    func detachDiscoveryRun(
        runID: UUID,
        connectionID: UUID,
        close: MCPConnectionCloseContext,
        delivery: MCPResponseDeliverySnapshot?
    ) async -> Bool? {
        await contextBuilderRuns[runID]?.detach(connectionID: connectionID, close: close, delivery: delivery)
    }

    func canonicalHostWorkflowIsParented(
        connectionID: UUID,
        runID: UUID,
        policyID: UUID
    ) async -> Bool? {
        let metadata = MCPRequestMetadata(connectionID: connectionID, clientName: nil, windowID: identity.routeID)
        guard runRouteBindings.cleanupOwnership(for: connectionID)?.policyID == policyID,
              runRouteBindings.hasCurrentMapping(runID: runID, connectionID: connectionID),
              let origin = canonicalHostInvocation(metadata)
        else { return nil }
        return origin.command.writer.session.workflowSessionPolicy.isParented
    }

    /// Off-main publication path for binding updates whose writer record is already captured or absent.
    nonisolated func enqueueBindingPublication(
        connectionID: UUID, context: MCPTabContextSnapshot, ownership: MCPRunRoutingCleanupReceipt.MappingOwnership? = nil
    ) {
        let ownership = ownership ?? runRouteBindings.cleanupOwnership(for: connectionID)
        guard !isClosing, ownership?.isConsumed != true, let coordinator else { return }
        let revision = routeState.withLockUnchecked { state -> UInt64 in
            if state.presentationRevision < .max {
                state.presentationRevision += 1
            }
            return state.presentationRevision
        }
        let binding: DomainBinding = if let workspaceID = context.workspaceID {
            if let runID = context.runID, let sessionID = context.savedCarrierSessionID {
                .savedRunScoped(runID: runID, context: .init(workspaceID: workspaceID, contextID: context.tabID), sessionID: sessionID)
            } else if let runID = context.runID {
                identity.kind == .independent && isLeaseManaged
                    ? .canonicalRunScoped(runID: runID, context: .init(workspaceID: workspaceID, contextID: context.tabID))
                    : .runScoped(runID: runID, context: .init(workspaceID: workspaceID, contextID: context.tabID))
            } else {
                .context(DomainContextIdentity(workspaceID: workspaceID, contextID: context.tabID), explicit: context.explicitlyBound)
            }
        } else {
            .appPresentationWindow(context.windowID)
        }
        routeState.withLockUnchecked { state in
            let predecessor = state.routingPublicationTail
            state.routingPublicationTail = Task { [weak self] in
                await predecessor?.value
                guard let self, !isClosing, ownership?.isConsumed != true else { return }
                guard let descriptor = await ensureRegistered(
                    workspaceID: context.workspaceID, contextID: context.tabID, revision: revision
                ), !isClosing else { return }
                let updatedDescriptor = DomainWindowDescriptor(
                    windowID: descriptor.windowID, generation: descriptor.generation,
                    activeWorkspaceID: context.workspaceID, activeContextID: context.tabID,
                    isClosing: false, presentationRevision: revision
                )
                let updated = await coordinator.registerWindow(updatedDescriptor, operationID: UUID())
                guard !isClosing, updated.disposition != .staleGeneration else { return }
                self.descriptor = updated.snapshot.windows.first { $0.windowID == self.identity.routeID }
                guard ownership?.isConsumed != true else { return }
                // A new owned policy gets a new domain connection generation, even when the numeric
                // connection/run IDs are reused. Old route cleanup then cannot retract its successor.
                var registration: DomainConnectionRegistration?
                if let ownership {
                    if connections[connectionID]?.policyID == ownership.policyID {
                        registration = connections[connectionID]?.registration
                    }
                } else {
                    registration = updated.snapshot.connections.first {
                        $0.registration.connectionID == connectionID
                    }?.registration
                }
                if registration == nil {
                    let registered = await coordinator.registerConnection(connectionID: connectionID, operationID: UUID())
                    registration = registered.snapshot.connections.first {
                        $0.registration.connectionID == connectionID
                    }?.registration
                }
                guard let registration else { return }
                replaceConnection(connectionID, with: RetainedConnection(registration: registration, policyID: ownership?.policyID))
                guard !isClosing, ownership?.isConsumed != true else { return }
                switch binding {
                case let .context(context, _), let .runScoped(_, context):
                    _ = await ensureWindowReadWorkspaceRegistered(
                        workspaceID: context.workspaceID,
                        tabID: context.contextID
                    )
                    guard !isClosing, ownership?.isConsumed != true else { return }
                case .canonicalRunScoped, .savedRunScoped, .appPresentationWindow, .unbound:
                    break
                }
                let bound = await coordinator.bind(connection: registration, binding: binding, operationID: UUID())
                if bound.disposition != .applied, bound.disposition != .unchanged {
                    logger.warning("Domain routing bind rejected: \(bound.diagnostic ?? String(describing: bound.disposition))")
                }
            }
        }
    }

    /// Registers an open window's in-memory or ephemeral workspace into the domain store's
    /// routing-only read overlay when no canonical persisted record exists for it.
    nonisolated func ensureWindowReadWorkspaceRegistered(
        workspaceID: UUID,
        tabID: UUID? = nil
    ) async -> DomainWorkspaceSnapshot? {
        if let canonical = await domainRuntime.workspaceStore.readyCanonicalWorkspaceSnapshot(workspaceID) {
            return canonical
        }
        let inventory = MCPRoutingInventory.shared.snapshot
        let candidate: WorkspaceModel? = {
            if let own = inventory.window(withID: identity.routeID),
               !own.isClosing,
               let match = own.workspaces.first(where: { workspace in
                   workspace.id == workspaceID
                       && (tabID == nil || workspace.composeTabs.contains { $0.id == tabID })
               })
            {
                return match
            }
            for window in inventory.windows where !window.isClosing {
                if let match = window.workspaces.first(where: { workspace in
                    workspace.id == workspaceID
                        && (tabID == nil || workspace.composeTabs.contains { $0.id == tabID })
                }) {
                    return match
                }
            }
            return nil
        }()
        if let workspace = candidate {
            let fileURL = WorkspaceManagerViewModel.documentURL(
                for: workspace,
                baseRoot: workspaceStorageDirectory
            )
            if let document = try? DomainWorkspaceAuthorityClient.document(for: workspace, fileURL: fileURL) {
                return await domainRuntime.workspaceStore.registerReadDocument(document)
            }
        }
        return await domainRuntime.workspaceStore.workspaceSnapshot(workspaceID)
    }

    private nonisolated var routingPublicationTail: Task<Void, Never>? {
        get { routeState.withLockUnchecked { $0.routingPublicationTail } }
        set { routeState.withLockUnchecked { $0.routingPublicationTail = newValue } }
    }

    /// Removes an outside-app (non-run-scoped) tab binding on this route and publishes its release.
    @discardableResult
    nonisolated func clearNonRunScopedBinding(forConnection connectionID: UUID) -> Bool {
        let removed: Bool = runRouteBindings.withStableMappings {
            guard runRouteBindings.connectionIDToRunID[connectionID] == nil,
                  let bound = runRouteBindings.tabContextByConnectionID[connectionID],
                  bound.runID == nil
            else { return false }
            runRouteBindings.tabContextByConnectionID.removeValue(forKey: connectionID)
            runRouteBindings.presentationWindowByConnection.removeValue(forKey: connectionID)
            return true
        }
        if removed {
            publishRelease(connectionID: connectionID)
        }
        return removed
    }

    /// Drops bound connections and queued pending contexts targeting a closed tab.
    nonisolated func purgeClosedTabBindings(tabID: UUID) {
        let released: [UUID] = runRouteBindings.withStableMappings {
            let boundConnections = runRouteBindings.tabContextByConnectionID.snapshot.compactMap { connectionID, context in
                context.tabID == tabID ? connectionID : nil
            }
            for connectionID in boundConnections {
                guard let context = runRouteBindings.tabContextByConnectionID.removeValue(forKey: connectionID) else { continue }
                runRouteBindings.presentationWindowByConnection.removeValue(forKey: connectionID)
                if let runID = context.runID {
                    if runRouteBindings.connectionIDByRunID[runID] == connectionID {
                        runRouteBindings.connectionIDByRunID.removeValue(forKey: runID)
                    }
                    if runRouteBindings.connectionIDToRunID[connectionID] == runID {
                        runRouteBindings.connectionIDToRunID.removeValue(forKey: connectionID)
                    }
                } else {
                    runRouteBindings.connectionIDToRunID.removeValue(forKey: connectionID)
                }
            }
            _ = runRouteBindings.pendingRunScopedTabContexts.purge(tabID: tabID)
            for (clientName, var byWindow) in runRouteBindings.lastContextByClientAndWindow {
                byWindow = byWindow.filter { $0.value.tabID != tabID }
                runRouteBindings.lastContextByClientAndWindow[clientName] = byWindow.isEmpty ? nil : byWindow
            }
            return boundConnections
        }
        for connectionID in released {
            publishRelease(connectionID: connectionID)
        }
    }

    nonisolated func publishRelease(connectionID: UUID) {
        let ownership = runRouteBindings.cleanupOwnership(for: connectionID)
        routeState.withLockUnchecked { state in
            let predecessor = state.routingPublicationTail
            state.routingPublicationTail = Task {
                await predecessor?.value
                if let ownership {
                    guard let retained = self.connections[connectionID], retained.policyID == ownership.policyID else { return }
                    self.replaceConnection(connectionID, with: nil)
                    await self.releaseConnection(retained.registration)
                } else {
                    await self.releaseDisconnectedConnection(connectionID)
                }
            }
        }
    }

    #if DEBUG
        /// Suspend the actual transfer after tentative publication to exercise actor reentrancy.
        var test_beforeDeferredTransportPublication: TestCleanupReceiptHook? {
            get { routeState.withLockUnchecked { $0.test_beforeDeferredTransportPublication } }
            set { routeState.withLockUnchecked { $0.test_beforeDeferredTransportPublication = newValue } }
        }

        var test_beforeConsumeRoutingCleanup: TestCleanupReceiptHook? {
            get { routeState.withLockUnchecked { $0.test_beforeConsumeRoutingCleanup } }
            set { routeState.withLockUnchecked { $0.test_beforeConsumeRoutingCleanup = newValue } }
        }

        var test_onDeferredCleanupJoin: TestDeferredCleanupJoinHook? {
            get { routeState.withLockUnchecked { $0.test_onDeferredCleanupJoin } }
            set { routeState.withLockUnchecked { $0.test_onDeferredCleanupJoin = newValue } }
        }

        var test_afterProcessConnectionTransfer: TestProcessConnectionTransferHook? {
            get { routeState.withLockUnchecked { $0.test_afterProcessConnectionTransfer } }
            set { routeState.withLockUnchecked { $0.test_afterProcessConnectionTransfer = newValue } }
        }

        /// An in-process provider fixture can supply its real socket after the exact policy is armed.
        /// The fixture may stop its own startup, but a successful hook never substitutes for route proof.
        /// Process identity is supplied only by socket fixtures whose peer PID was admitted via
        /// the real network manager. The bootstrap still verifies the original policy and route.
        var test_existingProcessForBootstrap: TestBootstrapProcessHook? {
            get { routeState.withLockUnchecked { $0.test_existingProcessForBootstrap } }
            set { routeState.withLockUnchecked { $0.test_existingProcessForBootstrap = newValue } }
        }

        var test_afterExpectedPIDPolicyArmed: TestExpectedPIDPolicyHook? {
            get { routeState.withLockUnchecked { $0.test_afterExpectedPIDPolicyArmed } }
            set { routeState.withLockUnchecked { $0.test_afterExpectedPIDPolicyArmed = newValue } }
        }
    #endif

    /// Join original publications before transferring the existing domain receipt and context.
    /// No new connection generation or catalog lookup is manufactured for a process refresh.
    nonisolated func transferProcessConnection(_ connectionID: UUID, from origin: MCPRunRoutingCleanupReceipt, to successor: MCPRunRoutingCleanupReceipt) async -> Bool {
        await settleRoutingPublications()
        let renewal: ProviderContext?
        if origin.usesExplicitProviderContext || successor.usesExplicitProviderContext {
            guard origin.usesExplicitProviderContext, successor.usesExplicitProviderContext,
                  let resolver = successor.providerContextResolver, let context = await resolver(),
                  await context.validateCarrier() else { return false }
            renewal = context
        } else {
            renewal = nil
        }
        guard !isClosing, origin.routeOwner === self, successor.routeOwner === self,
              coordinator == nil || connections[connectionID]?.policyID == origin.policyID else { return false }
        if let renewal {
            let next = renewal.snapshot
            guard await renewal.isCurrent(), let previous = runRouteBindings.tabContextByConnectionID[connectionID],
                  previous.routeOwnerIdentity == ObjectIdentifier(self), next.windowID == identity.routeID,
                  previous.windowID == next.windowID, previous.runID == origin.runID, next.runID == origin.runID,
                  previous.tabID == next.tabID, previous.workspaceID == next.workspaceID,
                  previous.activeAgentSessionID == next.activeAgentSessionID,
                  previous.savedCarrierSessionID == next.savedCarrierSessionID,
                  previous.worktreeBindingState.bindings == next.worktreeBindingState.bindings,
                  case let .captured(previousWriter) = previous.modelWriterAtBinding,
                  case let .captured(nextWriter) = next.modelWriterAtBinding, previousWriter == nextWriter
            else { return false }
        }
        guard runRouteBindings.transferProcessConnection(connectionID, from: origin, to: successor) else { return false }
        if let renewal {
            renewProviderAttempt(connectionID: connectionID, attemptID: renewal.snapshot.runAttemptIDAtBinding)
        }
        if let retained = connections[connectionID] {
            replaceConnection(connectionID, with: RetainedConnection(registration: retained.registration, policyID: successor.policyID))
        }
        #if DEBUG
            if let hook = routeState.withLockUnchecked({ $0.test_afterProcessConnectionTransfer }) {
                await hook(successor)
            }
        #endif
        return true
    }

    /// A provider-initiated turn uses an existing process registration, not a policy minted
    /// by a presenter. Only its admitted writer may renew the attempt on that connection.
    nonisolated func renewAdoptedProviderAttempt(
        runID: UUID, tabID: UUID, writer: AgentSessionRuntimeStore.WriterIdentity,
        attemptID: UUID, receipts: [MCPRunRoutingCleanupReceipt]
    ) -> Bool {
        guard identity.kind == .independent, !isClosing,
              let connectionID = runRouteBindings.connectionID(forRunID: runID),
              let ownership = runRouteBindings.cleanupOwnership(for: connectionID),
              receipts.contains(where: {
                  !$0.isConsumed && $0.routeOwner === self && $0.routeID == identity.routeID
                      && $0.runID == runID && $0.policyID == ownership.policyID
              }),
              let previous = runRouteBindings.tabContextByConnectionID[connectionID],
              previous.routeOwnerIdentity == ObjectIdentifier(self), previous.windowID == identity.routeID,
              previous.runID == runID, previous.tabID == tabID, previous.workspaceID == writer.workspaceID,
              previous.activeAgentSessionID == writer.sessionID,
              case let .captured(boundWriter) = previous.modelWriterAtBinding, boundWriter == writer
        else { return false }
        renewProviderAttempt(connectionID: connectionID, attemptID: attemptID)
        return true
    }

    private nonisolated func renewProviderAttempt(connectionID: UUID, attemptID: UUID?) {
        runRouteBindings.withStableMappings {
            guard var context = runRouteBindings.tabContextByConnectionID[connectionID],
                  context.runAttemptIDAtBinding != attemptID else { return }
            context.bindingGeneration = runRouteBindings.takeBindingGeneration()
            context.runAttemptIDAtBinding = attemptID
            runRouteBindings.tabContextByConnectionID[connectionID] = context
        }
    }

    func installProviderContextSource(_ source: @escaping ProviderContextSource) {
        precondition(identity.kind == .independent && providerContextSource == nil)
        precondition(!isClosing && !runRouteBindings.hasRetainedCleanupOwnership)
        routeState.withLockUnchecked { state in
            state.providerContextSource = source
            state.runRouting = nil
        }
    }

    func admitProviderContext(
        runID: UUID, tabID: UUID?, originatingContextSource: ProviderContextSource? = nil
    ) -> ProviderContextAdmission {
        guard !isClosing else { return .refused }
        guard let providerContextSource = originatingContextSource ?? providerContextSource else { return .compatibility }
        guard let resolve = providerContextSource(runID, tabID) else { return .refused }
        return .canonical(resolve)
    }

    nonisolated func installPendingPolicy(
        _ receipt: MCPRunRoutingCleanupReceipt, connectionID: UUID, clientName: String?, tabID: UUID?,
        deferredBinding: ServerNetworkManager.DeferredTransport.Binding? = nil
    ) async -> PolicyContextInstallation? {
        guard !isClosing, !receipt.isConsumed, receipt.routeOwner === self else { return nil }
        // The receipt selects the originating adapter, even on a shared physical route.
        if let resolve = receipt.providerContextResolver {
            guard let context = await resolve() else { return nil }
            if let deferredBinding, ServerNetworkManager.DeferredTransport.Binding(context.snapshot) != deferredBinding {
                return nil
            }
            return await installProviderContext(context, receipt: receipt, connectionID: connectionID, tabID: tabID)
        }
        return await installLegacyPendingPolicy(receipt, connectionID: connectionID, clientName: clientName, tabID: tabID)
    }

    /// Stays @MainActor at W4 — bridges MCPServerViewModel.RunRouting.
    @MainActor
    private func installLegacyPendingPolicy(
        _ receipt: MCPRunRoutingCleanupReceipt, connectionID: UUID, clientName: String?, tabID: UUID?
    ) -> PolicyContextInstallation? {
        guard !hasProviderContextSource else { return nil }
        return routeState.withLockUnchecked { $0.runRouting }?.install(self, receipt, connectionID, clientName, tabID)
    }

    nonisolated func canCommitPendingPolicy(
        _ receipt: MCPRunRoutingCleanupReceipt, token: MCPRunRouteBindings.PendingPolicyToken,
        deferredTransport: ServerNetworkManager.DeferredTransport? = nil,
        startupSocket: ServerNetworkManager.RunCatalogSocketIncarnation? = nil,
        admissionRevision: UUID? = nil
    ) async -> Bool {
        func isCurrent() -> Bool {
            !isClosing && receipt.routeOwner === self && !receipt.isConsumed
                && runRouteBindings.cleanupOwnership(for: token.connectionID)?.policyID == receipt.policyID
                && runRouteBindings.isCurrent(token)
        }
        guard isCurrent() else { return false }
        if let validate = token.validateProviderCarrier {
            await settleRoutingPublications()
            guard isCurrent(), await providerBindingIsPublished(receipt, connectionID: token.connectionID),
                  await validate()
            else { return false }
        } else if contextBuilderRuns[receipt.runID] != nil {
            await settleRoutingPublications()
        }
        if let deferredTransport {
            let expectedEndpoint = deferredTransport.route.observerEndpoint
            guard ServerNetworkManager.DeferredTransport.Binding(runRouteBindings.tabContextByConnectionID[token.connectionID]) == deferredTransport.binding,
                  await registeredModelObserverEndpoint(
                      registration: receipt, connectionID: token.connectionID,
                      workspaceID: expectedEndpoint.workspaceID, tabID: expectedEndpoint.tabID
                  ) == expectedEndpoint else { return false }
        }
        if let startupSocket, let admissionRevision, isCurrent() {
            await publishStartupCatalog(receipt: receipt, socket: startupSocket, admissionRevision: admissionRevision)
        }
        return isCurrent()
    }

    private nonisolated func providerBindingIsPublished(_ receipt: MCPRunRoutingCleanupReceipt, connectionID: UUID) async -> Bool {
        guard let coordinator else { return true }
        guard let registration = connections[connectionID], registration.policyID == receipt.policyID,
              let context = runRouteBindings.tabContextByConnectionID[connectionID], let workspaceID = context.workspaceID,
              let handle = try? await coordinator.resolveReadContext(connection: registration.registration),
              connections[connectionID]?.registration == registration.registration,
              handle.context == DomainContextIdentity(workspaceID: workspaceID, contextID: context.tabID)
        else { return false }
        let expectedBinding: DomainReadBindingKind = if let sessionID = context.savedCarrierSessionID {
            .savedRunScoped(runID: receipt.runID, sessionID: sessionID)
        } else if identity.kind == .independent, isLeaseManaged {
            .canonicalRunScoped(runID: receipt.runID)
        } else {
            .runScoped(runID: receipt.runID)
        }
        return handle.bindingKind == expectedBinding
    }

    /// Stays @MainActor at W4 — bridges MCPServerViewModel.RunRouting and nonisolated rollbackProviderContext.
    @MainActor
    func rollbackPendingPolicy(_ receipt: MCPRunRoutingCleanupReceipt, token: MCPRunRouteBindings.PendingPolicyToken, clientName: String?) -> MCPRunRouteBindings.PendingPolicyRollbackResult? {
        guard receipt.routeOwner === self else { return nil }
        if receipt.providerContextResolver != nil {
            return rollbackProviderContext(receipt, token: token)
        }
        return routeState.withLockUnchecked { $0.runRouting }?.rollback(self, token, clientName, receipt.routingWaitGeneration)
    }

    nonisolated func consumeCleanup(_ receipt: MCPRunRoutingCleanupReceipt) async {
        guard receipt.routeOwner === self else { return }
        #if DEBUG
            if let hook = routeState.withLockUnchecked({ $0.test_beforeConsumeRoutingCleanup }) {
                await hook(receipt)
            }
        #endif
        if receipt.providerContextResolver != nil {
            runRouteBindings.consumeCleanup(receipt) { connectionID in
                removeProviderContext(connectionID: connectionID, runID: receipt.runID)
                runRouteBindings.presentationWindowByConnection.removeValue(forKey: connectionID)
                // The mutable snapshot may already have been consumed by a committed child; its
                // original domain registration still needs release. Repeated release is exact/idempotent.
                publishRelease(connectionID: connectionID)
            }
        } else {
            await consumeLegacyCleanup(receipt)
        }
        await settleRoutingPublications()
        releaseContextOwnerIfUnregisteredAndDrained()
    }

    /// Stays @MainActor at W4 — bridges MCPServerViewModel.RunRouting.
    @MainActor
    private func consumeLegacyCleanup(_ receipt: MCPRunRoutingCleanupReceipt) {
        let routing = routeState.withLockUnchecked { $0.runRouting }
        runRouteBindings.consumeCleanup(receipt) { connectionID in
            routing?.removeContext(self, receipt, connectionID)
            publishRelease(connectionID: connectionID)
        }
    }

    nonisolated func settleRoutingPublications() async {
        let tail = routeState.withLockUnchecked { $0.routingPublicationTail }
        await tail?.value
    }

    /// Serialize effects even with no VM adapter. Cancelling a waiter does not erase a successful
    /// registration receipt or cancel the independent cleanup owner.
    func registerCatalog(_ catalog: MCPAppToolCatalogRegistration) async throws -> MCPDomainToolRegistrationHandle {
        guard !isClosing else { throw RegistrationFailure.closing }
        let predecessor = routeState.withLockUnchecked { $0.catalogTransitionTail }
        let task = Task {
            await predecessor?.value
            return try await self.performCatalogRegistration(catalog)
        }
        routeState.withLockUnchecked { $0.catalogTransitionTail = Task { _ = await task.result } }
        return try await task.value
    }

    private func performCatalogRegistration(_ catalog: MCPAppToolCatalogRegistration) async throws -> MCPDomainToolRegistrationHandle {
        guard !isClosing else { throw RegistrationFailure.closing }
        guard catalog.windowID == identity.routeID else { throw RegistrationFailure.wrongRoute }
        if let installed = routeState.withLockUnchecked({ $0.installedCatalog?.registration }), installed !== catalog {
            throw RegistrationFailure.differentCatalog
        }
        let registration = try await AppDomainRuntimeComposition.shared.register(catalog, in: domainRuntime)
        if isClosing {
            await AppDomainRuntimeComposition.shared.unregister(registration.handle, in: domainRuntime)
            throw RegistrationFailure.closing
        }
        let ownsHostInteractions = await MainActor.run { catalog.ownsHostInteractions }
        let installed = InstalledCatalog(
            registration: catalog,
            routeToolSupport: catalog.routeToolSupport,
            ownsHostInteractions: ownsHostInteractions,
            hostTransport: catalog.hostTransport
        )
        routeState.withLockUnchecked { state in
            state.installedCatalog = installed
            state.runRouting = state.providerContextSource == nil ? catalog.runRouting : nil
        }
        catalogHandle = registration.handle
        return registration.handle
    }

    nonisolated var catalogRouteToolSupport: MCPRouteToolSupport? {
        routeState.withLockUnchecked { $0.installedCatalog?.routeToolSupport }
    }

    nonisolated func activeRouteToolSupport(connectionID: UUID, discovery: Bool, receipt: MCPRunRoutingCleanupReceipt?) async -> MCPRouteToolSupport {
        guard !isClosing, let handle = catalogHandle, await domainRuntime.toolRegistry.isActive(handle),
              !isClosing, catalogHandle == handle else { return .none }
        if discovery {
            return await activeDiscoveryToolSupport(connectionID: connectionID, receipt: receipt)
        }
        return catalogRouteToolSupport ?? .none
    }

    private func activeDiscoveryToolSupport(connectionID: UUID, receipt: MCPRunRoutingCleanupReceipt?) async -> MCPRouteToolSupport {
        guard let receipt, receipt.routeOwner === self, !receipt.mappingOwnership.isConsumed,
              let registration = discoveryRun(.init(connectionID: connectionID, clientName: nil, windowID: identity.routeID)),
              registration.policyID == receipt.policyID else { return .none }
        return await registration.toolSupport
    }

    nonisolated func hasActiveCatalog() async -> Bool {
        guard let handle = catalogHandle else { return false }
        return await domainRuntime.toolRegistry.isActive(handle)
    }

    nonisolated func hasHostTransport(_ candidate: MCPService) -> Bool {
        routeState.withLockUnchecked { $0.installedCatalog?.hostTransport === candidate }
    }

    nonisolated func reusableHostCatalog(
        for service: MCPService,
        routeToolSupport: MCPRouteToolSupport
    ) -> MCPAppToolCatalogRegistration? {
        routeState.withLockUnchecked { state in
            guard let installed = state.installedCatalog,
                  installed.ownsHostInteractions,
                  installed.hostTransport === service,
                  installed.routeToolSupport == routeToolSupport
            else { return nil }
            return installed.registration
        }
    }

    /// Resolve only through the installed catalog's canonical execution adapter. The caller
    /// still checks the returned writer against the connection's immutable binding receipt.
    func resolveHostModelEndpoint(_ metadata: MCPRequestMetadata) -> ModelEndpoint? {
        guard catalogHandle != nil, !isClosing else { return nil }
        return routeState.withLockUnchecked { $0.installedCatalog?.registration }?.hostModelEndpoint?(metadata)
    }

    nonisolated func canonicalWorkspaceSnapshots(_ workspaceIDs: Set<UUID>) async -> [UUID: DomainWorkspaceSnapshot] {
        await domainRuntime.workspaceStore.canonicalWorkspaceSnapshots(workspaceIDs)
    }

    nonisolated var workspaceStorageDirectory: URL {
        domainRuntime.configuration.workspaceStorageDirectory
    }

    nonisolated var domainRuntimeIdentity: DomainRuntimeIdentity {
        domainRuntime.identity
    }

    nonisolated var agentRunSessionStore: DomainAgentRunSessionStore {
        domainRuntime.agentSessionStore
    }

    nonisolated var hostProviderTransport: MCPService? {
        routeState.withLockUnchecked { state in
            guard !state.isClosing, state.catalogHandle != nil else { return nil }
            return state.installedCatalog?.hostTransport
        }
    }

    /// A child uses the same process authority and listener, but an independent execution
    /// lease and route. This does not issue a child writer or rebind the caller's connection.
    func makeChildExecutionRoute() -> (owner: LeaseOwner, transport: MCPService)? {
        guard identity.kind == .independent, let transport = hostProviderTransport else { return nil }
        return (LeaseOwner(identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: coordinator, runtime: domainRuntime), transport)
    }

    /// A provider start, not a window joining or a catalog being registered, requests the
    /// process listener. Transport startup cannot transfer admission to a replacement catalog.
    nonisolated func ensureHostProviderTransport() async -> Bool {
        let captured = routeState.withLockUnchecked { state -> (MCPAppToolCatalogRegistration, MCPDomainToolRegistrationHandle, MCPService)? in
            guard identity.kind == .independent, !state.isClosing, !Task.isCancelled,
                  let installed = state.installedCatalog, let handle = state.catalogHandle, let transport = installed.hostTransport
            else { return nil }
            return (installed.registration, handle, transport)
        }
        guard let (catalog, handle, transport) = captured else { return false }
        let demand: @Sendable () async -> Bool = { [weak self] in
            guard let self, !Task.isCancelled else { return false }
            let matches: () -> Bool = {
                self.routeState.withLockUnchecked { state in
                    !state.isClosing && state.catalogHandle == handle && state.installedCatalog?.registration === catalog
                }
            }
            guard matches() else { return false }
            return await domainRuntime.toolRegistry.isActive(handle) && matches() && !Task.isCancelled
        }
        do {
            try await transport.start(requiring: demand)
        } catch {
            return false
        }
        return await demand()
    }

    func unregisterCatalog(_ handle: MCPDomainToolRegistrationHandle) async {
        let predecessor = routeState.withLockUnchecked { $0.catalogTransitionTail }
        let task = Task {
            await predecessor?.value
            await AppDomainRuntimeComposition.shared.unregister(handle, in: self.domainRuntime)
            if self.catalogHandle == handle {
                self.catalogHandle = nil
                self.releaseContextOwnerIfUnregisteredAndDrained()
            }
        }
        routeState.withLockUnchecked { $0.catalogTransitionTail = task }
        await task.value
    }

    /// Full route-resource release; no tool cancellation or session retirement is implied.
    /// Callers must separately join their run/tool users before releasing their resources.
    func close() async {
        precondition(!isLeaseManaged, "Dispose a leased route through its lease owner")
        await closePhysicalResources()
    }

    private func closePhysicalResources() async {
        isClosing = true
        let tail = routeState.withLockUnchecked { state -> Task<Void, Never>? in
            state.ownerLifetime = nil
            return state.catalogTransitionTail
        }
        await tail?.value
        if let handle = catalogHandle {
            await unregisterCatalog(handle)
        }
        await closePhysicalDomainRoute()
        // A prematurely closed route must retain its original context cleanup operations until
        // their mappings have been consumed; never resolve a reopened catalog for that obligation.
        releaseContextOwnerIfUnregisteredAndDrained()
    }

    nonisolated func releaseContextOwnerIfUnregisteredAndDrained() {
        runRouteBindings.withStableMappings {
            guard runRouteBindings.connectionIDToRunID.snapshot.isEmpty,
                  !runRouteBindings.hasRetainedCleanupOwnership else { return }
            routeState.withLockUnchecked { state in
                state.contextCleanupOwner = nil
                if state.catalogHandle == nil {
                    state.installedCatalog = nil
                    state.runRouting = nil
                }
            }
        }
    }

    /// Retain the observed registration even if close has just begun: teardown must retract an
    /// in-flight producer's exact effect. This receipt is cleanup ownership, not fresh admission.
    nonisolated func retainConnection(_ registration: DomainConnectionRegistration) {
        let policyID = connections[registration.connectionID]?.policyID
            ?? runRouteBindings.cleanupOwnership(for: registration.connectionID)?.policyID
        replaceConnection(registration.connectionID, with: RetainedConnection(registration: registration, policyID: policyID))
    }

    /// Transport disconnect may arrive through a different legacy server than the provider that
    /// observed this connection. Resolve that disconnect once; owner teardown never uses this path.
    nonisolated func releaseDisconnectedConnection(_ connectionID: UUID) async {
        guard let coordinator else { return }
        let snapshot = await coordinator.snapshot()
        guard let registration = snapshot.connections.first(where: { $0.registration.connectionID == connectionID })?.registration else { return }
        if connections[connectionID]?.registration == registration {
            replaceConnection(connectionID, with: nil)
        }
        await releaseConnection(registration)
    }

    private nonisolated func releaseConnection(_ registration: DomainConnectionRegistration) async {
        guard let coordinator else { return }
        let released = await coordinator.unregisterConnection(registration, operationID: UUID())
        if released.disposition == .applied || released.disposition == .unchanged {
            await domainRuntime.domainHost.releaseConnection(
                connectionID: registration.connectionID, connectionGeneration: registration.generation
            )
        } else {
            logger.warning("Domain connection release refused connection=\(registration.connectionID) generation=\(registration.generation) disposition=\(String(describing: released.disposition))")
        }
    }

    /// Legacy window teardown closes domain admission before draining runs. Keep the mapping owner
    /// alive through that drain, just as the server-owned lifetime was before resource extraction.
    nonisolated func closeDomainAdmission() {
        precondition(!isLeaseManaged, "Dispose a leased route through its lease owner")
        isClosing = true
    }

    /// The caller first closes and joins its publication producers. Already-installed connection
    /// generations are withdrawn through the canonical coordinator, never by a guessed successor.
    nonisolated func closeDomainRoute() async {
        precondition(!isLeaseManaged, "Dispose a leased route through its lease owner")
        await closePhysicalDomainRoute()
    }

    private nonisolated func closePhysicalDomainRoute() async {
        isClosing = true
        let task = routeState.withLockUnchecked { state -> Task<Void, Never> in
            if let existing = state.closeTask {
                return existing
            }
            let created = Task {
                await self.routingPublicationTail?.value
                self.routingPublicationTail = nil
                let registration = self.routeState.withLockUnchecked { state -> Task<DomainWindowDescriptor?, Never>? in
                    state.registrationTask?.cancel()
                    return state.descriptor == nil ? state.registrationTask : nil
                }
                if let registration {
                    self.descriptor = await registration.value
                }
                self.routeState.withLockUnchecked { $0.registrationTask = nil }
                defer { AppDomainRuntimeComposition.shared.forgetRouteResources(self, in: self.domainRuntime) }
                guard let coordinator = self.coordinator else { return }
                let connectionIDs = self.routeState.withLockUnchecked { Array($0.connections.keys) }
                for connectionID in connectionIDs {
                    guard let registration = self.replaceConnection(connectionID, with: nil) else { continue }
                    await self.releaseConnection(registration.registration)
                }
                guard let currentDescriptor = self.descriptor else { return }
                _ = await coordinator.unregisterWindow(
                    windowID: currentDescriptor.windowID, generation: currentDescriptor.generation, operationID: UUID()
                )
                self.descriptor = nil
            }
            state.closeTask = created
            return created
        }
        await task.value
        routeState.withLockUnchecked { state in
            if state.closeTask == task {
                state.closeTask = nil
            }
        }
    }

    /// Physical route lifetime, separate from workspace epochs and from run admission.
    @AgentSessionActor
    final class LeaseOwner {
        enum Role { case presentation, execution }

        @AgentSessionActor
        final class Lease {
            private let owner: LeaseOwner
            private let id: UUID
            let role: Role
            private var claimedByExecutionHost = false

            func transferToExecutionHost(on route: MCPHostRouteResources) -> (@AgentSessionActor () async -> Void)? {
                guard role == .execution, owner.route === route, !owner.disposalRequested,
                      owner.leases.contains(id), !claimedByExecutionHost else { return nil }
                claimedByExecutionHost = true
                return { [owner, id] in await owner.release(id) }
            }

            fileprivate init(owner: LeaseOwner, id: UUID, role: Role) {
                self.owner = owner
                self.id = id
                self.role = role
            }

            /// Release only after this user has drained. Dropping a reference is not a drain receipt.
            func release() async {
                guard !claimedByExecutionHost else { return }
                await owner.release(id)
            }
        }

        let route: MCPHostRouteResources
        private var leases: Set<UUID> = []
        private var disposalRequested = false
        private var disposalTask: Task<Void, Never>?

        init(identity: MCPHostRouteIdentity, coordinator: DomainRoutingCoordinator?, runtime: MCPDomainRuntime) {
            route = MCPHostRouteResources(identity: identity, coordinator: coordinator, runtime: runtime, isLeaseManaged: true)
        }

        func acquire(_ role: Role) -> Lease? {
            guard !disposalRequested else { return nil }
            let id = UUID()
            leases.insert(id)
            return Lease(owner: self, id: id, role: role)
        }

        /// Stops issuing leases. Does not wait for outstanding owners (the caller may hold one).
        func requestTerminalDisposal() async {
            disposalRequested = true
            await finishDisposalIfUnleased()
        }

        private func release(_ id: UUID) async {
            leases.remove(id)
            await finishDisposalIfUnleased()
        }

        private func finishDisposalIfUnleased() async {
            guard disposalRequested, leases.isEmpty else { return }
            if let disposalTask {
                await disposalTask.value
                return
            }
            route.isClosing = true
            let task = Task { [route] in await route.closePhysicalResources() }
            disposalTask = task
            await task.value
        }
    }
}
