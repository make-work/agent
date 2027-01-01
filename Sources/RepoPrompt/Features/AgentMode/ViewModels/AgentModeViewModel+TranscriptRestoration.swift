import Combine
import Foundation
import MCP
import OSLog
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

@MainActor
extension AgentModeViewModel {
    func restoreReadinessAfterRefusedTransition(
        _ readiness: AgentSessionRestorationReadiness, for session: TabSession,
        expectedTransition: AgentPersistentBindingTransitionToken
    ) {
        let host = runtimeHost
        Task {
            await host.w25RestoreReadinessAfterRefusedTransition(
                readiness,
                session: session,
                expectedTransition: expectedTransition
            )
        }
    }

    @MainActor
    final class WorkspaceAdoptionState {
        /// Readiness stays withheld through teardown/discard after the queued owner is cleared.
        var destructiveOwner: SessionIndexOwner?
        fileprivate var fencedLegacyHost: AgentSessionRuntimeHost?
        fileprivate var current: WorkspaceAdoption?
        /// Newer adoptions waiting for one in its last steps to install its host. Nil when none is that far.
        var installWaiters: (workspaceID: UUID?, continuations: [CheckedContinuation<Void, Never>])?
    }

    var workspaceAdoption: WorkspaceAdoption? {
        workspaceAdoptionState.current
    }

    @MainActor
    final class WorkspaceAdoption {
        enum Result {
            case ready(ObjectIdentifier)
            case refused
        }

        let owner: SessionIndexOwner
        let canJoin: Bool
        private(set) var result: Result?
        /// Why this activation was refused, if a folder of the workspace is gone.
        var missingFolder: String?
        private var waiters: [UUID: CheckedContinuation<Result, Never>] = [:]

        fileprivate init(owner: SessionIndexOwner, canJoin: Bool) {
            self.owner = owner
            self.canJoin = canJoin
        }

        func refuse() {
            finish(.refused)
        }

        fileprivate func finish(_ result: Result) {
            guard self.result == nil else { return }
            self.result = result
            let pending = waiters
            waiters.removeAll()
            for waiter in pending.values {
                waiter.resume(returning: result)
            }
        }

        func wait() async -> Result {
            guard canJoin, !Task.isCancelled else { return .refused }
            let id = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume(returning: .refused)
                    } else if let result {
                        continuation.resume(returning: result)
                    } else {
                        waiters[id] = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor in
                    self.waiters.removeValue(forKey: id)?.resume(returning: .refused)
                }
            }
        }
    }

    // MARK: - Transcript restoration presentation (§4.1)

    /// Projection ownership exists independently of classifier evidence. An unowned target
    /// authorizes no rows even though transcriptPaneInput deliberately supplies no content facts.
    func activeTranscriptContentScopeMismatches(_ target: AgentTranscriptPaneTarget) -> Bool {
        guard let contentScope = activeTranscriptPresentationScope else { return false }
        return contentScope != target.scope
    }

    /// An emitted workspace still expects owner adoption: its own switch is in flight, or a real
    /// listener queued adoption for it.
    private func expectsOwnerAdoption(_ emission: ActiveWorkspaceEmission) -> Bool {
        if emission.duringSwitch, let operationID = emission.switchOperationID, operationID == activeSwitchOperationID {
            return true
        }
        return hasPendingOwnerAdoption(forWorkspaceID: emission.workspaceID)
    }

    /// Whether `workspaceID`'s model has a selected tab with an explicit saved binding.
    private func workspaceHasSelectedSavedBinding(_ workspaceID: UUID) -> Bool {
        guard let workspace = workspaceManager?.workspace(withID: workspaceID),
              let selectedTabID = workspace.activeComposeTabID
        else { return false }
        return workspace.composeTabs.first { $0.id == selectedTabID }?.activeAgentSessionID != nil
    }

    /// The requested tab already has a current live activation continuation whose live loader task owns
    /// an attempt admitted for the complete current scope (owner, tab, object, binding incarnation,
    /// transition). Such a re-entry joins that work instead of abandoning it.
    func isDuplicateActivationOfLiveTarget(_ tabID: UUID) -> Bool {
        guard isAgentModeActive || loadsOpenChatBeforeFirstShow,
              let continuation = liveActivationContinuation,
              continuation.tabID == tabID,
              continuation.generation == sessionActivationGeneration
        else { return false }
        guard let session = sessions[tabID] else {
            return true
        }
        let facts = w25TranscriptFacts(for: tabID, session: session)
        let record = transcriptRestoration.record(for: tabID)
        let producer = transcriptRestoration.producer(for: tabID)
        let hasLoaded = session.liveProjectionMirror()?.hasLoadedPersistedState
            ?? facts?.hasLoadedPersistedState
            ?? false
        // The current continuation has not taken its first turn yet: it will start this target's load,
        // so a resume queued ahead of it joins rather than abandoning it (§4.5).
        guard producer != nil || hasLoaded || record?.attempt != nil else {
            return true
        }
        guard let scope = facts.flatMap({ transcriptPresentationScope(for: $0) }) else {
            return false
        }
        guard let producer else {
            guard hasLoaded else { return false }
            return record.map { $0.scope == scope } ?? true
        }
        guard !producer.task.isCancelled,
              case let .loading(attempt) = record?.phase,
              attempt == producer.attempt
        else { return false }
        return attempt.scope == scope
    }

    /// The current attempt's own producer was cancelled for this same live scope and has not
    /// finished unwinding.
    func isCurrentAttemptProducerUnwinding(_ session: TabSession) -> Bool {
        let tabID = session.tabID
        guard let producer = transcriptRestoration.producer(for: tabID),
              producer.task.isCancelled,
              sessions[tabID] === session,
              transcriptRestoration.record(for: tabID)?.phase == .loading(producer.attempt)
        else { return false }
        return producer.attempt.scope == transcriptPresentationScope(for: session)
    }

    /// Named async recovery command decoupled from a live session reference in window UI.
    @discardableResult
    func retrySessionInitialSave(tabID: UUID) async -> Bool {
        guard let session = sessions[tabID],
              let handle = await captureSessionCreationRetry(for: session)
        else { return false }
        return await retrySessionInitialSave(handle)
    }

    /// Explicit Retry of an unavailable saved restoration (§4.6). Admits a replacement attempt for
    /// the existing loader atomically; never rebinds, clears, writes, or starts a provider.
    func retryTranscriptRestoration(_ target: AgentTranscriptRetryTarget) -> AgentTranscriptRetryResult {
        guard let tabID = target.target.tabID,
              tabID == currentTabID,
              let session = sessions[tabID],
              // The full current pane target: owner kind, tab, activation generation and scope.
              target.target == transcriptPaneInput(tabID: tabID, session: session).target,
              let facts = w25TranscriptFacts(for: tabID, session: session),
              let scope = transcriptPresentationScope(for: facts),
              let record = transcriptRestoration.record(for: tabID),
              record.scope == scope
        else { return .stale }
        // Safety is revalidated before any deduplication or admission.
        guard facts.sourceItemsRevision == target.sourceItemsRevision,
              !suppressesAgentSessionPersistence,
              facts.isItemsEmpty,
              facts.isArchivedBlocksEmpty,
              !facts.runState.isActive,
              !facts.hasBindingBlockingInteraction,
              let binding = facts.persistentSessionBindingIdentity
        else { return .notRetryable }
        switch record.phase {
        case let .loading(attempt) where attempt.retriedAttemptID == target.attemptID:
            return .alreadyLoading
        case let .settled(attempt, exit) where attempt.attemptID == target.attemptID:
            guard exit == .missingPayload || exit == .loadFailed || exit == .cancelled else { return .notRetryable }
        default:
            return .stale
        }
        let transitionToken = AgentPersistentBindingTransitionToken(
            tabID: tabID,
            sessionIdentity: facts.sessionIdentity,
            binding: binding,
            transitionGeneration: facts.bindingTransitionGeneration,
            sourceItemsRevision: facts.sourceItemsRevision
        )
        let commitToken = AgentPersistedHydrationCommitToken(
            transition: transitionToken,
            requestedSessionID: binding.sessionID
        )
        guard let replacement = admitSavedLoadAttempt(
            for: session,
            commitToken: commitToken,
            sourceItemsRevision: facts.sourceItemsRevision,
            retriedAttemptID: target.attemptID
        ) else { return .stale }
        let host = runtimeHost
        let suppresses = suppressesAgentSessionPersistence
        Task { @AgentSessionActor [weak self] in
            let prepared = host.w25PrepareAdmittedRetryTranscriptRestoration(
                tabID: tabID,
                session: session,
                expectedTransition: transitionToken,
                suppressesPersistence: suppresses
            )
            guard let self else { return }
            await w25RunPreparedRetryTranscriptRestoration(
                host: host,
                session: session,
                replacement: replacement,
                prepared: prepared
            )
        }
        return .started
    }

    private func w25RunPreparedRetryTranscriptRestoration(
        host: AgentSessionRuntimeHost,
        session: TabSession,
        replacement: AgentPersistedLoadAttempt,
        prepared: (ready: Bool, isRetiring: Bool)
    ) async {
        guard ObjectIdentifier(runtimeHost) == ObjectIdentifier(host) else { return }
        if prepared.ready {
            await loadSessionFromDisk(for: session, admittedAttempt: replacement)
        } else if !prepared.isRetiring {
            await settleCancelledSavedLoadAttempt(for: session, attempt: replacement)
        }
    }

    /// Admits a saved persisted-load attempt for the live session's current scope (§4.1/§4.3).
    func admitSavedLoadAttempt(
        for session: TabSession,
        commitToken: AgentPersistedHydrationCommitToken,
        sourceItemsRevision: Int,
        retriedAttemptID: UUID? = nil
    ) -> AgentPersistedLoadAttempt? {
        guard let owner = currentPaneOwner else { return nil }
        let transition = commitToken.transition
        let scope = AgentSessionPresentationScope(
            owner: owner,
            tabID: transition.tabID,
            sessionIdentity: transition.sessionIdentity,
            binding: transition.binding,
            bindingTransitionGeneration: transition.transitionGeneration
        )
        let attempt = transcriptRestoration.admit(
            in: scope,
            commitToken: commitToken,
            sourceItemsRevision: sourceItemsRevision,
            retriedAttemptID: retriedAttemptID
        )
        ui.statusPills.cacheRestorationRecord(.init(scope: scope, phase: .loading(attempt)), for: transition.tabID)
        syncTranscriptUIState()
        return attempt
    }

    #if DEBUG
        /// Exercises a replaced presentation attempt independently of persistent writer rotation.
        /// Uses the real admission path; no producer, readiness proof or binding is manufactured.
        func test_replacePersistedLoadPresentationAttempt(for session: TabSession) -> AgentPersistedLoadAttempt? {
            guard let tabID = w25TabID(for: session),
                  let facts = w25TranscriptFacts(for: tabID, session: session),
                  let binding = facts.persistentSessionBindingIdentity
            else { return nil }
            let transitionToken = AgentPersistentBindingTransitionToken(
                tabID: tabID,
                sessionIdentity: facts.sessionIdentity,
                binding: binding,
                transitionGeneration: facts.bindingTransitionGeneration,
                sourceItemsRevision: facts.sourceItemsRevision
            )
            return admitSavedLoadAttempt(
                for: session,
                commitToken: .init(transition: transitionToken, requestedSessionID: binding.sessionID),
                sourceItemsRevision: facts.sourceItemsRevision
            )
        }
    #endif

    /// The live session's current saved attempt settled cancelled for its full current scope.
    private func currentCancelledSavedAttempt(
        for facts: AgentW25TranscriptSessionFacts
    ) -> AgentPersistedLoadAttempt? {
        guard !facts.hasLoadedPersistedState,
              let record = transcriptRestoration.record(for: facts.tabID),
              case let .settled(attempt, .cancelled) = record.phase,
              attempt.scope == transcriptPresentationScope(for: facts)
        else { return nil }
        return attempt
    }

    private func currentCancelledSavedAttempt(_ session: TabSession) -> AgentPersistedLoadAttempt? {
        guard let tabID = w25TabID(for: session),
              let facts = w25TranscriptFacts(for: tabID, session: session)
        else { return nil }
        return currentCancelledSavedAttempt(for: facts)
    }

    func isCurrentCancelledSavedOutcome(_ session: TabSession) -> Bool {
        currentCancelledSavedAttempt(session) != nil
    }

    /// A cancelled saved load whose current scope has newer local source: local items own it.
    func retainsCancelledLocalDrift(_ session: TabSession) -> Bool {
        guard let tabID = w25TabID(for: session),
              let facts = w25TranscriptFacts(for: tabID, session: session),
              let attempt = currentCancelledSavedAttempt(for: facts)
        else { return false }
        return facts.sourceItemsRevision != attempt.sourceItemsRevision
    }

    private func retainsCancelledLocalDrift(for facts: AgentW25TranscriptSessionFacts) -> Bool {
        guard let attempt = currentCancelledSavedAttempt(for: facts) else { return false }
        return facts.sourceItemsRevision != attempt.sourceItemsRevision
    }

    /// Publishes the current local projection for a retained cancelled-drift scope, without latching
    /// completion, recording proof or marking the binding hydrated. Revalidates synchronously right
    /// before publication. Returns whether this scope owns the local projection, including a no-op
    /// publication, so ordinary refreshes never replace its unchanged content with a loading frame.
    @discardableResult
    func publishRetainedLocalProjection(for snapshot: AgentW25SessionBindingsSnapshot) -> Bool {
        guard snapshot.tabID == currentTabID,
              retainsCancelledLocalDrift(for: snapshot.transcriptFacts),
              w25CanPresentDerivedTranscript(for: snapshot, requiringLoadedPersistedState: false)
        else { return false }
        _ = publishTranscriptPresentation(from: snapshot)
        return true
    }

    @discardableResult
    func publishRetainedLocalProjection(_ session: TabSession) -> Bool {
        guard let tabID = w25TabID(for: session),
              tabID == currentTabID,
              retainsCancelledLocalDrift(session),
              canPresentDerivedTranscript(for: session, requiringLoadedPersistedState: false)
        else { return false }
        if let cached = ui.statusPills.cachedBindingsSnapshot(for: tabID),
           cached.sessionIdentity == ObjectIdentifier(session)
        {
            _ = publishTranscriptPresentation(from: cached)
        } else {
            _ = publishTranscriptPresentation(from: session)
        }
        return true
    }

    /// Settles an interrupted saved load only while it remains the active attempt for the
    /// unchanged pending binding, keeping presentation and readiness aligned.
    func settleCancelledSavedLoadAttempt(
        for session: TabSession,
        attempt: AgentPersistedLoadAttempt?
    ) async {
        let expectedScope = transcriptPresentationScope(for: session)
        let host = runtimeHost
        let restorationStore = transcriptRestoration
        let tabID = w25TabID(for: session)
        let settled = await host.w25SettleCancelledSavedLoadAttempt(
            session: session,
            attempt: attempt,
            restorationStore: restorationStore,
            expectedScope: expectedScope
        )
        guard settled, ObjectIdentifier(runtimeHost) == ObjectIdentifier(host) else { return }
        if let tabID, let attempt,
           transcriptRestoration.settle(attempt, exit: .cancelled, missingOrigin: nil),
           let record = transcriptRestoration.record(for: tabID)
        {
            ui.statusPills.cacheRestorationRecord(record, for: tabID)
        }
        syncTranscriptUIState()
    }

    func settleUnstartedPersistedLoadFailure(
        for session: TabSession,
        commitToken: AgentPersistedHydrationCommitToken,
        startRevision: Int
    ) async {
        let expectedScope = transcriptPresentationScope(for: session)
        let host = runtimeHost
        let restorationStore = transcriptRestoration
        let suppresses = suppressesAgentSessionPersistence
        let tabID = w25TabID(for: session)
        let revision = activeTranscriptPresentation.revision
        let outcome = await host.w25SettleUnstartedPersistedLoadFailure(
            session: session,
            commitToken: commitToken,
            startRevision: startRevision,
            expectedScope: expectedScope,
            suppressesPersistence: suppresses,
            restorationStore: restorationStore
        )
        guard ObjectIdentifier(runtimeHost) == ObjectIdentifier(host) else { return }
        if let attempt = outcome.attempt, let exit = outcome.exit {
            ui.statusPills.cacheRestorationRecord(
                .init(scope: attempt.scope, phase: .settled(attempt, exit)),
                for: attempt.scope.tabID
            )
        }
        if outcome.shouldApplyBindings, let tabID, tabID == currentTabID, sessions[tabID] === session {
            let snapshot = await host.w25BuildBindingsSnapshot(
                for: session,
                revision: revision,
                restorationStore: restorationStore
            )
            if ObjectIdentifier(runtimeHost) == ObjectIdentifier(host) {
                w25ApplyBindingsSnapshot(snapshot)
            }
        }
        if outcome.exit != nil {
            syncTranscriptUIState()
        }
    }

    /// Launch-configured session-persistence suppression; production reads the launch configuration.
    var suppressesAgentSessionPersistence: Bool {
        #if DEBUG
            if let test_suppressesAgentSessionPersistenceOverride {
                return test_suppressesAgentSessionPersistenceOverride
            }
        #endif
        return AppLaunchConfiguration.current.suppressesAgentSessionPersistence
    }

    /// Drives the sidebar join's selected side from the same pane facts (§5.5). Follows only the
    /// initially selected restoration; explicit selection changes are settled by `onTabChanged`.
    func synchronizeSidebarRestoreSelectedSide() {
        // Inactive at installation is not a settlement: launch can install the owner before the Agent
        // view activates, and the selected restoration then proceeds on activation. Only an explicit
        // deactivation during the transaction settles not-presented (`setAgentModeActive(false)`).
        guard isAgentModeActive,
              let owner = currentPaneOwner,
              let join = sessionIndexStore.ownerValidatedSidebarRestoreJoin,
              !join.selected.isSettled
        else { return }
        let boundID = currentTabID.flatMap { w25TranscriptFacts(for: $0, session: activeSession)?.activeAgentSessionID }
        let side: AgentSidebarRestoreJoin.SelectedSide = if currentTabID != join.initialTabID {
            // During the switch the selection lags owner installation; afterwards a different
            // selection is an explicit change and settles the initial barrier.
            workspaceManager?.isSwitchingWorkspace == true ? .discovering : .settled(.selectionChanged)
        } else if let boundID, boundID != join.initialBindingID,
                  join.initialBindingID != nil || agentSessionLinkDiscoveryState.isComplete
        {
            // Same-tab rebind. Only a binding arriving while an initially unbound target's discovery
            // is still pending is discovery (waits for its attempt); index entries never bind.
            .settled(.bindingChanged)
        } else {
            switch selectedRestorationSettlement() {
            case let .settled(reason): .settled(.restoration(reason))
            case .pending: agentSessionLinkDiscoveryState.isComplete ? .waiting : .discovering
            }
        }
        recordSidebarRestoreSelected(side, owner: owner)
    }

    /// An explicit selection of another tab settles the initial barrier as selection-changed; the new
    /// target's pane restores independently and startup freezing is not extended.
    func noteSidebarRestoreSelection(_ tabID: UUID?) {
        guard let owner = currentPaneOwner,
              let join = sessionIndexStore.ownerValidatedSidebarRestoreJoin,
              !join.selected.isSettled,
              tabID != join.initialTabID,
              workspaceManager?.isSwitchingWorkspace != true
        else { return }
        recordSidebarRestoreSelected(.settled(.selectionChanged), owner: owner)
    }

    func recordSidebarRestoreSelected(_ side: AgentSidebarRestoreJoin.SelectedSide, owner: SessionIndexOwner) {
        #if DEBUG
            let before = sessionIndexStore.ownerValidatedSidebarRestoreJoin?.selected
        #endif
        sessionIndexStore.recordSidebarRestoreSelected(side, owner: owner)
        #if DEBUG
            if before != side, before?.isSettled == false {
                restorePerfRecorder.event(
                    "sidebarRestore.selectedSide",
                    fields: [
                        "windowID": "\(windowID)",
                        "activationEpoch": "\(owner.activationEpoch)",
                        "side": String(describing: side),
                        "released": "\(sessionIndexStore.sidebarRestoreBaseline == nil)"
                    ]
                )
            }
        #endif
    }

    /// Read-only fact for title/sidebar consumers: a real switch listener queued owner adoption for
    /// `workspaceID` that has not been installed yet. Presentation qualification, never owner authority.
    func hasPendingOwnerAdoption(forWorkspaceID workspaceID: UUID?) -> Bool {
        guard let queued = queuedWorkspaceSwitchOwner,
              queued.workspaceID == workspaceID,
              sessionIndexStore.latestSessionIndexOwner == queued,
              sessionIndexStore.sessionIndexOwner != queued
        else { return false }
        return activeWorkspaceIDForSessionIndexOwnership == workspaceID
    }

    var refusedWorkspaceActivationOwner: SessionIndexOwner? {
        _ = w25EnsureScopeIDCached()
        let hasCachedActivation = ui.statusPills.cachedWorkspaceActivation(
            forHost: ObjectIdentifier(runtimeHost)
        )?.hasActivation == true
        guard canonicalWorkspaceHostPreparation != nil || hasCachedActivation,
              let adoption = workspaceAdoption, case .refused? = adoption.result,
              adoption.owner.workspaceID != nil, sessionIndexStore.isOwnerCurrent(adoption.owner)
        else { return nil }
        return adoption.owner
    }

    func retryWorkspaceActivation(_ owner: SessionIndexOwner) async {
        guard refusedWorkspaceActivationOwner == owner,
              !hasPreparedForWindowClose, !hasDetachedClosingPresentation,
              let workspaceManager, !workspaceManager.isSwitchingWorkspace,
              let workspace = workspaceManager.activeWorkspace, workspace.id == owner.workspaceID
        else { return }
        await handleWorkspaceSwitch(workspace)
    }

    /// The missing folder, while the workspace still has it. Manage Workspaces can relocate it too.
    var relocatableFolder: String? {
        guard let adoption = workspaceAdoption, let folder = adoption.missingFolder,
              workspaceManager?.workspace(withID: adoption.owner.workspaceID)?.repoPaths.contains(folder) == true else { return nil }
        return folder
    }

    /// The failed chat area doesn't observe workspaces, so it is redrawn when their folders may have changed.
    func refreshMissingFolder() {
        guard workspaceAdoption?.missingFolder != nil, !isActiveUISyncSuppressed else { return }
        ui.transcript.objectWillChange.send()
        syncComposerUIState()
    }

    var workspaceActivationFailureReason: String {
        relocatableFolder.map { "Missing folder: \($0)" } ?? Self.workspaceActivationFailureMessage
    }

    func relocateMissingFolder(_ path: String, to url: URL) async throws {
        guard let workspaceManager, let workspaceID = refusedWorkspaceActivationOwner?.workspaceID else { return }
        try await workspaceManager.relocateFolder(path, to: url, workspaceID: workspaceID)
        if let owner = refusedWorkspaceActivationOwner { await retryWorkspaceActivation(owner) }
    }

    func workspaceAdoptionMCPError(expectedWorkspaceID: UUID?) -> MCPError {
        if let owner = refusedWorkspaceActivationOwner,
           expectedWorkspaceID == nil || expectedWorkspaceID == owner.workspaceID
        {
            if relocatableFolder != nil {
                return .invalidParams("\(workspaceActivationFailureReason). Agent Mode can’t start for this workspace until the folder is relocated in the app. Then run this command again.")
            }
            return .invalidParams("Agent Mode could not start for this workspace. Use Retry in Agent Mode, then run this command again.")
        }
        return .invalidParams(TabSession.loadingAdmissionFailureMessage)
    }

    func workspaceActivationRefusalMCPError(expectedWorkspaceID: UUID?) -> MCPError? {
        guard let refused = refusedWorkspaceActivationOwner,
              expectedWorkspaceID == nil || refused.workspaceID == expectedWorkspaceID
        else { return nil }
        return workspaceAdoptionMCPError(expectedWorkspaceID: expectedWorkspaceID)
    }

    var isAwaitingWorkspaceAdoption: Bool {
        let hostID = ObjectIdentifier(runtimeHost)
        if workspaceAdoptionState.destructiveOwner != nil || ui.statusPills.isHostAwaitingAdoption(hostID) {
            return true
        }
        if w25DirectoryEntriesByTabIDForCurrentScope().values.contains(where: \.isAwaitingWorkspaceAdoption) {
            return true
        }
        if canonicalWorkspaceHostPreparation != nil, let workspaceAdoption {
            guard case let .ready(host) = workspaceAdoption.result, host == hostID,
                  sessionIndexStore.isOwnerCurrent(workspaceAdoption.owner)
            else { return true }
        }
        // A refused destination preparation leaves the last owner intact, not authorized to
        // serve the newly selected workspace through the old presenter.
        guard let activation = ui.statusPills.cachedWorkspaceActivation(forHost: hostID),
              activation.hasActivation
        else {
            return canonicalWorkspaceHostPreparation != nil && activeWorkspaceIDForSessionIndexOwnership != nil
        }
        return activation.workspaceID != activeWorkspaceIDForSessionIndexOwnership
    }

    func beginDestructiveWorkspaceAdoption(_ owner: SessionIndexOwner) {
        let host = runtimeHost
        let hostID = ObjectIdentifier(host)
        let hasWorkspaceActivation = ui.statusPills.cachedWorkspaceActivation(forHost: hostID)?.hasActivation == true
        if workspaceAdoption?.owner != owner {
            workspaceAdoption?.refuse()
            // Legacy teardown can join a tool/provider that is itself asking for readiness.
            // Independent hosts aren't drained by presentation adoption.
            let needsLegacyDrain = !hasWorkspaceActivation
                && w25DirectoryEntriesByTabIDForCurrentScope().values.contains { $0.runState.isActive }
            workspaceAdoptionState.current = WorkspaceAdoption(owner: owner, canJoin: !needsLegacyDrain)
        }
        workspaceAdoptionState.destructiveOwner = owner
        // Activation changes fence the presenter, not the independent owner's commands.
        if !hasWorkspaceActivation {
            workspaceAdoptionState.fencedLegacyHost = host
            ui.statusPills.setHostAwaitingAdoption(true, forHost: hostID)
            Task { await host.w25SetWorkspaceAdoptionPending(true) }
        }
    }

    func finishDestructiveWorkspaceAdoption(_ owner: SessionIndexOwner) {
        guard workspaceAdoptionState.destructiveOwner == owner else { return }
        workspaceAdoptionState.destructiveOwner = nil
        let fencedHost = workspaceAdoptionState.fencedLegacyHost
        workspaceAdoptionState.fencedLegacyHost = nil
        if let fencedHost {
            ui.statusPills.setHostAwaitingAdoption(false, forHost: ObjectIdentifier(fencedHost))
            Task { await fencedHost.w25SetWorkspaceAdoptionPending(false) }
        }
    }

    func completeWorkspaceAdoption(_ owner: SessionIndexOwner) {
        guard workspaceAdoption?.owner == owner, sessionIndexStore.isOwnerCurrent(owner) else { return }
        let hostID = ObjectIdentifier(runtimeHost)
        if canonicalWorkspaceHostPreparation != nil {
            ui.statusPills.cacheWorkspaceActivation(
                hasActivation: true,
                workspaceID: owner.workspaceID,
                forHost: hostID
            )
        }
        workspaceAdoption?.finish(.ready(hostID))
    }

    /// Join one activation, never follow the window to a successor (even A → B → A).
    /// Ready means an exact host was installed, not merely that its pending flag was cleared.
    func awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: UUID? = nil) async -> Bool {
        let workspaceID = expectedWorkspaceID ?? activeWorkspaceIDForSessionIndexOwnership
        guard !Task.isCancelled, !hasPreparedForWindowClose, !hasDetachedClosingPresentation,
              workspaceID == activeWorkspaceIDForSessionIndexOwnership else { return false }
        guard let adoption = workspaceAdoption else { return !isAwaitingWorkspaceAdoption }
        guard adoption.owner.workspaceID == workspaceID else { return false }
        let result: WorkspaceAdoption.Result
        if let settled = adoption.result {
            result = settled
        } else {
            guard Self.performingWorkspaceAdoptionFor.get() != ObjectIdentifier(self) else { return false }
            result = await adoption.wait()
        }
        guard case let .ready(host) = result else { return false }
        return !Task.isCancelled && !hasPreparedForWindowClose && !hasDetachedClosingPresentation
            && workspaceAdoption === adoption && sessionIndexStore.isOwnerCurrent(adoption.owner)
            && activeWorkspaceIDForSessionIndexOwnership == workspaceID
            && ObjectIdentifier(runtimeHost) == host && !isAwaitingWorkspaceAdoption
    }

    func clearQueuedWorkspaceSwitchOwner(_ owner: SessionIndexOwner) {
        guard queuedWorkspaceSwitchOwner == owner else { return }
        queuedWorkspaceSwitchOwner = nil
        // Settling the queued adoption can settle an awaiting target; publish it (§4.5).
        if !isActiveUISyncSuppressed {
            syncTranscriptUIState()
        }
    }

    /// Installed session-index owner that is still current (excludes a same-workspace old epoch).
    var currentPaneOwner: SessionIndexOwner? {
        guard let owner = sessionIndexOwner, sessionIndexStore.isOwnerCurrent(owner) else { return nil }
        return owner
    }

    func transcriptPresentationScope(for facts: AgentW25TranscriptSessionFacts) -> AgentSessionPresentationScope? {
        guard let owner = currentPaneOwner else { return nil }
        return AgentSessionPresentationScope(
            owner: owner,
            tabID: facts.tabID,
            sessionIdentity: facts.sessionIdentity,
            binding: facts.persistentSessionBindingIdentity,
            bindingTransitionGeneration: facts.bindingTransitionGeneration
        )
    }

    func transcriptPresentationScope(for session: TabSession) -> AgentSessionPresentationScope? {
        guard let tabID = w25TabID(for: session),
              let facts = w25TranscriptFacts(for: tabID, session: session)
        else { return nil }
        return transcriptPresentationScope(for: facts)
    }

    func sessionIndexPresentationOwner() -> AgentTranscriptPaneTarget.Owner {
        let emitted = emittedActiveWorkspace
        return if let owner = currentPaneOwner,
                  emitted == nil || emitted?.workspaceID == owner.workspaceID
        {
            .owner(owner)
        } else if let emitted, let workspaceID = emitted.workspaceID, !expectsOwnerAdoption(emitted) {
            // Settled with no owner adoption pending (authority-only, finished or bailed switch).
            .settledUnowned(workspaceID: workspaceID, hasSelectedSavedBinding: workspaceHasSelectedSavedBinding(workspaceID))
        } else if let workspaceID = emitted.map(\.workspaceID) ?? workspaceManager?.activeWorkspaceID {
            .awaitingOwner(workspaceID: workspaceID)
        } else {
            .noWorkspace
        }
    }

    func transcriptPaneTargetOwner() -> AgentTranscriptPaneTarget.Owner {
        if let owner = refusedWorkspaceActivationOwner {
            return .activationFailed(owner)
        }
        if canonicalWorkspaceHostPreparation != nil, isAwaitingWorkspaceAdoption,
           let workspaceID = activeWorkspaceIDForSessionIndexOwnership
        {
            return .awaitingOwner(workspaceID: workspaceID)
        }
        return sessionIndexPresentationOwner()
    }

    func performPersistedSessionLoad(
        for session: TabSession,
        hydrationToken: AgentPersistedHydrationCommitToken?,
        hydration: AgentSessionHydrationRuntime.Attempt?,
        startRevision: Int,
        attempt: AgentPersistedLoadAttempt?,
        loadOperationID: UUID,
        host: AgentSessionRuntimeHost,
        workspace: WorkspaceModel?,
        resolvedDisplayName: String,
        unavailableDocumentURL: URL?,
        isOpeningFromLink: Bool
    ) async {
        let tabID = attempt?.scope.tabID ?? w25TabID(for: session)
        let tracksActiveLoad = ObjectIdentifier(runtimeHost) == ObjectIdentifier(host)
        if tracksActiveLoad, let tabID {
            ui.statusPills.setPersistedLoadActive(true, for: tabID)
        }
        defer {
            if tracksActiveLoad, let tabID, ObjectIdentifier(runtimeHost) == ObjectIdentifier(host) {
                ui.statusPills.setPersistedLoadActive(false, for: tabID)
            }
        }
        let result = await host.w25PerformPersistedSessionLoad(
            session: session,
            hydrationToken: hydrationToken,
            hydration: hydration,
            startRevision: startRevision,
            attempt: attempt,
            loadOperationID: loadOperationID,
            suppressesPersistence: suppressesAgentSessionPersistence,
            workspace: workspace,
            resolvedDisplayName: resolvedDisplayName,
            unavailableDocumentURL: unavailableDocumentURL,
            isOpeningFromLink: isOpeningFromLink,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels,
            ownerValidatedSessionIndex: ownerValidatedSessionIndex,
            availableWorkflows: workflowStore.allWorkflows,
            dataService: dataService,
            restorationStore: transcriptRestoration,
            owner: currentPaneOwner,
            baseRevision: activeTranscriptPresentation.revision
        )
        guard ObjectIdentifier(runtimeHost) == ObjectIdentifier(host) else { return }
        if let snapshot = result.bindingsSnapshot, !cacheCurrentBindings(snapshot) { return }
        if case let .settled(exit, missingOrigin, shouldApplyBindings) = result.outcome {
            if let attempt {
                ui.statusPills.cacheRestorationRecord(
                    .init(scope: attempt.scope, phase: .settled(attempt, exit), missingOrigin: missingOrigin),
                    for: attempt.scope.tabID
                )
            }
            if shouldApplyBindings,
               let snapshot = result.bindingsSnapshot,
               snapshot.tabID == currentTabID,
               sessions[snapshot.tabID] === session
            {
                w25ApplyBindingsSnapshot(snapshot)
            }
            syncTranscriptUIState()
        }
    }

    func reconnectClaudeNativeSessionIfNeeded(_ session: TabSession) async {
        let host = runtimeHost
        let outcome = await host.w25ReconnectClaudeNativeSessionIfNeeded(
            session,
            baseRevision: activeTranscriptPresentation.revision,
            restorationStore: transcriptRestoration
        )
        guard outcome.recoveredFailure, ObjectIdentifier(runtimeHost) == ObjectIdentifier(host) else { return }
        if let snapshot = outcome.bindingsSnapshot {
            w25ApplyUpdateBindingsSnapshot(snapshot, rebuildsTranscript: true)
        }
        requestUIRefresh(tabID: outcome.tabID, urgent: true)
    }

    private func w25ResumeQueuedEnsureSessionReady(
        tabID: UUID,
        id: UUID,
        visibleWorkspaceID: UUID?,
        reconnectActiveProviders: Bool,
        intent: UUID?
    ) async {
        guard !hasPreparedForWindowClose,
              workspaceManager?.activeWorkspaceID == visibleWorkspaceID,
              workspaceManager?.activeAgentSessionID(forTabID: tabID) == id
        else { return }
        _ = await ensureSessionReady(
            tabID: tabID,
            reconnectActiveProviders: reconnectActiveProviders,
            visitIntent: intent,
            expectedWorkspaceID: visibleWorkspaceID
        )
    }

    /// Ensures a session exists for the given tab ID and loads any persisted state.
    /// Used by MCP tool handlers to ensure session is ready before accessing it.
    func ensureSessionReady(
        tabID: UUID, reconnectActiveProviders: Bool = false, visitIntent: UUID? = nil, expectedWorkspaceID: UUID? = nil
    ) async -> TabSession {
        let activation = sessionIndexStore.latestSessionIndexOwner
        let requestedWorkspaceID = expectedWorkspaceID ?? activeWorkspaceIDForSessionIndexOwnership
        func requestedTabIsCurrent() -> Bool {
            guard requestedWorkspaceID == activeWorkspaceIDForSessionIndexOwnership,
                  sessionIndexStore.latestSessionIndexOwner == activation else { return false }
            guard canonicalWorkspaceHostPreparation != nil else { return true }
            // A stale tab from the previous workspace must not be materialized by the new host.
            return workspaceManager?.activeWorkspace?.composeTabs.contains { $0.id == tabID } == true
        }
        guard requestedTabIsCurrent() else {
            return await runtimeHost.w25MakeUnadmittedSession(tabID: tabID)
        }
        // A failed join must not materialize a writer in the departing or successor host.
        if isAwaitingWorkspaceAdoption, await !awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: requestedWorkspaceID) {
            return await runtimeHost.w25MakeUnadmittedSession(tabID: tabID)
        }
        let host = runtimeHost
        func activationIsCurrent() -> Bool {
            !Task.isCancelled && !isAwaitingWorkspaceAdoption && !hasPreparedForWindowClose && !hasDetachedClosingPresentation
                && requestedTabIsCurrent() && runtimeHost === host
        }
        guard activationIsCurrent() else {
            return await host.w25MakeUnadmittedSession(tabID: tabID)
        }
        let owners = preparedSessionRuntimes
        let visibleSessionID = workspaceManager?.activeAgentSessionID(forTabID: tabID)
        let visibleWorkspaceID = workspaceManager?.activeWorkspaceID
        // Readiness can carry an explicit visit, but a passive tool probe cannot supersede one.
        let intent = visitIntent
        func visitIsCurrent() async -> Bool {
            guard let intent else { return true }
            guard let visibleSessionID,
                  workspaceManager?.activeWorkspaceID == visibleWorkspaceID,
                  workspaceManager?.activeAgentSessionID(forTabID: tabID) == visibleSessionID
            else { return false }
            return await host.w25PreparedVisitIsCurrent(sessionID: visibleSessionID, intent: intent, owners: owners)
        }
        guard await visitIsCurrent() else { return await session(for: tabID) }
        if let visibleSessionID {
            let visitOutcome = await host.w25PreparedVisitClaimAndRelease(
                sessionID: visibleSessionID,
                intent: intent,
                requiresIntent: true,
                owners: owners,
                onQueueResume: { [weak self] in
                    await self?.w25ResumeQueuedEnsureSessionReady(
                        tabID: tabID,
                        id: visibleSessionID,
                        visibleWorkspaceID: visibleWorkspaceID,
                        reconnectActiveProviders: reconnectActiveProviders,
                        intent: intent
                    )
                }
            )
            switch visitOutcome {
            case .noPreparedRuntime, .released:
                break
            case .claimRejected, .queuedForRetry:
                return await session(for: tabID)
            }
        }
        guard activationIsCurrent(), await visitIsCurrent() else {
            return await host.w25MakeUnadmittedSession(tabID: tabID)
        }
        let session = await session(for: tabID)

        // Load persisted session if we haven't already.
        let preLoadState = await host.w25EnsureSessionPostLoadState(
            session: session,
            reconnectActiveProviders: reconnectActiveProviders
        )
        if preLoadState.needsLoad {
            await loadSessionFromDisk(for: session)
        }

        guard activationIsCurrent(), await visitIsCurrent(), sessions[tabID] === session else {
            return await host.w25MakeUnadmittedSession(tabID: tabID)
        }
        // Apply to bindings if this is the active tab
        if tabID == currentTabID {
            await applySessionToBindingsAsync(session)
        }

        let postLoadState = await host.w25EnsureSessionPostLoadState(
            session: session,
            reconnectActiveProviders: reconnectActiveProviders
        )
        if postLoadState.shouldReconnectCodex, sessions[tabID] === session {
            await host.w25ReconnectCodexIfNeeded(session: session)
        }
        if activationIsCurrent(), await visitIsCurrent(), postLoadState.shouldReconnectClaude,
           sessions[tabID] === session
        {
            await reconnectClaudeNativeSessionIfNeeded(session)
        }

        guard activationIsCurrent(), await visitIsCurrent(), sessions[tabID] === session else {
            return await host.w25MakeUnadmittedSession(tabID: tabID)
        }
        return session
    }

    /// The stash has no active writer until restoration. Prepare the transcript before
    /// changing placement and carry that exact read across the two activation passes.
    final class SessionLookup {
        let isCurrent: @MainActor () -> Bool
        fileprivate var preparedStash: AgentSessionHydrationPayload?

        init(isCurrent: @escaping @MainActor () -> Bool) {
            self.isCurrent = isCurrent
        }
    }

    typealias PreparedVisitResume = @MainActor (UUID) async -> Void

    private func w25ResumeQueuedRouteVisit(
        tabID: UUID,
        sessionID: UUID?,
        workspace: WorkspaceModel,
        expectedActivation: SessionIndexOwner?,
        expectedVisibleID: UUID?,
        intent: UUID?,
        resumePreparedVisit: PreparedVisitResume?
    ) async {
        guard !hasPreparedForWindowClose, !hasDetachedClosingPresentation, let intent,
              sessionIndexStore.latestSessionIndexOwner == expectedActivation,
              workspaceManager?.activeWorkspaceID == workspace.id,
              workspaceManager?.activeAgentSessionID(forTabID: tabID) == expectedVisibleID
        else { return }
        if let resumePreparedVisit {
            await resumePreparedVisit(intent)
        } else {
            _ = await activateRoutedAgentSession(
                tabID: tabID,
                sessionID: sessionID,
                workspace: workspace,
                visitIntent: intent
            )
        }
    }

    func activateRoutedAgentSession(
        tabID: UUID,
        sessionID: UUID?,
        workspace: WorkspaceModel,
        workspaceLink: Bool = false,
        restoringStashedCarrier: Bool = false,
        visitIntent: UUID? = nil,
        lookup: SessionLookup? = nil,
        trace: WorkspaceRevealTrace? = nil,
        resumePreparedVisit: PreparedVisitResume? = nil
    ) async -> AgentRouteSessionActivationResult {
        let owners = preparedSessionRuntimes
        let qualifiesForVisit = !workspaceLink
        let visitSessionID = sessionID ?? workspaceManager?.activeAgentSessionID(forTabID: tabID, inWorkspaceID: workspace.id)
        let intent: UUID? = if qualifiesForVisit {
            if let visitIntent {
                visitIntent
            } else if let visitSessionID {
                await runtimeHost.w25PreparedVisitBeginIntent(sessionID: visitSessionID, owners: owners)
            } else {
                nil
            }
        } else {
            nil
        }
        func visitIsCurrent() async -> Bool {
            guard qualifiesForVisit, let visitSessionID else { return true }
            return await runtimeHost.w25PreparedVisitIsCurrent(sessionID: visitSessionID, intent: intent, owners: owners)
        }
        if let adoption = workspaceAdoption, adoption.result == nil,
           await !awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
        {
            return .blockedByActiveDifferentSession
        }
        guard await visitIsCurrent() else { return .blockedByActiveDifferentSession }
        if workspaceLink, let sessionID,
           await runtimeHost.w25PreparedVisitHasRuntime(sessionID: sessionID, owners: owners)
        {
            return .blockedByActiveDifferentSession
        }
        if qualifiesForVisit, let visitSessionID {
            let expectedVisibleID = workspaceManager?.activeAgentSessionID(forTabID: tabID)
            let expectedActivation = sessionIndexStore.latestSessionIndexOwner
            let visitOutcome = await runtimeHost.w25PreparedVisitClaimAndRelease(
                sessionID: visitSessionID,
                intent: intent,
                requiresIntent: false,
                owners: owners,
                onQueueResume: { [weak self] in
                    await self?.w25ResumeQueuedRouteVisit(
                        tabID: tabID,
                        sessionID: sessionID,
                        workspace: workspace,
                        expectedActivation: expectedActivation,
                        expectedVisibleID: expectedVisibleID,
                        intent: intent,
                        resumePreparedVisit: resumePreparedVisit
                    )
                }
            )
            switch visitOutcome {
            case .noPreparedRuntime, .released:
                break
            case .claimRejected, .queuedForRetry:
                return .blockedByActiveDifferentSession
            }
        }
        guard await visitIsCurrent() else { return .blockedByActiveDifferentSession }
        if qualifiesForVisit, canonicalWorkspaceHostPreparation != nil, isAwaitingWorkspaceAdoption,
           workspaceAdoptionState.destructiveOwner == nil, queuedWorkspaceSwitchOwner == nil,
           workspaceManager?.activeWorkspaceID == workspace.id,
           !hasPreparedForWindowClose, !hasDetachedClosingPresentation
        {
            // The initial activation could not adopt while an exact drain owned the writer.
            // The same explicit visit may now install the new host after durable release.
            await handleWorkspaceSwitch(workspace)
            guard await visitIsCurrent(), !isAwaitingWorkspaceAdoption, !hasDetachedClosingPresentation,
                  !hasPreparedForWindowClose, workspaceManager?.activeWorkspaceID == workspace.id
            else { return .blockedByActiveDifferentSession }
        }
        let routeOwner = sessionIndexStore.latestSessionIndexOwner
        let routeHost = runtimeHost
        func routeActivationIsCurrent(requiresActiveCarrier: Bool = true) -> Bool {
            lookup?.isCurrent() != false && !Task.isCancelled && !isAwaitingWorkspaceAdoption && !hasPreparedForWindowClose && !hasDetachedClosingPresentation
                && workspaceManager?.activeWorkspaceID == workspace.id && workspaceManager?.isSwitchingWorkspace == false
                && sessionIndexStore.latestSessionIndexOwner == routeOwner && runtimeHost === routeHost
                && (
                    !requiresActiveCarrier || canonicalWorkspaceHostPreparation == nil
                        || workspaceManager?.activeWorkspace?.composeTabs.contains { $0.id == tabID } == true
                )
        }
        if restoringStashedCarrier, canonicalWorkspaceHostPreparation != nil, let sessionID {
            /// The router restores this carrier only after the old writer settles. This first
            /// check reads the durable binding but does not install a session in the active host.
            func stashedCarrierIsCurrent() async -> Bool {
                guard routeActivationIsCurrent(requiresActiveCarrier: false),
                      await visitIsCurrent(),
                      let current = workspaceManager?.activeWorkspace,
                      current.customStoragePath == workspace.customStoragePath,
                      !current.composeTabs.contains(where: { $0.id == tabID }),
                      current.stashedTabs.filter({ $0.tab.id == tabID }).map(\.tab.activeAgentSessionID) == [sessionID]
                else { return false }
                return await routeHost.w25CheckStashedCarrierRuntimeEligibility(
                    sessionID: sessionID,
                    workspaceID: workspace.id,
                    owners: owners
                )
            }
            guard await stashedCarrierIsCurrent() else { return .blockedByActiveDifferentSession }
            let saved: AgentSession
            if let lookup {
                let request = AgentSessionHydrationRequest(
                    workspace: workspace, tabID: tabID, sessionID: sessionID,
                    resolvedDisplayName: resolvedSessionDisplayName(for: tabID), hasPendingQuestionUI: false,
                    isCompressedHistoryRevealed: false, initialPerformanceSnapshot: .empty
                )
                trace?.mark(.hydrationStart)
                let prepared = try? await dataService.preparePersistedHydration(request)
                trace?.mark(.hydrationEnd)
                guard let prepared, prepared.sourceWorkspaceID == workspace.id, prepared.sessionID == sessionID else { return .sessionNotFound }
                saved = prepared.persistedSession
                lookup.preparedStash = prepared
            } else {
                guard let stored = try? await dataService.loadAgentSession(id: sessionID, for: workspace) else { return .sessionNotFound }
                saved = stored
            }
            guard saved.id == sessionID else { return .sessionNotFound }
            guard await stashedCarrierIsCurrent() else { return .blockedByActiveDifferentSession }
            if let storedWorkspaceID = saved.workspaceID, storedWorkspaceID != workspace.id { return .sessionWorkspaceMismatch }
            if let storedTabID = saved.composeTabID, storedTabID != tabID { return .sessionTabMismatch }
            return .ready
        }
        guard routeActivationIsCurrent() else { return .blockedByActiveDifferentSession }
        guard let sessionID else {
            guard !workspaceLink else { return .sessionNotFound }
            let session = await ensureSessionReady(
                tabID: tabID, reconnectActiveProviders: true, visitIntent: intent, expectedWorkspaceID: workspace.id
            )
            guard await visitIsCurrent() else { return .blockedByActiveDifferentSession }
            return await routeHost.w25CheckSessionReadyNoID(tabID: tabID, session: session)
                ? .ready : .sessionNotFound
        }

        let fallbackWorkspaceSessionID = workspaceManager?.activeAgentSessionID(forTabID: tabID, inWorkspaceID: workspace.id)
        let existingCheck = await routeHost.w25CheckRouteExistingSession(
            tabID: tabID,
            sessionID: sessionID,
            workspaceLink: workspaceLink,
            fallbackWorkspaceSessionID: fallbackWorkspaceSessionID,
            owners: owners
        )
        switch existingCheck {
        case let .finishWorkspaceLink(ready):
            guard ready else { return .blockedByActiveDifferentSession }
            if tabID == currentTabID, let session = sessions[tabID] {
                applySessionToBindings(session)
            }
            return .ready
        case .ensureExistingReady:
            let session = await ensureSessionReady(
                tabID: tabID, reconnectActiveProviders: true, visitIntent: intent, expectedWorkspaceID: workspace.id
            )
            guard await visitIsCurrent() else { return .blockedByActiveDifferentSession }
            return await routeHost.w25CheckRouteBoundReady(
                tabID: tabID,
                session: session,
                sessionID: sessionID,
                owners: owners,
                requireNoPreparedRuntime: false
            ) ? .ready : .sessionNotFound
        case .blockedByActiveRun:
            return .blockedByActiveDifferentSession
        case .proceedToRebind:
            break
        }

        let session = await session(for: tabID)
        let beginResult = await routeHost.w25BeginRouteBindingTransition(
            session: session,
            tabID: tabID,
            workspaceID: workspace.id
        )
        guard case let .started(
            previousReadiness,
            transitionGeneration,
            transitionToken,
            membership,
            hasPendingQuestionUI,
            isCompressedHistoryRevealed,
            initialPerformanceSnapshot
        ) = beginResult.status else { return .blockedByActiveDifferentSession }

        func executeTransition() async -> AgentRouteSessionActivationResult {
            guard routeActivationIsCurrent(), await visitIsCurrent(), sessions[tabID] === session else {
                return .blockedByActiveDifferentSession
            }
            let hydrationRequest = AgentSessionHydrationRequest(
                workspace: workspace,
                tabID: tabID,
                sessionID: sessionID,
                resolvedDisplayName: resolvedSessionDisplayName(for: tabID),
                hasPendingQuestionUI: hasPendingQuestionUI,
                isCompressedHistoryRevealed: isCompressedHistoryRevealed,
                initialPerformanceSnapshot: initialPerformanceSnapshot
            )

            let payload: AgentSessionHydrationPayload
            #if DEBUG
                let routePrepareStartMS = restorePerfRecorder.timestampMSIfEnabled()
            #endif
            do {
                let prepared: AgentSessionHydrationPayload?
                if let stash = lookup?.preparedStash {
                    guard workspaceManager?.activeAgentSessionID(forTabID: tabID) == sessionID else { return .sessionTabMismatch }
                    prepared = stash
                } else {
                    trace?.mark(.hydrationStart)
                    defer { trace?.mark(.hydrationEnd) }
                    prepared = try await dataService.preparePersistedHydration(hydrationRequest)
                }
                guard let preparedPayload = prepared else {
                    #if DEBUG
                        restorePerfRecorder.event(
                            "agentSessionHydration.routeActivationPrepare",
                            fields: [
                                "windowID": "\(windowID)",
                                "tabID": restorePerfRecorder.shortID(tabID),
                                "sessionID": restorePerfRecorder.shortID(sessionID),
                                "outcome": "notFound",
                                "duration": routePrepareStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                            ]
                        )
                    #endif
                    return .sessionNotFound
                }
                #if DEBUG
                    restorePerfRecorder.event(
                        "agentSessionHydration.routeActivationPrepare",
                        fields: [
                            "windowID": "\(windowID)",
                            "tabID": restorePerfRecorder.shortID(tabID),
                            "sessionID": restorePerfRecorder.shortID(sessionID),
                            "outcome": "payload",
                            "duration": routePrepareStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                        ]
                    )
                #endif
                payload = preparedPayload
            } catch {
                #if DEBUG
                    restorePerfRecorder.event(
                        "agentSessionHydration.routeActivationPrepare",
                        fields: [
                            "windowID": "\(windowID)",
                            "tabID": restorePerfRecorder.shortID(tabID),
                            "sessionID": restorePerfRecorder.shortID(sessionID),
                            "outcome": "error",
                            "duration": routePrepareStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured",
                            "error": String(describing: error)
                        ]
                    )
                #endif
                return .sessionNotFound
            }

            guard routeActivationIsCurrent(), await visitIsCurrent(), payload.sessionID == sessionID,
                  await routeHost.w25_persistentBindingTransitionIsCurrent(transitionToken)
            else {
                return .sessionNotFound
            }

            let persistedSession = payload.persistedSession
            if workspaceLink {
                guard await !routeHost.w25PreparedVisitHasRuntime(sessionID: sessionID, owners: owners) else {
                    return .blockedByActiveDifferentSession
                }
                guard !Task.isCancelled, !hasPreparedForWindowClose, workspaceManager?.activeWorkspaceID == workspace.id,
                      workspaceManager?.isSwitchingWorkspace == false else { return .sessionNotFound }
                if fallbackWorkspaceSessionID != sessionID,
                   persistedSession.workspaceID == nil || persistedSession.composeTabID == nil
                {
                    return .sessionNotFound
                }
            }
            if let persistedWorkspaceID = persistedSession.workspaceID,
               persistedWorkspaceID != workspace.id
            {
                return .sessionWorkspaceMismatch
            }
            if let persistedTabID = persistedSession.composeTabID,
               persistedTabID != tabID
            {
                return .sessionTabMismatch
            }

            do {
                _ = try await rebindPersistentSession(
                    sessionID,
                    to: session,
                    expectedTransition: transitionToken,
                    requiresHydration: true,
                    workspaceLink: workspaceLink,
                    visitIntent: intent,
                    bindingCommitIsCurrent: lookup?.isCurrent
                )
            } catch PersistentBindingMutationError.blockedByOwnership {
                return .blockedByActiveDifferentSession
            } catch {
                return .sessionNotFound
            }

            guard routeActivationIsCurrent(), await visitIsCurrent() else { return .blockedByActiveDifferentSession }
            ui.transcript.clearDisclosureChoices(for: tabID)
            let commitResult = await routeHost.w25CompleteRouteActivationHydration(
                session: session,
                payload: payload,
                tabID: tabID,
                sessionID: sessionID,
                workspaceLink: workspaceLink,
                transitionGeneration: transitionGeneration,
                transitionToken: transitionToken,
                availability: agentAvailabilityContext,
                codexDynamicModels: codexDynamicModels,
                indexedPlacement: ownerValidatedSessionIndex[payload.sessionID],
                availableWorkflows: workflowStore.allWorkflows,
                owner: currentPaneOwner,
                restorationStore: transcriptRestoration,
                owners: owners,
                baseRevision: activeTranscriptPresentation.revision
            )
            if let snapshot = commitResult.bindingsSnapshot, !cacheCurrentBindings(snapshot) {
                return .blockedByActiveDifferentSession
            }
            switch commitResult.status {
            case .blockedByPreparedRuntime:
                return .blockedByActiveDifferentSession
            case .failed:
                return .sessionNotFound
            case let .committed(routeAttempt, finishWorkspaceLinkReady):
                ui.statusPills.cacheRestorationRecord(
                    .init(scope: routeAttempt.scope, phase: .settled(routeAttempt, .payloadApplied)),
                    for: tabID
                )
                syncTranscriptUIState()
                if workspaceLink {
                    guard finishWorkspaceLinkReady else { return .sessionNotFound }
                    if tabID == currentTabID, let snapshot = commitResult.bindingsSnapshot {
                        w25ApplyBindingsSnapshot(snapshot)
                    }
                    return .ready
                }
                let hydrated = await ensureSessionReady(tabID: tabID, reconnectActiveProviders: true, visitIntent: intent)
                guard await visitIsCurrent() else { return .blockedByActiveDifferentSession }
                return await routeHost.w25CheckRouteBoundReady(
                    tabID: tabID,
                    session: hydrated,
                    sessionID: sessionID,
                    owners: owners,
                    requireNoPreparedRuntime: false
                ) ? .ready : .sessionNotFound
            }
        }

        let activationResult = await executeTransition()
        await routeHost.w25FinishRouteBindingTransition(
            session: session,
            generation: transitionGeneration,
            previousReadiness: previousReadiness,
            transitionToken: transitionToken,
            membership: membership,
            workspaceMatches: workspaceManager?.activeWorkspaceID == workspace.id,
            carrierSessionID: workspaceManager?.activeAgentSessionID(forTabID: tabID, inWorkspaceID: workspace.id)
        )
        return activationResult
    }
}
