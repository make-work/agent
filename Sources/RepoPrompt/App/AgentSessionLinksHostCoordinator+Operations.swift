import AppKit
import Combine
import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptShared

@AgentSessionActor
extension AgentSessionLinksHostCoordinator {
    // MARK: - Wake policy, waiting_on, snooze, observations, and publication

    func agentSessionLinkStatusWakeLanes(
        for endpoint: DomainAgentSessionLinkEndpointIdentity, queueEpoch: UUID, queueRevision: UInt64
    ) -> [DomainAgentSessionLinkReference: DomainAgentSessionLinkEndpointIdentity] {
        agentSessionLinkCommandRuntime(for: endpoint)?.statusWakeLanes(
            for: endpoint, queueEpoch: queueEpoch, queueRevision: queueRevision
        ) ?? [:]
    }

    func agentSessionLinkAutoWakeOnUpdatesEnabled(
        for candidate: AgentSessionLinkEndpointCandidate
    ) -> Bool {
        if let runtime = independentLinkRuntime(for: candidate.domainEndpoint), let command = runtime.admit(candidate) {
            return command.writer.session.oversight.autoWakeOnUpdates
        }
        #if DEBUG
            guard let runtime = debugLinkRuntime(forWindowID: candidate.windowID),
                  let session = runtime.sessions[candidate.tabID],
                  session.activeAgentSessionID == candidate.sessionID
            else { return false }
            return session.oversight.autoWakeOnUpdates
        #else
            return false
        #endif
    }

    func agentSessionLinkAutoWakeTargetSessionIDs(
        for candidate: AgentSessionLinkEndpointCandidate
    ) -> Set<UUID> {
        if let runtime = independentLinkRuntime(for: candidate.domainEndpoint), let command = runtime.admit(candidate) {
            return command.writer.session.oversight.autoWakeTargetSessionIDs
        }
        #if DEBUG
            guard let runtime = debugLinkRuntime(forWindowID: candidate.windowID),
                  let session = runtime.sessions[candidate.tabID],
                  session.activeAgentSessionID == candidate.sessionID
            else { return [] }
            return session.oversight.autoWakeTargetSessionIDs
        #else
            return []
        #endif
    }

    @discardableResult
    func agentSessionLinkSetAutoWakeOnUpdatesEnabled(
        _ enabled: Bool,
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        setAgentSessionLinkWakePolicy(.automaticUpdates(enabled), for: endpoint)
    }

    @discardableResult
    func agentSessionLinkSetAutoWakeTargetSessionIDs(
        _ targetSessionIDs: Set<UUID>,
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        setAgentSessionLinkWakePolicy(.selectedTargets(targetSessionIDs), for: endpoint)
    }

    @discardableResult
    func agentSessionLinkSetRoutineWakeInterval(
        enabled: Bool,
        seconds: Int,
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        setAgentSessionLinkWakePolicy(.routineInterval(enabled: enabled, seconds: seconds), for: endpoint)
    }

    @discardableResult
    func agentSessionLinkSetPeriodicIdleWake(
        _ change: AgentSessionLinkExecutionRuntime.PeriodicIdleWakeChange,
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        setAgentSessionLinkWakePolicy(.periodicIdle(change), for: endpoint)
    }

    private func setAgentSessionLinkWakePolicy(
        _ change: AgentSessionLinkExecutionRuntime.WakePolicyChange,
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        let operation: AgentSessionLinkAutoWakeDiagnostics.WakePolicyOperation = switch change {
        case .automaticUpdates: .automaticUpdates
        case .selectedTargets: .selectedTargets
        case .routineInterval: .routineInterval
        case .periodicIdle: .periodicIdle
        }
        guard let runtime = agentSessionLinkCommandRuntime(for: endpoint, wakePolicyOperation: operation) else { return false }
        return runtime.setWakePolicy(change, for: endpoint)
    }

    @discardableResult
    func agentSessionLinkRequestManualWakeNow(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentMonitorWakeNowOutcome {
        guard let runtime = agentSessionLinkCommandRuntime(for: endpoint, wakePolicyOperation: .wakeNow) else {
            return .refused(.observerUnavailable)
        }
        return runtime.agentSessionLinkRequestManualWakeNow(for: endpoint)
    }

    @discardableResult
    func agentSessionLinkSetWaitingOn(
        _ waitingOn: DomainAgentSessionWaitingOn?,
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        if let runtime = independentLinkRuntime(for: endpoint), let command = runtime.admit(endpoint: endpoint) {
            let session = command.writer.session
            if session.oversight.waitingOn != waitingOn {
                session.oversight.waitingOn = waitingOn
                session.monitorObservationSignal.send(())
            }
            return true
        }
        #if DEBUG
            guard let runtime = debugOwningLinkRuntime(for: endpoint),
                  let session = runtime.sessions[endpoint.tabID],
                  session.activeAgentSessionID == endpoint.sessionID
            else { return false }
            if session.oversight.waitingOn != waitingOn {
                session.oversight.waitingOn = waitingOn
                session.monitorObservationSignal.send(())
            }
            return true
        #else
            return false
        #endif
    }

    func agentSessionLinkAutoWakeSnoozeProjection(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        targetSessionID: UUID,
        expectedReference: DomainAgentSessionLinkReference
    ) -> Result<AgentSessionLinkAutoWakeSnoozeProjection?, AgentSessionLinkAutoWakeSnoozeFailure> {
        guard let runtime = agentSessionLinkCommandRuntime(for: endpoint, wakePolicyOperation: .snoozeRead) else {
            return .failure(.observerUnavailable)
        }
        return runtime.agentSessionLinkAutoWakeSnoozeProjection(
            endpoint: endpoint,
            targetSessionID: targetSessionID,
            expectedReference: expectedReference
        )
    }

    func agentSessionLinkMutateAutoWakeSnooze(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        targetSessionID: UUID,
        expectedReference: DomainAgentSessionLinkReference,
        command: AgentSessionLinkAutoWakeSnoozeCommand,
        origin: AgentSessionLinkAutoWakeSnoozeOrigin
    ) -> Result<AgentSessionLinkAutoWakeSnoozeMutationOutcome, AgentSessionLinkAutoWakeSnoozeFailure> {
        guard let runtime = agentSessionLinkCommandRuntime(for: endpoint, wakePolicyOperation: .snoozeMutate) else {
            return .failure(.observerUnavailable)
        }
        return runtime.agentSessionLinkMutateAutoWakeSnooze(
            endpoint: endpoint,
            targetSessionID: targetSessionID,
            expectedReference: expectedReference,
            command: command,
            origin: origin
        )
    }

    func agentSessionLinkInstallObservation(
        for candidate: AgentSessionLinkEndpointCandidate,
        onChange: @escaping @AgentSessionActor () -> Void
    ) -> AgentSessionLinkObservationToken? {
        if let runtime = independentLinkRuntime(for: candidate.domainEndpoint),
           let command = runtime.admit(candidate)
        {
            let changes = command.writer.scope.executableHost?.workspaceActivation.map {
                linkCensus(for: $0, workspaceID: candidate.workspaceID).changed
                    .filter { $0.isEmpty || $0.contains(candidate.sessionID) }.map { _ in () }.eraseToAnyPublisher()
            }
            return Self.makeSessionObservationToken(for: command.writer.session, census: changes, onChange: onChange)
        }
        #if DEBUG
            if let runtime = debugLinkRuntime(forWindowID: candidate.windowID),
               let endpoint = runtime.agentSessionLinkObserverEndpoint(tabID: candidate.tabID),
               endpoint.sessionID == candidate.sessionID,
               endpoint.workspaceID == candidate.workspaceID,
               endpoint.persistentBindingGeneration == candidate.persistentBindingGeneration,
               endpoint.bindingTransitionGeneration == candidate.bindingTransitionGeneration,
               let session = runtime.sessions[candidate.tabID],
               session.activeAgentSessionID == candidate.sessionID
            {
                return Self.makeSessionObservationToken(for: session, onChange: onChange)
            }
        #endif
        return nil
    }

    /// Streaming changes the items many times a second, which moves only the preview, row count and
    /// last activity. Those may lag by a second; every other change is passed on at once.
    static func makeSessionObservationToken(
        for session: AgentTabSession,
        census: AnyPublisher<Void, Never>? = nil,
        onChange: @escaping @AgentSessionActor () -> Void
    ) -> AgentSessionLinkObservationToken {
        let invalidated = OSAllocatedUnfairLock(initialState: false)
        let publishers = [
            session.runStateDidChangeSignal.map { _ in () }.eraseToAnyPublisher(),
            session.itemsDidChangeSignal
                .throttle(for: .seconds(1), scheduler: DispatchQueue.global(), latest: true).eraseToAnyPublisher(),
            session.monitorObservationSignal.eraseToAnyPublisher()
        ] + session.interactionStatePublishers(includeHookGate: false) + (census.map { [$0] } ?? [])
        let cancellable = Publishers.MergeMany(publishers)
            .prepend(())
            .sink { _ in
                Task { @AgentSessionActor in
                    guard !invalidated.withLock({ $0 }) else { return }
                    onChange()
                }
            }
        return AgentSessionLinkObservationToken {
            invalidated.withLock { $0 = true }
            cancellable.cancel()
        }
    }

    private static func invokeObservationChange(_ onChange: @escaping @AgentSessionActor () -> Void) {
        onChange()
    }

    private func resolvedLinkRuntime(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentSessionLinkExecutionRuntime? {
        if let runtime = independentLinkRuntime(for: endpoint) {
            return runtime
        }
        #if DEBUG
            return debugOwningLinkRuntime(for: endpoint)
        #else
            return nil
        #endif
    }

    func agentSessionLinkPublishProjection(
        _ props: AgentMonitorPillProps,
        to endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        if let runtime = independentLinkRuntime(for: endpoint) {
            runtime.publishMonitorProjection(props, to: endpoint)
        } else {
            #if DEBUG
                guard let runtime = debugOwningLinkRuntime(for: endpoint) else { return }
                runtime.publishMonitorProjection(props, to: endpoint)
                Task { @MainActor [weak windowStatesManager] in
                    guard let manager = windowStatesManager, !manager.isTerminating,
                          let window = manager.window(withID: endpoint.windowID), !window.isClosing
                    else { return }
                    window.agentModeViewModel.agentSessionLinkPublishProjection(props, to: endpoint)
                }
            #else
                return
            #endif
        }
        if props.inbound.isEmpty, props.outbound.isEmpty { schedulePreparedOversightCleanup() }
    }

    func agentSessionLinkPublishPromptInventory(
        _ inventory: AgentSessionLinkPromptInventory,
        to endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        resolvedLinkRuntime(for: endpoint)?.agentSessionLinkPublishPromptInventory(inventory, to: endpoint)
    }

    func publishRunCatalogProjection(
        _ projection: AgentSessionLinkRunCatalogProjection
    ) {
        guard let endpoint = projection.routeToken?.observerEndpoint else { return }
        resolvedLinkRuntime(for: endpoint)?.agentSessionLinkPublishRunCatalogProjection(projection, to: endpoint)
    }

    func matchWindowRelistCandidates(
        _ candidates: [(routeID: Int, tabID: UUID)],
        sessionID: UUID
    ) -> [Bool] {
        let snapshot = routingInventory.snapshot
        return candidates.map { candidate in
            guard let window = snapshot.window(withID: candidate.routeID), !window.isClosing else { return false }
            if let host = agentRuntimeStore.retainedExecutionHosts.first(where: { $0.routeID == candidate.routeID }),
               let session = host.scope.sessions[candidate.tabID]
            {
                return session.activeAgentSessionID == sessionID
            }
            #if DEBUG
                if let runtime = debugLinkRuntime(forWindowID: candidate.routeID),
                   let session = runtime.sessions[candidate.tabID]
                {
                    return session.activeAgentSessionID == sessionID
                }
            #endif
            return window.activeWorkspace?.composeTabs.first(where: { $0.id == candidate.tabID })?.activeAgentSessionID == sessionID
        }
    }

    func legacyRunCatalogEndpoint(
        runID: UUID,
        windowID: Int,
        tabID: UUID
    ) -> (connectionID: UUID, endpoint: DomainAgentSessionLinkEndpointIdentity)? {
        guard let window = routingInventory.snapshot.window(withID: windowID),
              let connectionID = window.route.runRouteBindings.connectionID(forRunID: runID),
              window.route.runRouteBindings.hasCurrentMapping(
                  runID: runID, connectionID: connectionID, expectedTabID: tabID
              )
        else { return nil }
        let runtime: AgentSessionLinkExecutionRuntime?
        if let host = agentRuntimeStore.retainedExecutionHosts.first(where: { $0.routeID == windowID }) {
            runtime = host.scope.linkExecution
        } else {
            #if DEBUG
                runtime = debugLinkRuntime(forWindowID: windowID)
            #else
                runtime = nil
            #endif
        }
        guard let endpoint = runtime?.agentSessionLinkObserverEndpoint(tabID: tabID),
              endpoint.windowID == windowID
        else { return nil }
        return (connectionID: connectionID, endpoint: endpoint)
    }

    func observerEndpointMatches(_ endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        if let runtime = independentLinkRuntime(for: endpoint) {
            return runtime.agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint
        }
        #if DEBUG
            return debugOwningLinkRuntime(for: endpoint) != nil
        #else
            return false
        #endif
    }

    func agentSessionLinkPublishPassiveStatusNotices(
        _ snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot,
        to endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        resolvedLinkRuntime(for: endpoint)?.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: endpoint)
    }

    func agentSessionLinkWillActivate(_ endpoint: DomainAgentSessionLinkEndpointIdentity) async {
        await agentSessionLinkCommandRuntime(for: endpoint)?.prepareForLinkActivation(endpoint)
    }

    func agentSessionLinkWithholdPromptInventory(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> UInt64? {
        resolvedLinkRuntime(for: endpoint)?.agentSessionLinkWithholdPromptInventory(for: endpoint)
    }

    func agentSessionLinkReleasePromptInventoryHold(
        _ token: UInt64?,
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        publishing inventory: AgentSessionLinkPromptInventory?
    ) {
        resolvedLinkRuntime(for: endpoint)?.agentSessionLinkReleasePromptInventoryHold(
            token,
            for: endpoint,
            publishing: inventory
        )
    }

    // MARK: - Transcript read, liveness, and command transactions

    func agentSessionLinkTranscriptPage(
        for candidate: AgentSessionLinkEndpointCandidate,
        anchor: AgentSessionLinkTranscriptAnchor?,
        direction: AgentSessionLinkReadDirectionInput,
        maxItems: Int,
        maxOutputBytes: Int,
        readerSessionID: UUID?
    ) async -> Result<AgentSessionLinkTranscriptPage, AgentSessionLinkReadUnavailableReason> {
        guard !isTerminating,
              case let .unique(writer) = agentRuntimeStore.resolveWriter(
                  sessionID: candidate.sessionID, expectedWorkspaceID: candidate.workspaceID
              ), let runtime = writer.scope.linkExecution
        else { return .failure(.endpointInvalidated) }
        let sourceIsAvailable: @AgentSessionActor () -> Bool
        if writer.scope.executableHost?.workspaceActivation?.isCurrent == true {
            sourceIsAvailable = { [routingInventory] in !routingInventory.snapshot.isTerminating }
        } else {
            #if DEBUG
                guard let debugRuntime = debugLinkRuntime(forWindowID: candidate.windowID),
                      debugRuntime === runtime,
                      let window = routingInventory.snapshot.window(withID: candidate.windowID),
                      !window.isClosing
                else { return .failure(.endpointInvalidated) }
                let expectedIdentity = window.windowIdentity
                sourceIsAvailable = { [routingInventory] in
                    let snapshot = routingInventory.snapshot
                    guard !snapshot.isTerminating,
                          let current = snapshot.window(withID: candidate.windowID)
                    else { return false }
                    return !current.isClosing && current.windowIdentity == expectedIdentity
                }
            #else
                return .failure(.endpointInvalidated)
            #endif
        }
        return await runtime.agentSessionLinkTranscriptPage(
            for: candidate,
            anchor: anchor,
            direction: direction,
            maxItems: maxItems,
            maxOutputBytes: maxOutputBytes,
            readerSessionID: readerSessionID,
            sourceIsAvailable: sourceIsAvailable
        )
    }

    func agentSessionLinkSendLiveness(
        observer: DomainAgentSessionLinkEndpointIdentity,
        target: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentSessionLinkSendLiveness {
        guard !isTerminating else { return .unavailable }
        #if DEBUG
            let targetWindow = routingInventory.snapshot.window(withID: target.windowID)
            let targetWindowIsClosing = independentLinkRuntime(for: target) == nil && (targetWindow.map(\.isClosing) ?? true)
        #else
            let targetWindowIsClosing = independentLinkRuntime(for: target) == nil
        #endif
        return AgentSessionLinkSendLiveness(
            observerEndpointIsLive: agentSessionLinkCandidate(for: observer, includeLocation: false)?.domainEndpoint == observer,
            targetEndpointIsLive: agentSessionLinkCandidate(for: target, includeLocation: false)?.domainEndpoint == target,
            targetWindowIsClosing: targetWindowIsClosing
        )
    }

    func agentSessionLinkCommandRuntime(for candidate: AgentSessionLinkEndpointCandidate) -> AgentSessionLinkExecutionRuntime? {
        agentSessionLinkCommandRuntime(for: candidate.domainEndpoint)
    }

    func agentSessionLinkCommandRuntime(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        wakePolicyOperation: AgentSessionLinkAutoWakeDiagnostics.WakePolicyOperation? = nil
    ) -> AgentSessionLinkExecutionRuntime? {
        func logFailure(
            _ reason: AgentSessionLinkAutoWakeDiagnostics.WakePolicyFailureReason,
            isIndependentHost: Bool? = nil
        ) {
            if let wakePolicyOperation {
                AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(
                    operation: wakePolicyOperation,
                    reason: reason,
                    isIndependentHost: isIndependentHost
                )
            }
        }
        guard !isTerminating else {
            logFailure(.managerTerminating)
            return nil
        }
        let writer: AgentSessionRuntimeStore.Writer
        switch agentRuntimeStore.resolveWriter(
            sessionID: endpoint.sessionID, expectedWorkspaceID: endpoint.workspaceID
        ) {
        case let .unique(resolved):
            writer = resolved
        case .unavailable(.absent):
            logFailure(.writerAbsent)
            return nil
        case .unavailable(.unscopedBinding):
            logFailure(.writerUnscopedBinding)
            return nil
        case .unavailable(.bindingTransition):
            logFailure(.writerBindingTransition)
            return nil
        case .conflicting:
            logFailure(.writerConflicting)
            return nil
        }
        let isIndependentHost = writer.scope.executableHost?.isCanonicalIndependentHost == true
        guard let runtime = writer.scope.linkExecution else {
            logFailure(.missingLinkExecution, isIndependentHost: isIndependentHost)
            return nil
        }
        if let host = writer.scope.executableHost, host.isCanonicalIndependentHost {
            guard host.routeID == endpoint.windowID else {
                logFailure(.independentRouteIDMismatch, isIndependentHost: true)
                return nil
            }
            guard host.workspaceActivation?.isCurrent == true else {
                logFailure(.independentActivationNotCurrent, isIndependentHost: true)
                return nil
            }
        } else {
            #if !DEBUG
                logFailure(.independentActivationNotCurrent, isIndependentHost: false)
                return nil
            #endif
        }
        guard runtime.admit(endpoint: endpoint) != nil else {
            let reason: AgentSessionLinkAutoWakeDiagnostics.WakePolicyFailureReason = if runtime.scope == nil {
                .runtimeScopeMissing
            } else if writer.session.tabID != endpoint.tabID
                || runtime.agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) != endpoint
            {
                .runtimeEndpointMismatch
            } else if case let .failure(rejection) = writer.admitCommand() {
                switch rejection {
                case .staleWriter: .runtimeCommandStaleWriter
                case .retiring: .runtimeCommandRetiring
                case .deleted: .runtimeCommandDeleted
                case .restorationUnavailable: .runtimeCommandRestorationUnavailable
                }
            } else {
                .runtimeEndpointMismatch
            }
            logFailure(reason, isIndependentHost: isIndependentHost)
            return nil
        }
        return runtime
    }

    func agentSessionLinkAdmitsWorkflow(_ workflow: AgentWorkflowDefinition, for candidate: AgentSessionLinkEndpointCandidate) -> Bool {
        guard let runtime = agentSessionLinkCommandRuntime(for: candidate),
              let command = runtime.admit(candidate) else { return false }
        return runtime.admitsWorkflow(workflow, for: command.writer.session)
    }

    func agentSessionLinkStartStopFence(for candidate: AgentSessionLinkEndpointCandidate) -> AgentRunStartStopFence? {
        guard let runtime = agentSessionLinkCommandRuntime(for: candidate),
              let command = runtime.admit(candidate) else { return nil }
        return AgentRunStartStopFence(session: command.writer.session)
    }

    func agentSessionLinkPerformSend(
        to candidate: AgentSessionLinkEndpointCandidate,
        request: AgentSessionLinkSendRequest,
        liveness: @escaping AgentSessionLinkSendLivenessProbe,
        commitAuthorization: @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkSendTransactionOutcome {
        guard !isTerminating else { return .blocked(.shuttingDown) }
        guard let runtime = agentSessionLinkCommandRuntime(for: candidate) else {
            return .blocked(.endpointHost)
        }
        return await runtime.agentSessionLinkPerformSend(
            to: candidate,
            request: request,
            liveness: liveness,
            commitAuthorization: commitAuthorization
        )
    }

    // MARK: - Management delegation

    func agentSessionLinkModelAvailability(windowID: Int) -> AgentModelCatalog.AvailabilityContext {
        #if DEBUG
            if AgentSessionLinkCatalogReadProbe.enabled { AgentSessionLinkCatalogReadProbe.record(2) }
        #endif
        let independent = agentRuntimeStore.retainedExecutionHosts.filter { $0.routeID == windowID && $0.isCanonicalIndependentHost }
        if independent.count == 1, let host = independent.first {
            return host.workspaceActivation?.modelAvailability ?? .none
        }
        guard independent.isEmpty else { return .none }
        let (provider, fallback) = windowSnapshot.withLockUnchecked {
            ($0.modelAvailabilityProvidersByWindowID[windowID], $0.modelAvailabilityByWindowID[windowID])
        }
        return provider?() ?? fallback ?? .none
    }

    func agentSessionLinkLocalInputSnapshot(for endpoint: DomainAgentSessionLinkEndpointIdentity, includeRecords: Bool) -> AgentSessionLinkRetainedLocalInputIndex.Snapshot? {
        if let runtime = independentLinkRuntime(for: endpoint) {
            return runtime.agentSessionLinkLocalInputSnapshot(for: endpoint, includeRecords: includeRecords)
        }
        #if DEBUG
            guard !isTerminating, let runtime = debugLinkRuntime(forWindowID: endpoint.windowID) else { return nil }
            return runtime.agentSessionLinkLocalInputSnapshot(for: endpoint, includeRecords: includeRecords)
        #else
            return nil
        #endif
    }

    func agentSessionLinkIsExcludedFromOverseerMessages(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        guard !isTerminating else { return true }
        if let runtime = independentLinkRuntime(for: endpoint),
           runtime.agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint,
           let session = runtime.sessions[endpoint.tabID]
        {
            return session.isExcludedFromOverseerMessages
        }
        #if DEBUG
            if let runtime = debugLinkRuntime(forWindowID: endpoint.windowID),
               runtime.agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint,
               let session = runtime.sessions[endpoint.tabID]
            {
                return session.isExcludedFromOverseerMessages
            }
        #endif
        return true
    }

    func agentSessionLinkModelCandidate(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentSessionLinkEndpointCandidate? {
        guard !isTerminating,
              case let .unique(writer) = agentRuntimeStore.resolveWriter(
                  sessionID: endpoint.sessionID, expectedWorkspaceID: endpoint.workspaceID
              ), let runtime = writer.scope.linkExecution else { return nil }
        return runtime.agentSessionLinkModelCandidate(for: endpoint)
    }

    /// Read-only exact session lookup for catalog advertisement. Covers both independent hosts
    /// and (in DEBUG fixtures) visible windows; never falls back to discovery.
    func agentSessionLinkCatalogSession(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentTabSession? {
        guard !isTerminating else { return nil }
        if let runtime = independentLinkRuntime(for: endpoint) {
            return runtime.sessions[endpoint.tabID]
        }
        #if DEBUG
            guard let runtime = debugLinkRuntime(forWindowID: endpoint.windowID) else { return nil }
            return runtime.sessions[endpoint.tabID]
        #else
            return nil
        #endif
    }

    func agentSessionLinkBootstrapState(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentSessionOverseerBootstrapState? {
        guard !isTerminating else { return nil }
        if let runtime = independentLinkRuntime(for: endpoint) { return runtime.agentSessionLinkBootstrapState(for: endpoint) }
        #if DEBUG
            guard let runtime = debugLinkRuntime(forWindowID: endpoint.windowID) else { return nil }
            return runtime.agentSessionLinkBootstrapState(for: endpoint)
        #else
            return nil
        #endif
    }

    func agentSessionLinkBootstrapRefusal(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentSessionOverseerBootstrapRefusal? {
        guard !isTerminating else { return .terminating }
        if let runtime = independentLinkRuntime(for: endpoint) { return runtime.agentSessionLinkBootstrapRefusal(for: endpoint) }
        #if DEBUG
            guard let runtime = debugLinkRuntime(forWindowID: endpoint.windowID) else { return .notLoaded }
            return runtime.agentSessionLinkBootstrapRefusal(for: endpoint)
        #else
            return .notLoaded
        #endif
    }

    func agentSessionLinkActivateOverseer(
        for endpoint: DomainAgentSessionLinkEndpointIdentity, expected: AgentSessionOverseerBootstrapState
    ) -> Bool {
        guard !isTerminating else { return false }
        if let runtime = independentLinkRuntime(for: endpoint) {
            guard runtime.agentSessionLinkActivateOverseer(for: endpoint, expected: expected) else { return false }
            if let session = runtime.sessions[endpoint.tabID] {
                runtime.scope?.presentation.oversightBindingChanged(session)
            }
            return true
        }
        #if DEBUG
            guard let runtime = debugLinkRuntime(forWindowID: endpoint.windowID),
                  runtime.agentSessionLinkActivateOverseer(for: endpoint, expected: expected)
            else { return false }
            Task { @MainActor [weak windowStatesManager] in
                windowStatesManager?.modelRoutingWindow(withID: endpoint.windowID)?
                    .agentModeViewModel.syncStatusPillsUIStateIfMonitorStale()
            }
            return true
        #else
            return false
        #endif
    }

    func agentSessionLinkPerformSetModel(
        to candidate: AgentSessionLinkEndpointCandidate,
        modelID: String,
        liveness: @escaping AgentSessionLinkSendLivenessProbe,
        reauthorize: @escaping @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkModelOutcome {
        guard !isTerminating else { return .blocked(.shuttingDown) }
        guard let runtime = agentSessionLinkCommandRuntime(for: candidate) else {
            return .blocked(.endpointHost)
        }
        let availability: @AgentSessionActor () -> AgentModelCatalog.AvailabilityContext? =
            if independentLinkRuntime(for: candidate.domainEndpoint) != nil {
                runtime.commands.modelAvailability
            } else {
                { [weak self] in
                    self?.agentSessionLinkModelAvailability(windowID: candidate.windowID)
                        ?? runtime.commands.modelAvailability()
                }
            }
        return await runtime.agentSessionLinkPerformSetModel(
            to: candidate, modelID: modelID, liveness: liveness,
            availability: availability, reauthorize: reauthorize
        )
    }

    func agentSessionLinkPerformSteer(
        to candidate: AgentSessionLinkEndpointCandidate,
        request: AgentSessionLinkSendRequest,
        liveness: @escaping AgentSessionLinkSendLivenessProbe,
        commitAuthorization: @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkSendTransactionOutcome {
        guard !isTerminating else { return .blocked(.shuttingDown) }
        guard let runtime = agentSessionLinkCommandRuntime(for: candidate) else {
            return .blocked(.endpointHost)
        }
        return await runtime.agentSessionLinkPerformSteer(
            to: candidate,
            request: request,
            liveness: liveness,
            commitAuthorization: commitAuthorization
        )
    }

    func agentSessionLinkPerformStop(
        to candidate: AgentSessionLinkEndpointCandidate,
        request: AgentSessionLinkStopRequest,
        liveness: @escaping AgentSessionLinkSendLivenessProbe,
        queueHasCommittedDrain: @escaping @AgentSessionActor () -> Bool,
        withdrawInbound: @escaping @AgentSessionActor () -> Bool,
        commitAuthorization: @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkStopTransactionOutcome {
        guard !isTerminating else { return .blocked(.shuttingDown) }
        guard let runtime = agentSessionLinkCommandRuntime(for: candidate) else {
            return .blocked(.endpointHost)
        }
        return await runtime.agentSessionLinkPerformStop(
            to: candidate,
            request: request,
            liveness: liveness,
            queueHasCommittedDrain: queueHasCommittedDrain,
            withdrawInbound: withdrawInbound,
            commitAuthorization: commitAuthorization
        )
    }

    private func agentSessionLinkPendingInteractionEndpointIsOpen(
        _ candidate: AgentSessionLinkEndpointCandidate
    ) -> Bool {
        if independentLinkRuntime(for: candidate.domainEndpoint) != nil {
            return true
        }
        #if DEBUG
            return routingInventory.snapshot.window(withID: candidate.windowID)?.isClosing == false
        #else
            return false
        #endif
    }

    func agentSessionLinkPendingInteraction(
        for candidate: AgentSessionLinkEndpointCandidate
    ) -> AgentSessionLinkPendingInteractionInspection {
        guard !isTerminating,
              agentSessionLinkPendingInteractionEndpointIsOpen(candidate),
              let runtime = agentSessionLinkCommandRuntime(for: candidate)
        else { return .none }
        return runtime.agentSessionLinkPendingInteraction(for: candidate)
    }

    func agentSessionLinkPendingInteraction(
        for candidate: AgentSessionLinkEndpointCandidate,
        matching interactionID: UUID
    ) -> AgentRunMCPSnapshot.Interaction? {
        guard !isTerminating,
              agentSessionLinkPendingInteractionEndpointIsOpen(candidate),
              let runtime = agentSessionLinkCommandRuntime(for: candidate),
              let session = runtime.agentSessionLinkLiveSession(matching: candidate),
              let interactions = runtime.scope?.installedInteractions
        else { return nil }
        return interactions.pendingInteraction(for: session, matching: interactionID)
    }

    func agentSessionLinkRespondToPendingInteraction(
        for candidate: AgentSessionLinkEndpointCandidate,
        request: AgentSessionLinkInteractionResponseRequest,
        authorize: @escaping @AgentSessionActor @Sendable () async -> Bool
    ) async -> AgentSessionLinkInteractionResponseOutcome {
        guard !isTerminating,
              agentSessionLinkPendingInteractionEndpointIsOpen(candidate),
              let runtime = agentSessionLinkCommandRuntime(for: candidate)
        else { return .unavailable }
        return await runtime.agentSessionLinkRespondToPendingInteraction(
            for: candidate,
            request: request,
            authorize: authorize
        )
    }

    func agentSessionLinkPerformCompact(
        to candidate: AgentSessionLinkEndpointCandidate,
        request: AgentSessionLinkCompactRequest,
        liveness: @escaping AgentSessionLinkSendLivenessProbe,
        commitAuthorization: @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkSendTransactionOutcome {
        guard !isTerminating else { return .blocked(.shuttingDown) }
        guard let runtime = agentSessionLinkCommandRuntime(for: candidate) else {
            return .blocked(.endpointHost)
        }
        return await runtime.agentSessionLinkPerformCompact(
            to: candidate,
            request: request,
            liveness: liveness,
            commitAuthorization: commitAuthorization
        )
    }

    // MARK: - Launch restoration inputs

    func agentSessionLinkComposeTabDescriptors() -> [AgentSessionLinkComposeTabDescriptor] {
        let snapshot = routingInventory.snapshot
        guard !snapshot.isTerminating else { return [] }
        var descriptors: [AgentSessionLinkComposeTabDescriptor] = []
        for window in snapshot.windows where !window.isClosing {
            guard let workspace = window.activeWorkspace else { continue }
            for tab in workspace.composeTabs {
                guard let sessionID = tab.activeAgentSessionID else { continue }
                descriptors.append(AgentSessionLinkComposeTabDescriptor(
                    windowID: window.windowID,
                    workspaceID: workspace.id,
                    tabID: tab.id,
                    sessionID: sessionID
                ))
            }
        }
        return descriptors
    }

    func agentSessionLinkDiscoveryStates() -> [AgentSessionLinkDiscoveryState] {
        guard !isTerminating else { return [] }
        let cached = windowSnapshot.withLockUnchecked(\.discoveryStates)
        scheduleMainTopologySnapshotRefreshIfNeeded()
        return cached
    }

    func agentSessionLinkDormantCoverage() -> AgentSessionDormantCoverage? {
        guard !isTerminating else { return nil }
        if case .settledWithDormantShells = agentSessionLinkRestoreTopologyState() { return nil }
        return .empty
    }

    func agentSessionLinkRestoreTopologyState() -> AgentSessionOversightRestoreTopologyState {
        windowSnapshot.withLockUnchecked(\.restoreTopologyState)
    }

    func agentSessionLinkRequestRestorationHydration(sessionIDs: Set<UUID>) {
        guard !isTerminating, !sessionIDs.isEmpty else { return }
        Task { @MainActor [weak windowStatesManager] in
            guard let manager = windowStatesManager, !manager.isTerminating else { return }
            for window in manager.allWindows where !window.isClosing {
                window.agentModeViewModel.agentSessionLinkRequestRestorationHydration(sessionIDs: sessionIDs)
            }
        }
    }

    func agentSessionLinkPublishPersistencePresentation(
        _ presentation: AgentSessionOversightPersistencePresentation
    ) {
        guard !isTerminating else { return }
        Task { @MainActor [weak windowStatesManager] in
            guard let manager = windowStatesManager, !manager.isTerminating else { return }
            for window in manager.allWindows where !window.isClosing {
                window.agentModeViewModel.agentSessionLinkApplyPersistencePresentation(presentation)
            }
        }
    }

    private func scheduleMainTopologySnapshotRefreshIfNeeded() {
        guard !topologyRefreshInFlight, !isTerminating else { return }
        topologyRefreshInFlight = true
        Task { [weak self] in
            guard let self else { return }
            defer { topologyRefreshInFlight = false }
            let previous = windowSnapshot.withLockUnchecked { ($0.restoreTopologyState, $0.discoveryStates) }
            let updated: Bool = await MainActor.run { [weak windowStatesManager] in
                guard let manager = windowStatesManager, !manager.isTerminating else { return false }
                let fresh = manager.buildAgentSessionLinksHostWindowSnapshot()
                self.updateWindowSnapshot(fresh)
                return fresh.restoreTopologyState != previous.0 || fresh.discoveryStates != previous.1
            }
            if updated {
                await AgentSessionLinkRuntimeBridge.shared.noteTopologyMayHaveChanged()
            }
        }
    }

    // MARK: - Lane lifecycle & retirement

    func agentSessionLinkWasCreatedBy(sessionID: UUID, creatorSessionID: UUID) -> Bool {
        guard !isTerminating else { return false }
        if case let .unique(writer) = agentRuntimeStore.resolveWriter(sessionID: sessionID),
           writer.session.createdByOverseerSessionID == creatorSessionID
        {
            return true
        }
        #if DEBUG
            for window in routingInventory.snapshot.windows where !window.isClosing {
                guard let runtime = debugLinkRuntime(forWindowID: window.windowID) else { continue }
                if runtime.sessions.values.contains(where: {
                    $0.activeAgentSessionID == sessionID && $0.createdByOverseerSessionID == creatorSessionID
                }) {
                    return true
                }
            }
        #endif
        return false
    }

    func agentSessionLinkHasActiveChildSessions(parentSessionID: UUID) -> Bool {
        guard !isTerminating else { return true }
        return AgentSessionLaneChildRetirementRecord.hasBlockingDescendant(
            of: parentSessionID, in: agentSessionLinkLiveChildRetirementRecords()
        )
    }

    private func agentSessionLinkLiveChildRetirementRecords() -> [AgentSessionLaneChildRetirementRecord] {
        agentRuntimeStore.liveLaneChildRetirementRecords()
    }

    func agentSessionLinkHasPersistedActiveChildSessions(parentSessionID: UUID) async -> Bool {
        do {
            let records = try await agentSessionLinkPersistedChildRetirementRecords()
            return isTerminating || AgentSessionLaneChildRetirementRecord.hasBlockingDescendant(
                of: parentSessionID, in: agentSessionLinkMergedChildRetirementRecords(persisted: records)
            )
        } catch { return true }
    }

    private func agentSessionLinkMergedChildRetirementRecords(
        persisted: [AgentSessionLaneChildRetirementRecord]
    ) -> [AgentSessionLaneChildRetirementRecord] {
        AgentSessionLaneChildRetirementRecord.merge(live: agentSessionLinkLiveChildRetirementRecords(), persisted: persisted)
    }

    private func agentSessionLinkPersistedChildRetirementRecords() async throws -> [AgentSessionLaneChildRetirementRecord] {
        var visited: Set<UUID> = []
        var records: [AgentSessionLaneChildRetirementRecord] = []
        for window in routingInventory.snapshot.windows where !window.isClosing {
            for workspace in window.workspaces where visited.insert(workspace.id).inserted {
                try await records.append(contentsOf: AgentSessionDataService.shared.persistedChildRetirementRecords(
                    workspace: workspace
                ))
            }
        }
        return records
    }

    func agentSessionLinkBindingCount(sessionID: UUID) -> Int {
        agentSessionLinkBindingCounts(sessionIDs: [sessionID]).counts[sessionID, default: 0]
    }

    func agentSessionLinkBindingCounts(sessionIDs: Set<UUID>) -> (counts: [UUID: Int], tabVisits: Int) {
        AgentSessionLaneBindingCensus.bindingCounts(in: routingInventory.snapshot, sessionIDs: sessionIDs)
    }

    // MARK: - Lane retirement presentation fence (W4 adapter seam)
    //
    // `AgentSessionLaneRetirement.init(reservePresentation:editorsMatch:)` and
    // `AgentSessionLinkPresentationHost.agentSessionLinkClaimLaneRetirement(endpoint:)` are
    // synchronous requirements in external files outside W25-1, while `WorkspaceActivityCoordinator`
    // is `@MainActor`. When W4 switches this file to `@AgentSessionActor`, convert those external
    // requirements to `async` (or make `WorkspaceActivityCoordinator`'s lane-retirement fence
    // lock-backed) and update these four calls.

    private func canonicalLaneRetirement(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> AgentSessionLaneRetirement? {
        independentLinkRuntime(for: endpoint).flatMap { runtime in
            AgentSessionLaneRetirement(
                runtime: runtime, endpoint: endpoint,
                reservePresentation: { [workspaceActivityCoordinator] tabIDs in
                    await MainActor.run {
                        workspaceActivityCoordinator.fenceLaneRetirementPresentation(workspaceID: endpoint.workspaceID, tabIDs: tabIDs)
                    }
                },
                editorsMatch: { [workspaceActivityCoordinator] tabs in
                    await MainActor.run {
                        workspaceActivityCoordinator.archiveTabsMatchPublishedEdits(workspaceID: endpoint.workspaceID, tabs: tabs)
                    }
                }
            )
        }
    }

    func agentSessionLinkClaimLaneRetirement(endpoint: DomainAgentSessionLinkEndpointIdentity) async -> UUID? {
        if let retirement = canonicalLaneRetirement(for: endpoint) {
            guard retirement.isReady else { return nil }
            return await MainActor.run { [workspaceActivityCoordinator] in
                guard !workspaceActivityCoordinator.hasPresentedComposeTab(
                    workspaceID: endpoint.workspaceID, tabIDs: [endpoint.tabID]
                ) else { return nil }
                return workspaceActivityCoordinator.claimLaneRetirement(workspaceID: endpoint.workspaceID)
            }
        }
        #if DEBUG
            guard !isTerminating,
                  let window = routingInventory.snapshot.window(withID: endpoint.windowID),
                  !window.isClosing,
                  window.activeWorkspace?.id == endpoint.workspaceID,
                  debugOwningLinkRuntime(for: endpoint) != nil
            else { return nil }
            return await MainActor.run { [workspaceActivityCoordinator] in
                workspaceActivityCoordinator.claimLaneRetirement(workspaceID: endpoint.workspaceID)
            }
        #else
            return nil
        #endif
    }

    func agentSessionLinkReleaseLaneRetirement(endpoint: DomainAgentSessionLinkEndpointIdentity, claimID: UUID) {
        Task { @MainActor [workspaceActivityCoordinator] in
            workspaceActivityCoordinator.releaseLaneRetirement(workspaceID: endpoint.workspaceID, claimID: claimID)
        }
    }

    func agentSessionLinkRetirementBindingIsUnique(endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        if canonicalLaneRetirement(for: endpoint) != nil { return true }
        #if DEBUG
            return agentSessionLinkBindingCount(sessionID: endpoint.sessionID) == 1
        #else
            return false
        #endif
    }

    func agentSessionLinkHasBlockingLiveLaneDescendants(endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        if canonicalLaneRetirement(for: endpoint) != nil {
            return AgentSessionLaneChildRetirementRecord.hasBlockingDescendant(
                of: endpoint.sessionID, in: agentRuntimeStore.liveLaneChildRetirementRecords()
            )
        }
        #if DEBUG
            return agentSessionLinkHasActiveChildSessions(parentSessionID: endpoint.sessionID)
        #else
            return true
        #endif
    }

    func agentSessionLinkHasBlockingPersistedLaneDescendants(endpoint: DomainAgentSessionLinkEndpointIdentity) async -> Bool {
        if let retirement = canonicalLaneRetirement(for: endpoint) {
            return await retirement.hasBlockingPersistedDescendant(live: agentRuntimeStore.liveLaneChildRetirementRecords)
        }
        #if DEBUG
            return await agentSessionLinkHasPersistedActiveChildSessions(parentSessionID: endpoint.sessionID)
        #else
            return true
        #endif
    }

    /// Capture an existing workspace authority by its runtime route. A retained saved/child
    /// host owns a single carrier and cannot become a general destination for future lanes.
    func canonicalLaneHost(routeID: Int, workspaceID: UUID) -> AgentSessionRuntimeHost? {
        guard !isTerminating else { return nil }
        let hosts = agentRuntimeStore.retainedExecutionHosts.filter { host in
            guard host.routeID == routeID, let activation = host.workspaceActivation,
                  activation.key.owner.workspaceID == workspaceID, activation.retainedCarrierSessionID == nil,
                  activation.workspaceLease?.snapshot.document.metadata.isEphemeral == false,
                  activation.owns(scope: host.scope, route: host.route), !host.scope.isRetiring
            else { return false }
            return true
        }
        return hosts.count == 1 ? hosts.first : nil
    }

    func agentSessionLinkCreateLane(
        destinationWindowID: Int,
        workspaceID: UUID,
        creatorSessionID: UUID,
        sessionName: String?,
        selection: AgentSessionLanePolicy.RoleSelection,
        workflow: AgentWorkflowDefinition?,
        authorizesPublication: @escaping @AgentSessionActor () async -> Bool
    ) async throws -> AgentSessionLaneHostCreationOutcome {
        guard !isTerminating else { throw AgentSessionLaneHostUnavailable.unavailable }
        if let host = canonicalLaneHost(routeID: destinationWindowID, workspaceID: workspaceID) {
            return try await host.createManagedLane(
                workspaceID: workspaceID, creatorSessionID: creatorSessionID, sessionName: sessionName,
                selection: selection, workflow: workflow, authorizesPublication: authorizesPublication
            )
        }
        // Named destinations may still come from the compatibility window list. Capture that
        // workspace's host once; model transactions need only the retained activation after this.
        let fallbackHost: (host: AgentSessionRuntimeHost, isEphemeral: Bool)? = await MainActor.run { [weak windowStatesManager] in
            guard let manager = windowStatesManager, !manager.isTerminating,
                  let window = manager.window(withID: destinationWindowID), !window.isClosing,
                  window.workspaceManager.activeWorkspaceID == workspaceID,
                  let workspace = window.workspaceManager.activeWorkspace, workspace.id == workspaceID
            else { return nil }
            return (window.agentModeViewModel.runtimeHost, workspace.isEphemeral)
        }
        guard let fallbackHost else { throw AgentSessionLaneDestinationFailure.destinationChanged }
        if !fallbackHost.isEphemeral, fallbackHost.host.workspaceActivation != nil {
            return try await fallbackHost.host.createManagedLane(
                workspaceID: workspaceID, creatorSessionID: creatorSessionID, sessionName: sessionName,
                selection: selection, workflow: workflow, authorizesPublication: authorizesPublication
            )
        }
        // Only workspaces explicitly owned by the local store can use this route. An
        // unavailable runtime activation never grants a second writer for a canonical workspace.
        guard await authorizesPublication() else {
            throw AgentSessionLaneDestinationFailure.destinationChanged
        }
        let ownsLocalPersistence: Bool = await MainActor.run { [weak windowStatesManager] in
            guard let manager = windowStatesManager, !manager.isTerminating,
                  let window = manager.window(withID: destinationWindowID), !window.isClosing
            else { return false }
            return window.workspaceManager.ownsLocalPersistence(forActiveWorkspace: workspaceID)
        }
        guard ownsLocalPersistence else { throw AgentSessionLaneDestinationFailure.destinationChanged }
        return try await agentSessionLinkCreateLane(
            destinationWindowID: destinationWindowID, workspaceID: workspaceID, creatorSessionID: creatorSessionID,
            sessionName: sessionName, selection: selection, workflow: workflow
        )
    }

    func hasCanonicalLaneRetirement(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        canonicalLaneRetirement(for: endpoint) != nil
    }

    func agentSessionLinkCreateLane(
        destinationWindowID: Int,
        workspaceID: UUID,
        creatorSessionID: UUID,
        sessionName: String?,
        selection: AgentSessionLanePolicy.RoleSelection,
        workflow: AgentWorkflowDefinition? = nil
    ) async throws -> AgentSessionLaneHostCreationOutcome {
        guard !isTerminating, let manager = windowStatesManager else {
            throw AgentSessionLaneDestinationFailure.destinationChanged
        }
        return try await manager.createLocalWindowOversightLane(
            destinationWindowID: destinationWindowID,
            workspaceID: workspaceID,
            creatorSessionID: creatorSessionID,
            sessionName: sessionName,
            selection: selection,
            workflow: workflow
        )
    }

    func agentSessionLinkRetireLane(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        commit: Bool,
        isStillRetirable: @escaping @AgentSessionActor () -> Bool
    ) async -> Bool {
        if let retirement = canonicalLaneRetirement(for: endpoint) {
            let hasClaim = await MainActor.run { [workspaceActivityCoordinator] in
                workspaceActivityCoordinator.hasLaneRetirementClaim(workspaceID: endpoint.workspaceID)
            }
            guard hasClaim else { return false }
            var projectionTask: Task<Void, Never>?
            let retired = await retirement.run(
                commit: commit, live: agentRuntimeStore.liveLaneChildRetirementRecords, isStillRetirable: isStillRetirable,
                didArchive: { canonical, archived, revision in
                    projectionTask = Task { @MainActor [weak windowStatesManager] in
                        guard let manager = windowStatesManager else { return }
                        for window in manager.allWindows where !window.isClosing {
                            window.workspaceManager.projectCommittedLaneArchive(
                                canonical: canonical, archived: archived, revision: revision
                            )
                        }
                    }
                }, retireDedicatedHost: { host, sessionID in
                    _ = startSavedHostRetirement(host, sessionID: sessionID, destructive: false, committedLaneArchive: true)
                }
            )
            await projectionTask?.value
            return retired
        }
        guard !isTerminating,
              let windowSnapshotEntry = routingInventory.snapshot.window(withID: endpoint.windowID),
              !windowSnapshotEntry.isClosing,
              windowSnapshotEntry.workspaceID == endpoint.workspaceID,
              observerEndpointMatches(endpoint)
        else { return false }
        let persisted: [AgentSessionLaneChildRetirementRecord]
        do { persisted = try await agentSessionLinkPersistedChildRetirementRecords() }
        catch { return false }
        guard isStillRetirable() else { return false }
        let liveRecords = agentSessionLinkLiveChildRetirementRecords()
        let descendants = AgentSessionLaneChildRetirementRecord.descendantIDs(
            of: endpoint.sessionID,
            in: AgentSessionLaneChildRetirementRecord.merge(live: liveRecords, persisted: persisted)
        )
        guard let manager = windowStatesManager else { return false }
        return await manager.retireLocalWindowLane(
            endpoint: endpoint,
            commit: commit,
            persisted: persisted,
            descendants: descendants,
            isStillRetirable: { true }
        )
    }

    func agentSessionLinkRetirementReadiness(endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        if let retirement = canonicalLaneRetirement(for: endpoint) { return retirement.isReady }
        #if DEBUG
            guard !isTerminating,
                  let window = routingInventory.snapshot.window(withID: endpoint.windowID),
                  !window.isClosing,
                  let runtime = debugOwningLinkRuntime(for: endpoint),
                  let session = runtime.sessions[endpoint.tabID],
                  session.activeAgentSessionID == endpoint.sessionID,
                  let scope = runtime.scope,
                  AgentSessionLaneRetirement.isQuiescent(session, in: scope),
                  !AgentSessionLaneChildRetirementRecord.hasBlockingDescendant(
                      of: endpoint.sessionID, in: agentRuntimeStore.liveLaneChildRetirementRecords()
                  )
            else { return false }
            let canAdmitSave = windowSnapshot.withLockUnchecked { snapshot -> Bool in
                if let entry = snapshot.debugWindowRuntimesByWindowID[endpoint.windowID] {
                    return entry.admittableLifecycleSaveWorkspaceIDs.contains(endpoint.workspaceID)
                }
                return window.workspaces.first(where: { $0.id == endpoint.workspaceID })?.isEphemeral == true
            }
            return canAdmitSave
        #else
            return false
        #endif
    }

    func agentSessionLinkLaneProvenance(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> UUID? {
        if let runtime = independentLinkRuntime(for: endpoint) {
            return runtime.sessions[endpoint.tabID]?.createdByOverseerSessionID
        }
        #if DEBUG
            guard !isTerminating,
                  let runtime = debugOwningLinkRuntime(for: endpoint),
                  let session = runtime.sessions[endpoint.tabID],
                  session.activeAgentSessionID == endpoint.sessionID
            else { return nil }
            return session.createdByOverseerSessionID
        #else
            return nil
        #endif
    }

    func agentSessionLinkLaneCreatorLabel(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> String? {
        guard !isTerminating, let creatorID = agentSessionLinkLaneProvenance(for: endpoint) else { return nil }
        if let label = windowSnapshot.withLockUnchecked({ $0.localCreatorLabelsByWindowID[endpoint.windowID]?[creatorID] }) {
            return label
        }
        return AgentMonitorSessionIDFormatter.short(creatorID)
    }
}
