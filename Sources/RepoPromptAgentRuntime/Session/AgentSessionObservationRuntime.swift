import Foundation
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

package enum AgentSourceItemsMutation {
    case append(index: Int, itemKind: AgentChatItemKind)
    case replace(index: Int, previousKind: AgentChatItemKind, currentKind: AgentChatItemKind)
    case mutate(index: Int, itemKind: AgentChatItemKind)
    case remove(index: Int, itemKind: AgentChatItemKind)
    case replaceAll
    case structural
    case metadataRange(ClosedRange<Int>)

    package var changedIndexRange: ClosedRange<Int>? {
        switch self {
        case let .append(index, _),
             let .replace(index, _, _),
             let .mutate(index, _),
             let .remove(index, _):
            index ... index
        case let .metadataRange(range):
            range
        case .replaceAll, .structural:
            nil
        }
    }

    package var touchesUserItem: Bool {
        switch self {
        case let .append(_, itemKind),
             let .mutate(_, itemKind),
             let .remove(_, itemKind):
            itemKind == .user
        case let .replace(_, previousKind, currentKind):
            previousKind == .user || currentKind == .user
        case .metadataRange:
            false
        case .replaceAll, .structural:
            true
        }
    }

    package var isStructural: Bool {
        switch self {
        case .remove, .replaceAll, .structural:
            true
        case .append, .replace, .mutate, .metadataRange:
            false
        }
    }
}

package struct AgentPendingSourceItemsMutationSummary: Equatable {
    package var earliestChangedIndex: Int
    package var latestChangedIndex: Int
    package var containsRemoval: Bool
    package var containsReplaceAll: Bool
    package var containsUserMutation: Bool
    package var containsStructuralMutation: Bool

    package init(_ mutation: AgentSourceItemsMutation) {
        let changedRange = mutation.changedIndexRange
        earliestChangedIndex = changedRange?.lowerBound ?? 0
        latestChangedIndex = changedRange?.upperBound ?? Int.max
        containsRemoval = {
            if case .remove = mutation { return true }
            return false
        }()
        containsReplaceAll = {
            if case .replaceAll = mutation { return true }
            return false
        }()
        containsUserMutation = mutation.touchesUserItem
        containsStructuralMutation = mutation.isStructural
    }

    package mutating func merge(_ mutation: AgentSourceItemsMutation) {
        if let changedRange = mutation.changedIndexRange {
            earliestChangedIndex = min(earliestChangedIndex, changedRange.lowerBound)
            latestChangedIndex = max(latestChangedIndex, changedRange.upperBound)
        } else {
            earliestChangedIndex = 0
            latestChangedIndex = Int.max
        }
        if case .remove = mutation {
            containsRemoval = true
        }
        if case .replaceAll = mutation {
            containsReplaceAll = true
        }
        containsUserMutation = containsUserMutation || mutation.touchesUserItem
        containsStructuralMutation = containsStructuralMutation || mutation.isStructural
    }

    static func adding(_ mutation: AgentSourceItemsMutation, to summary: Self?) -> Self {
        guard var summary else { return Self(mutation) }
        summary.merge(mutation)
        return summary
    }

    package var allowsIncrementalFinalTurnRebuild: Bool {
        !containsRemoval
            && !containsReplaceAll
            && !containsUserMutation
            && !containsStructuralMutation
    }
}

/// Owns source/run observation and coalesced transcript work. Optional presentation is not a
/// prerequisite for persistence or control publication. Existing session and save owners retain
/// their lifecycle, binding, restoration and durable-effect authority.
@MainActor
package final class AgentSessionObservationRuntime {
    private weak var scope: AgentSessionRuntimeStore.Scope?
    package var coalescesDerivedRefresh: () -> Bool = { true }

    private struct RunningRebuild {
        let build: Task<AgentSessionTranscriptRefreshRuntime.RebuildOutput, Never>
        /// What changed since the build copied its inputs.
        var changes: AgentPendingSourceItemsMutationSummary?
    }

    /// One entry per chat whose transcript is being rebuilt, or is about to be rebuilt again.
    private var runningRebuilds: [ObjectIdentifier: RunningRebuild] = [:]

    package init(scope: AgentSessionRuntimeStore.Scope) {
        self.scope = scope
        scope.presentation.onTranscriptObserverAttached = { [weak self] session in
            self?.scheduleDetachedQuietDisplayRefreshIfNeeded(for: session)
        }
    }

    package func install(on session: AgentTabSession) {
        session.onSourceItemsChanged = { [self] session, mutation in
            guard let scope, scope.sessions[session.tabID] === session, !scope.hasReleasedWriterClaims else { return }
            // Source mutations never release a restoration baseline. Durability starts from the
            // canonical source itself, not from a subsequent presentation refresh.
            scope.persistence.scheduleSave(for: session)
            scheduleDerivedTranscriptRefresh(for: session, reason: .liveMutation, mutation: mutation)
        }
        session.onQuietDisplayMaskChanged = { [self] session in
            scheduleDetachedQuietDisplayRefreshIfNeeded(for: session)
            scope?.presentation.requestUIRefresh(for: session, scope: .transcriptRuntime)
        }
        session.onTerminalCommitSettled = { [self] session in
            scheduleDetachedQuietDisplayRefreshIfNeeded(for: session)
            scope?.presentation.transcriptSnapshotChanged(session)
        }
        session.onOverseerActivationRetired = { [self] session, retired in
            // Notify the existing discovery owner synchronously for the retired identity.
            // Only presentation is deferred past the enclosing binding/provenance mutation.
            AgentSessionLinkInvalidationSink.overseerActivationRetired?(retired.endpoint.sessionID)
            scheduleOversightPresentation(for: session)
        }
        session.onBindingTransitionSettled = { [self] session in
            scheduleOversightPresentation(for: session)
        }
        session.onRunStateChanged = { [self] session in
            guard let scope else { return }
            if !session.runState.isActive {
                _ = scope.turnTiming.completeNextAgentTurnRuntimeFooterIfNeeded(for: session, endedAt: Date())
            }
            if scope.sessions[session.tabID] === session, !scope.hasReleasedWriterClaims,
               session.hasLoadedPersistedState, session.runState != .idle,
               scope.persistence.composition?.isSuppressed() == false,
               scope.persistence.composition?.isRestoringConfiguration() == false
            {
                session.isDirty = true
                scope.persistence.scheduleSave(for: session)
            }
            scope.presentation.runStateChanged(session)
        }
        session.onSteerWhenReady = { [self] session in
            scope?.presentation.steerWhenReady(session)
        }
        scope?.appHooks.installSessionStateObservation(session)
    }

    /// Derived projections may follow an unbound local draft, but a persistent session must
    /// belong to this scope's unique writer. Sidebar projections never elect that writer.
    /// The loaded-state exception preserves cancelled local source-drift presentation only.
    package func canSynchronizeDerivedTranscript(
        for session: AgentTabSession,
        requiringLoadedPersistedState: Bool = true
    ) -> Bool {
        guard let scope, scope.sessions[session.tabID] === session,
              !scope.hasReleasedWriterClaims, !session.bindingTransitionInProgress,
              session.hasLoadedPersistedState || !requiringLoadedPersistedState
        else { return false }
        guard let sessionID = session.activeAgentSessionID else { return true }
        guard case let .unique(writer) = scope.resolveWriter(sessionID: sessionID),
              writer.scope === scope, writer.session === session else { return false }
        return writer.isCurrent
    }

    /// The terminal barrier invokes this after settling attempt state and before capturing its
    /// publication revision. Use the originating writer, not new-command admission: retirement
    /// must still finish an accepted turn. Optional presentation cleanup cannot replace that writer.
    package func prepareTerminalPublication(for session: AgentTabSession) {
        guard let scope, let sessionID = session.activeAgentSessionID,
              case let .unique(writer) = scope.resolveWriter(sessionID: sessionID),
              writer.scope === scope, writer.session === session else { return }
        if session.runState == .failed || session.runState == .cancelled
            || (session.selectedAgent.acpProviderID != nil && session.acpController == nil)
        {
            scope.drafts.recoverFileQueue(session, message: "Recovered queued messages after the run ended")
            guard writer.isCurrent else { return }
        }
        scope.presentation.prepareTerminalPublication(session)
        guard writer.isCurrent else { return }
        scope.presentation.withActiveUISyncSuppressed {
            catchUpDerivedTranscriptIfNeeded(for: session, reason: .liveMutation, publishPresentation: false)
        }
    }

    @discardableResult
    package func catchUpDerivedTranscriptIfNeeded(
        for session: AgentTabSession,
        reason: AgentDerivedTranscriptRefreshReason,
        validateProjectionIntegrity: Bool = false,
        publishPresentation: Bool = true
    ) -> Bool {
        guard canSynchronizeDerivedTranscript(for: session) else { return false }
        guard !session.items.isEmpty || !session.transcript.turns.isEmpty else { return false }
        let protection = AgentSessionTranscriptRefreshRuntime.transcriptProjectionProtection(for: session, transcript: session.transcript)
        let canReuse = AgentSessionTranscriptRefreshRuntime.canReuseDerivedTranscriptForSave(for: session, projectionProtection: protection)
        let projectionLooksStale = validateProjectionIntegrity && canReuse && derivedTranscriptProjectionLooksStale(for: session)
        guard !canReuse || projectionLooksStale else { return false }
        // Opening a chat checks integrity and ending a turn does not publish. Both need the result
        // now. Other screen updates keep the last applied transcript while a rebuild is running;
        // applying its result publishes the new one.
        let needsResultNow = validateProjectionIntegrity || !publishPresentation
        if !needsResultNow, session.derivedTranscriptRefreshTask != nil,
           runningRebuilds[ObjectIdentifier(session)] != nil
        {
            return false
        }
        session.derivedTranscriptRefreshGeneration &+= 1
        session.derivedTranscriptRefreshTask?.cancel()
        session.derivedTranscriptRefreshTask = nil
        let scheduledReason = session.pendingDerivedTranscriptRefreshReason ?? reason
        session.pendingDerivedTranscriptRefreshReason = nil
        AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session, reason: scheduledReason)
        if publishPresentation { scope?.presentation.derivedTranscriptChanged(session) }
        return true
    }

    private func derivedTranscriptProjectionLooksStale(for session: AgentTabSession) -> Bool {
        guard !session.transcript.turns.isEmpty else { return false }
        let expectedCounts = AgentTranscriptProjectionBuilder.projectionCounts(for: session.transcript)
        if session.transcriptProjectionCounts != expectedCounts { return true }
        let presentedWorkingCount = AgentTranscriptProjectionBuilder.presentedItemCount(
            for: session.workingTranscriptProjection.workingBlocks
        )
        let presentedVisibleCount = AgentTranscriptProjectionBuilder.presentedItemCount(
            for: session.transcriptProjection.archivedBlocks
        ) + AgentTranscriptProjectionBuilder.presentedItemCount(
            for: session.transcriptProjection.workingBlocks
        )
        return max(presentedVisibleCount, presentedWorkingCount) < expectedCounts.defaultPresentedRowCount
    }

    private func scheduleOversightPresentation(for session: AgentTabSession) {
        Task { @MainActor [weak self, weak session] in
            guard let self, let session, let scope, scope.sessions[session.tabID] === session else { return }
            scope.presentation.oversightBindingChanged(session)
        }
    }

    private func refreshDerivedTranscriptState(for session: AgentTabSession, reason: AgentDerivedTranscriptRefreshReason) {
        AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session, reason: reason)
        scope?.presentation.derivedTranscriptChanged(session)
    }

    private func scheduleDetachedQuietDisplayRefreshIfNeeded(for session: AgentTabSession) {
        guard let scope, scope.sessions[session.tabID] === session, !scope.hasReleasedWriterClaims,
              !session.terminalCommitInProgress, session.derivedTranscriptSyncState == nil,
              !session.items.isEmpty || !session.transcript.turns.isEmpty,
              !scope.presentation.isActivelyPresenting(session),
              scope.presentation.hasTranscriptObserver(for: session) else { return }
        session.pendingDerivedTranscriptRefreshReason = .liveMutation
        session.derivedTranscriptRefreshGeneration &+= 1
        let scheduledGeneration = session.derivedTranscriptRefreshGeneration
        session.derivedTranscriptRefreshTask?.cancel()
        session.pendingDerivedTranscriptRefreshUsesLiveOutputDelay = false
        session.derivedTranscriptRefreshTask = Task { [self, scope, session] in
            defer {
                if session.derivedTranscriptRefreshGeneration == scheduledGeneration {
                    session.derivedTranscriptRefreshTask = nil
                }
            }
            guard !Task.isCancelled else { return }
            guard scope.sessions[session.tabID] === session, !scope.hasReleasedWriterClaims else { return }
            guard session.derivedTranscriptRefreshGeneration == scheduledGeneration else { return }
            guard !session.terminalCommitInProgress, session.derivedTranscriptSyncState == nil else { return }
            let scheduledReason = session.pendingDerivedTranscriptRefreshReason ?? .liveMutation
            session.pendingDerivedTranscriptRefreshReason = nil
            session.derivedTranscriptRefreshTask = nil
            refreshDerivedTranscriptState(for: session, reason: scheduledReason)
        }
    }

    private func scheduleDerivedTranscriptRefresh(
        for session: AgentTabSession,
        reason: AgentDerivedTranscriptRefreshReason,
        mutation: AgentSourceItemsMutation? = nil
    ) {
        guard let owner = scope else { return }
        let scheduleSignpost = EditFlowPerf.begin(
            EditFlowPerf.Stage.Transcript.scheduleRefresh,
            EditFlowPerf.Dimensions(
                status: reason.rawValue,
                sourceItemCount: session.items.count
            )
        )
        if reason == .liveMutation, let mutation {
            session.pendingSourceItemsMutationSummary = .adding(mutation, to: session.pendingSourceItemsMutationSummary)
            let key = ObjectIdentifier(session)
            if let running = runningRebuilds[key] {
                runningRebuilds[key]?.changes = .adding(mutation, to: running.changes)
            }
        } else if reason != .liveMutation {
            session.pendingSourceItemsMutationSummary = nil
        }
        #if DEBUG || EDIT_FLOW_PERF
            session.transcriptPerformanceSnapshot.refreshRequestCount += 1
        #endif

        if session.terminalCommitInProgress, case .metadataRange? = mutation {
            EditFlowPerf.end(
                EditFlowPerf.Stage.Transcript.scheduleRefresh,
                scheduleSignpost,
                EditFlowPerf.Dimensions(status: reason.rawValue, outcome: "terminal-metadata-fold")
            )
            session.pendingDerivedTranscriptRefreshReason = .liveMutation
            return
        }

        guard reason == .liveMutation, coalescesDerivedRefresh() else {
            EditFlowPerf.end(
                EditFlowPerf.Stage.Transcript.scheduleRefresh,
                scheduleSignpost,
                EditFlowPerf.Dimensions(status: reason.rawValue, outcome: "immediate")
            )
            session.pendingDerivedTranscriptRefreshReason = nil
            session.derivedTranscriptRefreshGeneration &+= 1
            session.derivedTranscriptRefreshTask?.cancel()
            session.derivedTranscriptRefreshTask = nil
            #if DEBUG || EDIT_FLOW_PERF
                session.transcriptPerformanceSnapshot.refreshImmediateCount += 1
            #endif
            refreshDerivedTranscriptState(for: session, reason: reason)
            return
        }

        let delayed = delaysForBackground(session, owner: owner)
        let promotesQueuedRefresh = session.pendingDerivedTranscriptRefreshUsesLiveOutputDelay && !delayed
        if session.derivedTranscriptRefreshTask != nil, !promotesQueuedRefresh {
            EditFlowPerf.end(
                EditFlowPerf.Stage.Transcript.scheduleRefresh,
                scheduleSignpost,
                EditFlowPerf.Dimensions(status: reason.rawValue, outcome: "coalesced")
            )
            #if DEBUG || EDIT_FLOW_PERF
                session.transcriptPerformanceSnapshot.refreshCoalescedCount += 1
            #endif
            session.pendingDerivedTranscriptRefreshReason = .liveMutation
            return
        }

        EditFlowPerf.end(
            EditFlowPerf.Stage.Transcript.scheduleRefresh,
            scheduleSignpost,
            EditFlowPerf.Dimensions(status: reason.rawValue, outcome: "scheduled")
        )
        startRefreshTask(for: session, owner: owner, delayed: delayed)
    }

    /// Only coalesce background updates behind a delay while the current provider run is streaming.
    /// Idle consumers such as routine check-ins should not wait for a completed turn.
    private func delaysForBackground(_ session: AgentTabSession, owner: AgentSessionRuntimeStore.Scope) -> Bool {
        session.runState == .running
            && session.activeRunOwnership.map { session.isCurrentRunAttemptForCurrentBinding($0) } == true
            && session.pendingSourceItemsMutationSummary?.allowsIncrementalFinalTurnRebuild == true
            && owner.persistence.presentation?.isActivelyPresenting(session) == false
    }

    private func startRefreshTask(
        for session: AgentTabSession,
        owner: AgentSessionRuntimeStore.Scope,
        delayed: Bool
    ) {
        session.pendingDerivedTranscriptRefreshReason = .liveMutation
        session.derivedTranscriptRefreshGeneration &+= 1
        let generation = session.derivedTranscriptRefreshGeneration
        session.derivedTranscriptRefreshTask?.cancel()
        session.pendingDerivedTranscriptRefreshUsesLiveOutputDelay = delayed
        session.derivedTranscriptRefreshTask = Task { @MainActor [self, owner, session] in
            defer {
                if session.derivedTranscriptRefreshGeneration == generation {
                    session.derivedTranscriptRefreshTask = nil
                }
            }
            if delayed {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            await rebuildInBackground(session, owner: owner, generation: generation)
        }
    }

    /// Builds off the main actor and applies the result on it. Until then the session looks like
    /// one whose refresh is scheduled, so the direct path can replace this rebuild at any time.
    private func rebuildInBackground(
        _ session: AgentTabSession,
        owner: AgentSessionRuntimeStore.Scope,
        generation: UInt64
    ) async {
        typealias Refresh = AgentSessionTranscriptRefreshRuntime
        let key = ObjectIdentifier(session)
        func isCurrent() -> Bool {
            !Task.isCancelled && owner.sessions[session.tabID] === session && !owner.hasReleasedWriterClaims
                && session.derivedTranscriptRefreshGeneration == generation
        }
        func finish(_ build: Task<Refresh.RebuildOutput, Never>) {
            if runningRebuilds[key]?.build == build { runningRebuilds[key] = nil }
        }
        // A replaced rebuild cannot stop early. Wait for it, so that a chat never has two.
        if let replaced = runningRebuilds[key]?.build {
            _ = await replaced.value
            finish(replaced)
        }
        guard isCurrent() else { return }
        session.pendingDerivedTranscriptRefreshUsesLiveOutputDelay = false
        let input = Refresh.copyRebuildInput(for: session, reason: .liveMutation)
        let build = Task.detached(priority: .userInitiated) { Refresh.buildTranscript(from: input) }
        runningRebuilds[key] = RunningRebuild(build: build)
        let output = await build.value
        guard isCurrent() else {
            finish(build)
            return
        }

        let changes = runningRebuilds[key]?.changes
        session.derivedTranscriptRefreshTask = nil
        guard Refresh.canApplyRebuild(from: input, newerOutput: changes, to: session) else {
            // Drop the result. A structural change makes the next rebuild a full one.
            session.pendingSourceItemsMutationSummary = .adding(.structural, to: session.pendingSourceItemsMutationSummary)
            startRefreshTask(for: session, owner: owner, delayed: false)
            return
        }
        if changes != nil, output.movesTurnsOutOfFullDetail {
            // Those turns' items must be trimmed in the same step, which newer output prevents.
            // Rebuild directly, because steady output could make every background result late.
            finish(build)
            refreshDerivedTranscriptState(for: session, reason: .liveMutation)
            return
        }
        Refresh.applyRebuild(output, from: input, newerOutput: changes, to: session)
        if changes != nil {
            let delayed = delaysForBackground(session, owner: owner)
            if delayed { finish(build) }
            startRefreshTask(for: session, owner: owner, delayed: delayed)
        } else {
            finish(build)
        }
        owner.presentation.derivedTranscriptChanged(session)
    }
}
