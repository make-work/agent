import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// Immutable snapshot prepared before presenting the Link & Edit editor.
/// Carries the exact live pair state, durable three-slot review, scope locks,
/// and independent Full Access / scope disclosures needed for a single confirmation.
struct AgentSessionLinkPairEditorSnapshot: Equatable {
    let firstEndpoint: DomainAgentSessionLinkEndpointIdentity
    let secondEndpoint: DomainAgentSessionLinkEndpointIdentity
    let firstName: String
    let secondName: String
    let firstLocation: String?
    let secondLocation: String?
    let pairState: DomainAgentSessionLinkPairState
    let pairReview: AgentSessionLinkPairReview?
    let pairAssertions: LinkPairAssertions?
    let wasLinked: Bool
    /// Defaults to `.messages` for both directions when creating a new link.
    let currentFirstToSecond: DomainAgentSessionLinkLevel
    let currentSecondToFirst: DomainAgentSessionLinkLevel
    let firstToSecondScopeID: UUID?
    let secondToFirstScopeID: UUID?
    let isRestricted: Bool
    let hasRedundantMessagesSlot: Bool
    let fullAccessEnabled: Bool
    let independentScopeSummaries: [String]
    let supportingRecordDescriptions: [String]
    let saveBlockerReason: String?
    let persistenceSaveState: String

    var canSave: Bool {
        saveBlockerReason == nil && !isRestricted
    }

    var canUnlink: Bool {
        wasLinked
    }

    var hasUnsavedWarning: Bool {
        persistenceSaveState == "pending" || persistenceSaveState == "failed" || persistenceSaveState == "not_persisted"
    }

    /// Exact live grant references captured when this editor snapshot was prepared.
    var liveGrantReferences: Set<DomainAgentSessionLinkReference> {
        Set(pairState.grants.values.map(\.reference))
    }

    var unlinkConfirmation: AgentSessionLinkPairUnlinkConfirmation {
        AgentSessionLinkPairUnlinkConfirmation(
            firstName: firstName,
            secondName: secondName,
            supportingRecordDescriptions: supportingRecordDescriptions,
            independentScopeSummaries: independentScopeSummaries
        )
    }

    func confirmationSummary(
        firstToSecond: DomainAgentSessionLinkLevel,
        secondToFirst: DomainAgentSessionLinkLevel
    ) -> AgentSessionLinkPairConfirmationSummary {
        AgentSessionLinkPairConfirmationSummary(
            firstName: firstName,
            secondName: secondName,
            firstShortID: AgentMonitorSessionIDFormatter.short(firstEndpoint.sessionID),
            secondShortID: AgentMonitorSessionIDFormatter.short(secondEndpoint.sessionID),
            wasLinked: wasLinked,
            beforeFirstToSecond: wasLinked ? currentFirstToSecond : nil,
            beforeSecondToFirst: wasLinked ? currentSecondToFirst : nil,
            afterFirstToSecond: firstToSecond,
            afterSecondToFirst: secondToFirst,
            firstToSecondScopeID: firstToSecondScopeID,
            secondToFirstScopeID: secondToFirstScopeID,
            fullAccessEnabled: fullAccessEnabled,
            independentScopeSummaries: independentScopeSummaries
        )
    }
}

/// Result of a Link/Save or Unlink whole-pair transaction.
enum AgentSessionLinkPairMutationOutcome: Equatable {
    case applied
    case unchanged
    case stale(refreshed: AgentSessionLinkPairEditorSnapshot?, message: String)
    case failed(message: String)

    var failureMessage: String? {
        switch self {
        case .applied, .unchanged:
            nil
        case let .stale(_, message), let .failed(message):
            message
        }
    }

    var sidebarActionOutcome: AgentSidebarOversightActionOutcome {
        switch self {
        case .applied:
            .changed
        case .unchanged:
            .alreadyInRequestedState
        case let .stale(_, message), let .failed(message):
            .failed(message: message)
        }
    }
}

/// Cohesive owner for preparing, committing, and unlinking directional session link pairs
/// through the existing `DomainAgentSessionLinkAuthority` and `AgentSessionOversightIntentStore`.
@AgentSessionActor
enum AgentSessionLinkPairTransaction {
    #if DEBUG
        /// Deterministic test seam invoked immediately before live pair commit (after seeding)
        /// so tests can inject activation failures or endpoint drift and verify durable consistency.
        static var test_beforeLivePairActivation: (@AgentSessionActor () async -> Void)?
        /// Deterministic test seam invoked immediately after Phase 4's `store.pairReview` await
        /// and before the final `disclosuresStillMatch` check so tests can verify post-store-await
        /// Full Access and independent scope drift is rejected before live commit.
        static var test_afterPhase4StoreReviewBeforeDisclosureCheck: (@AgentSessionActor () async -> Void)?
        /// Deterministic test seam invoked immediately after live `commitPairEdit` and before
        /// `store.confirmPair` so tests can inject a mid-commit window close or store drift.
        static var test_afterLivePairCommitBeforeStore: (@AgentSessionActor () async -> Void)?
        /// Deterministic test seam invoked immediately after `store.confirmPair` and before
        /// final bookkeeping/post-commit verification so tests can inject a window close during save.
        static var test_afterStoreConfirmBeforeBookkeeping: (@AgentSessionActor () async -> Void)?
    #endif

    /// Outcome of evaluating a legacy Oversee shortcut inside the serialized pair establishment lane.
    enum LegacyOverseeDecision: Equatable {
        case routeToPairEditor
        case proceedWithLegacyConfirmation
        case appliedDirectly
        case alreadyLinked
        case failed(message: String)
    }

    /// Returns true if any live grant or saved slot (forward, reverse, or explicit Messages)
    /// already connects these two sessions in a way that requires pair-editor review instead of
    /// a blind legacy Oversee escalation. Serialized on the pair's establishment lane.
    static func hasExistingNonManagedOrPairLink(
        observer: DomainAgentSessionLinkEndpointIdentity,
        target: DomainAgentSessionLinkEndpointIdentity,
        bridge: AgentSessionLinkRuntimeBridge? = nil
    ) async -> Bool {
        let bridge = bridge ?? .shared
        guard observer.sessionID != target.sessionID else { return false }
        let canonical = AgentSessionOversightIntent(
            observerSessionID: observer.sessionID,
            targetSessionID: target.sessionID
        )
        return await bridge.withPairEstablishmentLane(canonical) {
            await hasExistingPairRequiringEditorReviewLocked(
                observer: observer,
                target: target,
                canonical: canonical,
                bridge: bridge
            )
        }
    }

    /// Atomically evaluates a legacy Oversee shortcut inside ONE pair establishment lane so an
    /// existing reverse-only Observe/Manage, forward Observe, or Messages pair can never be
    /// escalated silently when `suppressOversightLinkConfirmation` is enabled or across a
    /// preflight/Add TOCTOU window, and never self-deadlocks by reacquiring the same lane.
    ///
    /// `suppressConfirmation` is the user's explicit consent: an accepted dialog or "Don't ask
    /// again". Without it, Overseer Full Access permits the Add only if it is already on here and
    /// stays on; if it turns off before the Add completes, the new link is not kept and the caller
    /// must confirm.
    static func evaluateLegacyOverseeShortcut(
        observer: DomainAgentSessionLinkEndpointIdentity,
        target: DomainAgentSessionLinkEndpointIdentity,
        suppressConfirmation: Bool,
        requiresExistingOutboundLink: Bool = false,
        bridge: AgentSessionLinkRuntimeBridge? = nil
    ) async -> LegacyOverseeDecision {
        let bridge = bridge ?? .shared
        guard !bridge.isFrozenForTermination else {
            return .failed(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert)
        }
        guard bridge.host != nil else {
            return .failed(message: AgentOversightUICopy.oversightUnavailableMessage)
        }
        guard observer.sessionID != target.sessionID else {
            return .failed(message: AgentSessionLinkResolveFailure.selfMonitor.uiMessage)
        }
        let canonical = AgentSessionOversightIntent(
            observerSessionID: observer.sessionID,
            targetSessionID: target.sessionID
        )
        let engine = bridge.delegationScopes.authorization
        var fullAccess: AgentSessionLinkDelegatedAddAuthorization?
        if !suppressConfirmation, engine.skipsOverseeShortcutConfirmation {
            fullAccess = .init(waivesConfirmation: true) { engine.skipsOverseeShortcutConfirmation }
        }
        if suppressConfirmation || fullAccess != nil, let store = bridge.intentStore,
           await store.pairReview(for: canonical) == nil,
           case .blocked = await store.loadForLaunch()
        {
            return .failed(message: AgentSessionOversightPersistenceCopy.unreadable)
        }
        return await bridge.withPairEstablishmentLane(canonical) { [fullAccess] in
            if await hasExistingPairRequiringEditorReviewLocked(
                observer: observer,
                target: target,
                canonical: canonical,
                bridge: bridge
            ) {
                return .routeToPairEditor
            }
            guard suppressConfirmation || fullAccess?.isCurrent == true else {
                return .proceedWithLegacyConfirmation
            }
            let outcome = await bridge.performAddMonitorLinkLocked(
                pair: canonical,
                expectedEndpoints: .init(
                    observer: observer,
                    target: target,
                    requiresExistingOutboundLink: requiresExistingOutboundLink,
                    requiresExistingDirectLink: false,
                    delegatedAuthorization: fullAccess
                ),
                proof: nil
            )
            // Ask only when losing Full Access was seen during this Add, nothing was left behind, and
            // the app can still act on the answer.
            if let message = outcome.failureMessage, fullAccess?.didObserveRevocation == true,
               message != AgentSessionOversightPersistenceCopy.addCompensationFailed,
               !bridge.isFrozenForTermination
            {
                return .proceedWithLegacyConfirmation
            }
            switch outcome {
            case .added:
                return .appliedDirectly
            case .alreadyLinked:
                return .alreadyLinked
            case .failed, .rejected:
                return .failed(message: outcome.failureMessage ?? AgentOversightUICopy.staleSelectionMessage)
            }
        }
    }

    private static func hasExistingPairRequiringEditorReviewLocked(
        observer: DomainAgentSessionLinkEndpointIdentity,
        target: DomainAgentSessionLinkEndpointIdentity,
        canonical: AgentSessionOversightIntent,
        bridge: AgentSessionLinkRuntimeBridge
    ) async -> Bool {
        if let state = await bridge.authority.pairState(between: observer, and: target) {
            if state.requiresRestrictionResolution { return true }
            let forward = state.grants[.direction(holder: observer.sessionID, subject: target.sessionID)]
            let reverse = state.grants[.direction(holder: target.sessionID, subject: observer.sessionID)]
            let messages = state.grants[.messages(state.key)]
            if let forward {
                if forward.level != .manage { return true }
            } else if reverse != nil || messages != nil {
                // Any reverse-only Observe/Manage (which grants implicit Messages) or explicit
                // Messages pair must route to the Link & Edit editor rather than silently widening.
                return true
            }
        }
        if let store = bridge.intentStore {
            let assertions = await store.linkPairAssertions(canonical)
            let forwardKey = AgentSessionOversightIntent(
                observerSessionID: observer.sessionID,
                targetSessionID: target.sessionID
            )
            let reverseKey = AgentSessionOversightIntent(
                observerSessionID: target.sessionID,
                targetSessionID: observer.sessionID
            )
            let forwardSaved = assertions.slots[forwardKey]?.token?.pair
            let reverseSaved = assertions.slots[reverseKey]?.token?.pair
            let messagesSaved = assertions.slots[canonical.messagesKey]?.token?.pair
            if let forwardSaved {
                if forwardSaved.level != .manage || forwardSaved.sourceScopeID != nil { return true }
            } else if reverseSaved != nil || messagesSaved != nil {
                return true
            }
        }
        return false
    }

    /// Resolves a pasted session ID for `Link sessions…` (any uniquely bound, loaded, top-level
    /// communication-eligible session other than `selfEndpoint`). Already-linked peers still return
    /// `.candidate` so the caller can open the Link & Edit editor on that pair.
    static func resolveLinkPeerCandidate(
        rawSessionID: String,
        selfEndpoint: DomainAgentSessionLinkEndpointIdentity,
        bridge: AgentSessionLinkRuntimeBridge? = nil
    ) async -> Result<AgentOversightSessionIDResolution, AgentOversightResolutionMessage> {
        let bridge = bridge ?? .shared
        guard let host = bridge.host else {
            return .failure(AgentOversightResolutionMessage(message: AgentOversightUICopy.oversightUnavailableMessage))
        }
        guard let sessionID = AgentSessionLinkEndpointResolver.parseSessionID(rawSessionID) else {
            return .failure(AgentOversightResolutionMessage(
                message: AgentSessionLinkResolveFailure.malformedIdentifier.uiMessage
            ))
        }
        guard sessionID != selfEndpoint.sessionID else {
            return .failure(AgentOversightResolutionMessage(
                message: AgentSessionLinkResolveFailure.selfMonitor.uiMessage
            ))
        }
        let matches = host.agentSessionLinkCandidates(forSessionIDs: [sessionID], includeLocation: true)[sessionID] ?? []
        guard !matches.isEmpty else {
            return .failure(AgentOversightResolutionMessage(
                message: AgentSessionLinkResolveFailure.notFound.uiMessage
            ))
        }
        guard matches.count == 1 else {
            return .failure(AgentOversightResolutionMessage(
                message: AgentSessionLinkResolveFailure.ambiguous.uiMessage
            ))
        }
        let candidate = matches[0]
        if let failure = AgentSessionLinkEndpointEligibility.targetResolveFailure(for: candidate) {
            return .failure(AgentOversightResolutionMessage(message: failure.uiMessage))
        }
        if let reason = AgentSessionLinkEndpointEligibility.addDisabledReason(
            candidate.eligibilityInput,
            roleAllowsOutboundMonitoring: candidate.roleAllowsOutboundMonitoring
        ) {
            return .failure(AgentOversightResolutionMessage(message: reason))
        }
        return .success(.candidate(candidate))
    }

    /// Captures live authority state, durable three-slot review, scope locks, and Full Access state
    /// for presenting the Link & Edit editor. Performs no authority or persistence writes.
    static func prepare(
        first: DomainAgentSessionLinkEndpointIdentity,
        second: DomainAgentSessionLinkEndpointIdentity,
        bridge: AgentSessionLinkRuntimeBridge? = nil
    ) async -> Result<AgentSessionLinkPairEditorSnapshot, AgentOversightResolutionMessage> {
        let bridge = bridge ?? .shared
        guard let host = bridge.host else {
            return .failure(AgentOversightResolutionMessage(message: AgentOversightUICopy.oversightUnavailableMessage))
        }
        guard !bridge.isFrozenForTermination else {
            return .failure(AgentOversightResolutionMessage(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert))
        }
        guard first.sessionID != second.sessionID else {
            return .failure(AgentOversightResolutionMessage(message: AgentSessionLinkResolveFailure.selfMonitor.uiMessage))
        }
        let canonical = AgentSessionOversightIntent(
            observerSessionID: first.sessionID,
            targetSessionID: second.sessionID
        )
        if let deletion = AgentSessionLinkRuntimeBridge.deletionRefusal(for: canonical),
           let message = deletion.failureMessage
        {
            return .failure(AgentOversightResolutionMessage(message: message))
        }

        await bridge.refreshCommunicationEligibility(for: [first.sessionID, second.sessionID])
        guard let pairState = await bridge.authority.pairState(between: first, and: second) else {
            return .failure(AgentOversightResolutionMessage(message: AgentOversightUICopy.staleSelectionMessage))
        }

        var pairReview: AgentSessionLinkPairReview?
        var pairAssertions: LinkPairAssertions?
        var saveState = "not_persisted"
        if let store = bridge.intentStore {
            if await store.readyLaunchLoad == nil {
                _ = await store.loadForLaunch()
            }
            await store.serializationBarrier()
            pairReview = await store.pairReview(for: canonical)
            pairAssertions = await store.linkPairAssertions(canonical)
            saveState = await store.saveState
        }

        let firstCandidate = host.agentSessionLinkCandidate(for: first, includeLocation: true)
        let secondCandidate = host.agentSessionLinkCandidate(for: second, includeLocation: true)
        let firstName = firstCandidate?.resolvedDisplayName
            ?? AgentMonitorSessionIDFormatter.short(first.sessionID)
        let secondName = secondCandidate?.resolvedDisplayName
            ?? AgentMonitorSessionIDFormatter.short(second.sessionID)

        let abGrant = pairState.grants[.direction(holder: first.sessionID, subject: second.sessionID)]
        let baGrant = pairState.grants[.direction(holder: second.sessionID, subject: first.sessionID)]
        let messagesGrant = pairState.grants[.messages(pairState.key)]

        let abKey = AgentSessionOversightIntent(observerSessionID: first.sessionID, targetSessionID: second.sessionID)
        let baKey = AgentSessionOversightIntent(observerSessionID: second.sessionID, targetSessionID: first.sessionID)
        let abSavedSlot: AgentSessionLinkPairReview.Slot? = pairReview.map {
            $0.forward.key.observerSessionID == first.sessionID ? $0.forward : $0.reverse
        }
        let baSavedSlot: AgentSessionLinkPairReview.Slot? = pairReview.map {
            $0.forward.key.observerSessionID == second.sessionID ? $0.forward : $0.reverse
        }
        let messagesSavedSlot = pairReview?.messages
        let abSaved = abSavedSlot?.token?.pair ?? pairAssertions?.slots[abKey]?.token?.pair
        let baSaved = baSavedSlot?.token?.pair ?? pairAssertions?.slots[baKey]?.token?.pair
        let messagesSaved = messagesSavedSlot?.token?.pair ?? pairAssertions?.slots[canonical.messagesKey]?.token?.pair

        let wasLinked = !pairState.grants.isEmpty
            || abSaved != nil
            || baSaved != nil
            || messagesSaved != nil

        let currentFirstToSecond = abGrant?.level ?? abSaved?.level ?? .messages
        let currentSecondToFirst = baGrant?.level ?? baSaved?.level ?? .messages
        let firstToSecondScopeID = abGrant?.sourceScopeID ?? abSaved?.sourceScopeID
        let secondToFirstScopeID = baGrant?.sourceScopeID ?? baSaved?.sourceScopeID
        let isRestricted = pairState.requiresRestrictionResolution
        let hasRedundantMessagesSlot = (abGrant != nil || baGrant != nil) && (messagesGrant != nil || messagesSaved != nil)

        let fullAccessEnabled = bridge.delegationScopes.authorization.isFullAccessEffectiveForDisplay
        let independentScopes = independentScopeSummaries(
            firstID: first.sessionID,
            secondID: second.sessionID,
            firstName: firstName,
            secondName: secondName,
            bridge: bridge
        )
        let supportingRecords = supportingRecordDescriptions(
            firstName: firstName,
            secondName: secondName,
            abGrant: abGrant,
            baGrant: baGrant,
            messagesGrant: messagesGrant,
            abSaved: abSaved,
            baSaved: baSaved,
            messagesSaved: messagesSaved
        )

        let hasDormantScopedMismatch = hasDormantOrMismatchedScopedSlot(
            abGrant: abGrant,
            baGrant: baGrant,
            abSaved: abSaved,
            baSaved: baSaved
        )

        var saveBlockerReason: String?
        if isRestricted {
            saveBlockerReason = AgentSessionLinkPairEditorCopy.restrictedLinkWarning
        } else if hasDormantScopedMismatch {
            saveBlockerReason = AgentSessionLinkPairEditorCopy.dormantScopedLinkWarning
        } else if bridge.intentStore != nil, pairReview == nil {
            saveBlockerReason = "Saved link state is pending, protected, or unreadable. Wait for saving to finish or unlink locally."
        } else if !bridge.communicationEndpointsMatch(pairState) {
            saveBlockerReason = "Both sessions must be loaded, user-owned top-level chats with agent_session_link enabled before changing permissions."
        }

        return .success(AgentSessionLinkPairEditorSnapshot(
            firstEndpoint: first,
            secondEndpoint: second,
            firstName: firstName,
            secondName: secondName,
            firstLocation: firstCandidate?.locationLabel,
            secondLocation: secondCandidate?.locationLabel,
            pairState: pairState,
            pairReview: pairReview,
            pairAssertions: pairAssertions,
            wasLinked: wasLinked,
            currentFirstToSecond: wasLinked ? currentFirstToSecond : .messages,
            currentSecondToFirst: wasLinked ? currentSecondToFirst : .messages,
            firstToSecondScopeID: firstToSecondScopeID,
            secondToFirstScopeID: secondToFirstScopeID,
            isRestricted: isRestricted,
            hasRedundantMessagesSlot: hasRedundantMessagesSlot,
            fullAccessEnabled: fullAccessEnabled,
            independentScopeSummaries: independentScopes,
            supportingRecordDescriptions: supportingRecords,
            saveBlockerReason: saveBlockerReason,
            persistenceSaveState: saveState
        ))
    }

    /// Commits a user-confirmed Link or Save decision for the whole pair in one authority turn
    /// and one three-slot continuity transaction.
    static func commit(
        snapshot: AgentSessionLinkPairEditorSnapshot,
        firstToSecond: DomainAgentSessionLinkLevel,
        secondToFirst: DomainAgentSessionLinkLevel,
        bridge: AgentSessionLinkRuntimeBridge? = nil
    ) async -> AgentSessionLinkPairMutationOutcome {
        let bridge = bridge ?? .shared
        guard bridge.host != nil else {
            return .failed(message: AgentOversightUICopy.oversightUnavailableMessage)
        }
        guard !bridge.isFrozenForTermination else {
            return .failed(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert)
        }
        guard !snapshot.isRestricted else {
            return .failed(message: AgentSessionLinkPairEditorCopy.restrictedLinkWarning)
        }
        if let blocker = snapshot.saveBlockerReason {
            return .failed(message: blocker)
        }
        if snapshot.firstToSecondScopeID != nil, firstToSecond != snapshot.currentFirstToSecond {
            return .failed(message: AgentSessionLinkPairEditorCopy.scopeLockedExplanation)
        }
        if snapshot.secondToFirstScopeID != nil, secondToFirst != snapshot.currentSecondToFirst {
            return .failed(message: AgentSessionLinkPairEditorCopy.scopeLockedExplanation)
        }

        let canonical = AgentSessionOversightIntent(
            observerSessionID: snapshot.firstEndpoint.sessionID,
            targetSessionID: snapshot.secondEndpoint.sessionID
        )
        if let deletion = AgentSessionLinkRuntimeBridge.deletionRefusal(for: canonical),
           let message = deletion.failureMessage
        {
            return .failed(message: message)
        }

        return await bridge.withPairEstablishmentLane(canonical) {
            await performCommit(
                snapshot: snapshot,
                canonical: canonical,
                firstToSecond: firstToSecond,
                secondToFirst: secondToFirst,
                bridge: bridge
            )
        }
    }

    /// Explicitly removes every supporting record (forward, reverse, and explicit Messages) for
    /// this pair without revoking unrelated delegation scopes. Fences against exact reviewed
    /// references/revisions and queues durable tombstones behind any pending retry writes.
    static func unlink(
        first: DomainAgentSessionLinkEndpointIdentity,
        second: DomainAgentSessionLinkEndpointIdentity,
        expectedReferences: Set<DomainAgentSessionLinkReference>? = nil,
        expectedPairState: DomainAgentSessionLinkPairState? = nil,
        expectedPairReview: AgentSessionLinkPairReview? = nil,
        expectedPairAssertions: LinkPairAssertions? = nil,
        bridge: AgentSessionLinkRuntimeBridge? = nil
    ) async -> AgentSessionLinkPairMutationOutcome {
        let bridge = bridge ?? .shared
        guard !bridge.isFrozenForTermination else {
            return .failed(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert)
        }
        guard first.sessionID != second.sessionID else {
            return .failed(message: AgentOversightUICopy.staleSelectionMessage)
        }
        let canonical = AgentSessionOversightIntent(
            observerSessionID: first.sessionID,
            targetSessionID: second.sessionID
        )
        return await bridge.withPairEstablishmentLane(canonical) {
            await performUnlink(
                first: first,
                second: second,
                canonical: canonical,
                expectedReferences: expectedReferences,
                expectedPairState: expectedPairState,
                expectedPairReview: expectedPairReview,
                expectedPairAssertions: expectedPairAssertions,
                bridge: bridge
            )
        }
    }

    /// Convenience overload fencing Unlink against an entire prepared editor snapshot.
    static func unlink(
        snapshot: AgentSessionLinkPairEditorSnapshot,
        bridge: AgentSessionLinkRuntimeBridge? = nil
    ) async -> AgentSessionLinkPairMutationOutcome {
        await unlink(
            first: snapshot.firstEndpoint,
            second: snapshot.secondEndpoint,
            expectedReferences: snapshot.liveGrantReferences,
            expectedPairState: snapshot.pairState,
            expectedPairReview: snapshot.pairReview,
            expectedPairAssertions: snapshot.pairAssertions,
            bridge: bridge
        )
    }

    private enum StepOutcome<Value> {
        case ok(Value)
        case done(AgentSessionLinkPairMutationOutcome)
        case compensatedAfterCommit(AgentSessionLinkPairMutationOutcome, refreshSurfaces: Bool)
    }

    private struct EndpointPair: Hashable {
        let observer: DomainAgentSessionLinkEndpointIdentity
        let target: DomainAgentSessionLinkEndpointIdentity
    }

    private static func hasDormantOrMismatchedScopedSlot(
        abGrant: DomainAgentSessionLinkGrant?,
        baGrant: DomainAgentSessionLinkGrant?,
        abSaved: AgentSessionOversightIntent?,
        baSaved: AgentSessionOversightIntent?
    ) -> Bool {
        for (grant, saved) in [(abGrant, abSaved), (baGrant, baSaved)] {
            if let savedScope = saved?.sourceScopeID {
                guard let grant, grant.sourceScopeID == savedScope, grant.level == saved?.level else {
                    return true
                }
            }
            if let grantScope = grant?.sourceScopeID, let saved, saved.sourceScopeID != grantScope {
                return true
            }
        }
        return false
    }

    private static func disclosuresStillMatch(
        snapshot: AgentSessionLinkPairEditorSnapshot,
        bridge: AgentSessionLinkRuntimeBridge
    ) -> Bool {
        let currentFullAccess = bridge.delegationScopes.authorization.isFullAccessEffectiveForDisplay
        guard currentFullAccess == snapshot.fullAccessEnabled else { return false }
        let currentScopes = independentScopeSummaries(
            firstID: snapshot.firstEndpoint.sessionID,
            secondID: snapshot.secondEndpoint.sessionID,
            firstName: snapshot.firstName,
            secondName: snapshot.secondName,
            bridge: bridge
        )
        return currentScopes == snapshot.independentScopeSummaries
    }

    // MARK: - Private commit & unlink implementation

    private static func performCommit(
        snapshot: AgentSessionLinkPairEditorSnapshot,
        canonical: AgentSessionOversightIntent,
        firstToSecond: DomainAgentSessionLinkLevel,
        secondToFirst: DomainAgentSessionLinkLevel,
        bridge: AgentSessionLinkRuntimeBridge
    ) async -> AgentSessionLinkPairMutationOutcome {
        let transaction = bridge.registerTransaction()
        defer { bridge.finishTransaction(transaction) }

        guard let host = bridge.host else {
            return .failed(message: AgentOversightUICopy.oversightUnavailableMessage)
        }
        guard !bridge.isFrozenForTermination else {
            return .failed(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert)
        }
        if bridge.isRetiringEndpoint(in: canonical) {
            return .failed(message: AgentSessionLinkResolveFailure.closing.uiMessage)
        }
        if let deletion = AgentSessionLinkRuntimeBridge.deletionRefusal(for: canonical),
           let message = deletion.failureMessage
        {
            return .failed(message: message)
        }

        let first = snapshot.firstEndpoint
        let second = snapshot.secondEndpoint

        // Phase 1: Re-fence live state, dormant-scoped invariants, three-slot durable review, and
        // Full Access/scope disclosures (checked AFTER the store await) BEFORE mutating anything.
        await bridge.refreshCommunicationEligibility(for: [first.sessionID, second.sessionID])
        guard let initialState = await bridge.authority.pairState(between: first, and: second),
              initialState == snapshot.pairState,
              bridge.communicationEndpointsMatch(initialState)
        else {
            let refreshed = try? await prepare(first: first, second: second, bridge: bridge).get()
            return .stale(refreshed: refreshed, message: AgentSessionLinkPairEditorCopy.staleEditMessage)
        }
        if let store = bridge.intentStore {
            guard let reviewed = snapshot.pairReview else {
                return .failed(message: AgentSessionOversightPersistenceCopy.unreadable)
            }
            guard await store.pairReview(for: canonical) == reviewed else {
                let refreshed = try? await prepare(first: first, second: second, bridge: bridge).get()
                return .stale(refreshed: refreshed, message: AgentSessionLinkPairEditorCopy.staleEditMessage)
            }
            let abSaved = (reviewed.forward.key.observerSessionID == first.sessionID ? reviewed.forward : reviewed.reverse).token?.pair
            let baSaved = (reviewed.forward.key.observerSessionID == second.sessionID ? reviewed.forward : reviewed.reverse).token?.pair
            if hasDormantOrMismatchedScopedSlot(
                abGrant: initialState.grants[.direction(holder: first.sessionID, subject: second.sessionID)],
                baGrant: initialState.grants[.direction(holder: second.sessionID, subject: first.sessionID)],
                abSaved: abSaved,
                baSaved: baSaved
            ) {
                return .failed(message: AgentSessionLinkPairEditorCopy.dormantScopedLinkWarning)
            }
        }
        guard disclosuresStillMatch(snapshot: snapshot, bridge: bridge) else {
            let refreshed = try? await prepare(first: first, second: second, bridge: bridge).get()
            return .stale(refreshed: refreshed, message: AgentSessionLinkPairEditorCopy.staleEditMessage)
        }
        // Defensive invariant: a scope-owned direction must already exist live with matching scope ID.
        if let scopeID = snapshot.firstToSecondScopeID {
            let live = initialState.grants[.direction(holder: first.sessionID, subject: second.sessionID)]
            guard live?.sourceScopeID == scopeID, live?.level == firstToSecond else {
                return .failed(message: AgentSessionLinkPairEditorCopy.dormantScopedLinkWarning)
            }
        }
        if let scopeID = snapshot.secondToFirstScopeID {
            let live = initialState.grants[.direction(holder: second.sessionID, subject: first.sessionID)]
            guard live?.sourceScopeID == scopeID, live?.level == secondToFirst else {
                return .failed(message: AgentSessionLinkPairEditorCopy.dormantScopedLinkWarning)
            }
        }

        // Phase 2: Reserve live authority edit FIRST (zero durable store writes yet).
        let reservation: DomainAgentSessionLinkPairReservation
        do {
            reservation = try await bridge.authority.reservePairEdit(
                expected: snapshot.pairState,
                edit: .confirm(first: firstToSecond, second: secondToFirst)
            )
        } catch let error as DomainAgentSessionLinkPairError {
            return await mapPairError(error, first: first, second: second, bridge: bridge)
        } catch {
            return .failed(message: AgentOversightUICopy.staleSelectionMessage)
        }

        // Fail closed if authority ever proposed minting an unscoped grant for a scope-owned direction.
        for addition in reservation.additions where addition.level != .messages {
            let isFirstToSecond = addition.observer.sessionID == first.sessionID && addition.target.sessionID == second.sessionID
            let isSecondToFirst = addition.observer.sessionID == second.sessionID && addition.target.sessionID == first.sessionID
            if (isFirstToSecond && snapshot.firstToSecondScopeID != nil)
                || (isSecondToFirst && snapshot.secondToFirstScopeID != nil)
            {
                await bridge.authority.abandonPairEdit(reservation)
                return .failed(message: AgentSessionLinkPairEditorCopy.dormantScopedLinkWarning)
            }
        }

        if reservation.additions.isEmpty, reservation.removals.isEmpty {
            await bridge.authority.abandonPairEdit(reservation)
            return await commitDurableOnlyIfNeeded(
                snapshot: snapshot,
                canonical: canonical,
                firstToSecond: firstToSecond,
                secondToFirst: secondToFirst,
                bridge: bridge
            )
        }

        // Phase 3: Prepare & seed targets BEFORE touching the durable store.
        var seeds: [UUID: DomainAgentSessionLinkObservationSeed] = [:]
        var seededTargets: [UUID: (candidate: AgentSessionLinkEndpointCandidate, seed: DomainAgentSessionObservationSnapshot, sequence: UInt64, runFacts: AgentRunQuietFacts?)] = [:]
        for addition in reservation.additions where addition.level == .observe || addition.level == .manage {
            await host.agentSessionLinkWillActivate(addition.observer)
            await host.agentSessionLinkWillActivate(addition.target)
        }
        await bridge.refreshCommunicationEligibility(for: [first.sessionID, second.sessionID])
        for addition in reservation.additions where addition.level == .observe || addition.level == .manage {
            guard !bridge.isFrozenForTermination,
                  let liveTarget = host.agentSessionLinkCandidate(for: addition.target, includeLocation: true),
                  host.agentSessionLinkCandidate(for: addition.observer, includeLocation: true) != nil
            else {
                await bridge.authority.abandonPairEdit(reservation)
                let refreshed = try? await prepare(first: first, second: second, bridge: bridge).get()
                return .stale(refreshed: refreshed, message: AgentSessionLinkPairEditorCopy.staleEditMessage)
            }
            let seed = host.agentSessionLinkObservationSnapshot(for: liveTarget)
            let runFacts = host.agentSessionLinkRunFacts(for: liveTarget, capturedStatus: seed.status)
            let sequence = bridge.allocateSourcePublicationSequence(for: addition.target.sessionID)
            seeds[addition.linkID] = DomainAgentSessionLinkObservationSeed(
                endpoint: addition.target,
                snapshot: seed,
                sourcePublicationSequence: sequence,
                runFacts: runFacts
            )
            seededTargets[addition.linkID] = (liveTarget, seed, sequence, runFacts)
        }

        #if DEBUG
            await test_beforeLivePairActivation?()
        #endif

        // Phase 4: Re-verify ALL fences inside the retirement lane, commit live authority FIRST,
        // and persist the three-slot durable edit ONLY after live acceptance succeeds.
        let firstHold = host.agentSessionLinkWithholdPromptInventory(for: first)
        let secondHold = host.agentSessionLinkWithholdPromptInventory(for: second)

        let liveAndDurable: StepOutcome<DomainAgentSessionLinkPairCommit> =
            await bridge.withPairRetirementLane(canonical) {
                guard !bridge.isFrozenForTermination,
                      bridge.host === host,
                      !bridge.isRetiringEndpoint(in: canonical),
                      AgentSessionLinkRuntimeBridge.deletionRefusal(for: canonical) == nil
                else {
                    await bridge.authority.abandonPairEdit(reservation)
                    return .done(.failed(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert))
                }
                await bridge.refreshCommunicationEligibility(for: [first.sessionID, second.sessionID])
                guard let preCommitState = await bridge.authority.pairState(between: first, and: second),
                      preCommitState == snapshot.pairState,
                      bridge.communicationEndpointsMatch(preCommitState)
                else {
                    await bridge.authority.abandonPairEdit(reservation)
                    let refreshed = try? await prepare(first: first, second: second, bridge: bridge).get()
                    return .done(.stale(refreshed: refreshed, message: AgentSessionLinkPairEditorCopy.staleEditMessage))
                }
                if let store = bridge.intentStore {
                    guard let reviewed = snapshot.pairReview,
                          await store.pairReview(for: canonical) == reviewed
                    else {
                        await bridge.authority.abandonPairEdit(reservation)
                        let refreshed = try? await prepare(first: first, second: second, bridge: bridge).get()
                        return .done(.stale(refreshed: refreshed, message: AgentSessionLinkPairEditorCopy.staleEditMessage))
                    }
                }
                #if DEBUG
                    await test_afterPhase4StoreReviewBeforeDisclosureCheck?()
                #endif
                // Revalidate Full Access and independent scope disclosures AFTER all pre-commit
                // awaits so drift arriving across actor hops is rejected for fresh review.
                guard disclosuresStillMatch(snapshot: snapshot, bridge: bridge) else {
                    await bridge.authority.abandonPairEdit(reservation)
                    let refreshed = try? await prepare(first: first, second: second, bridge: bridge).get()
                    return .done(.stale(refreshed: refreshed, message: AgentSessionLinkPairEditorCopy.staleEditMessage))
                }

                // Capture prior bookkeeping and saved slot targets BEFORE `commitPairEdit` so
                // post-commit compensation can honor ordinary captured close, dormant saved slots,
                // explicit committed deletion, non-parked close, and rejected-receipt preservation.
                let priorBookkeepingByReference: [DomainAgentSessionLinkReference: AgentSessionLinkRuntimeBridge.ReferenceBookkeeping] =
                    Dictionary(uniqueKeysWithValues: snapshot.pairState.grants.values.compactMap { grant in
                        bridge.bookkeepingByReference[grant.reference].map { (grant.reference, $0) }
                    })
                let livePriorIntentKeys: Set<AgentSessionOversightIntent> = Set(snapshot.pairState.grants.values.map { grant in
                    AgentSessionOversightIntent(
                        observerSessionID: grant.observer.sessionID,
                        targetSessionID: grant.target.sessionID,
                        level: grant.level ?? .messages
                    )
                })
                var priorTargetSlots: [AgentSessionOversightIntent: AgentSessionOversightIntent] = [:]
                var dormantPriorSlots: [AgentSessionOversightIntent: AgentSessionOversightIntent] = [:]
                if let reviewed = snapshot.pairReview {
                    for slot in [reviewed.forward, reviewed.reverse, reviewed.messages] {
                        if let pair = slot.token?.pair {
                            priorTargetSlots[slot.key] = pair
                            if !livePriorIntentKeys.contains(slot.key) {
                                dormantPriorSlots[slot.key] = pair
                            }
                        }
                    }
                }

                // Register provisional bookkeeping BEFORE `commitPairEdit` so any concurrent
                // window-close invalidation captures ownership of every new reference.
                let provisionalAdditions = reservation.additions.map { addition in
                    (
                        reference: AgentSessionLinkRuntimeBridge.reference(for: addition),
                        intent: AgentSessionOversightIntent(
                            observerSessionID: addition.observer.sessionID,
                            targetSessionID: addition.target.sessionID,
                            level: addition.level ?? .messages
                        ),
                        observer: addition.observer,
                        target: addition.target
                    )
                }
                for entry in provisionalAdditions {
                    let provisionalAssertion = (snapshot.pairAssertions?.slots[entry.intent]?.assertion ?? 0) &+ 1
                    bridge.bookkeepingByReference[entry.reference] = AgentSessionLinkRuntimeBridge.ReferenceBookkeeping(
                        pair: entry.intent,
                        token: nil,
                        assertionGeneration: provisionalAssertion,
                        observerEndpoint: entry.observer,
                        targetEndpoint: entry.target,
                        restoration: nil
                    )
                }

                let committed: DomainAgentSessionLinkPairCommit
                do {
                    committed = try await bridge.authority.commitPairEdit(reservation, seeds: seeds)
                } catch let error as DomainAgentSessionLinkPairError {
                    for entry in provisionalAdditions {
                        bridge.bookkeepingByReference.removeValue(forKey: entry.reference)
                    }
                    return await .done(mapPairError(error, first: first, second: second, bridge: bridge))
                } catch {
                    for entry in provisionalAdditions {
                        bridge.bookkeepingByReference.removeValue(forKey: entry.reference)
                    }
                    return .done(.failed(message: AgentOversightUICopy.staleSelectionMessage))
                }

                #if DEBUG
                    await test_afterLivePairCommitBeforeStore?()
                #endif

                @AgentSessionActor
                func additionsRemainLive() async -> Bool {
                    guard !bridge.isFrozenForTermination,
                          bridge.host === host,
                          !bridge.isRetiringEndpoint(in: canonical),
                          host.agentSessionLinkCandidate(for: first, includeLocation: false) != nil,
                          host.agentSessionLinkCandidate(for: second, includeLocation: false) != nil,
                          let liveState = await bridge.authority.pairState(between: first, and: second)
                    else {
                        return false
                    }
                    let liveRefs = Set(liveState.grants.values.map(\.reference))
                    return provisionalAdditions.allSatisfy { liveRefs.contains($0.reference) }
                }

                @AgentSessionActor
                func isAnyEndpointPermanentlyDeleted() -> Bool {
                    AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: first.sessionID)
                        || AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: second.sessionID)
                }

                @AgentSessionActor
                func revokeProvisionalAndSettleRemovals(
                    stillObserving: Set<EndpointPair> = [],
                    clearsAutoWakeSelection: Bool = true
                ) async {
                    for entry in provisionalAdditions {
                        bridge.bookkeepingByReference.removeValue(forKey: entry.reference)
                        // Never trigger a projection sweep while holding the pair retirement lane.
                        await bridge.revoke(
                            reference: entry.reference,
                            settlesDurableIntent: false,
                            refreshingProjections: false
                        )
                    }
                    await settlePairRevocations(
                        committed.revocations,
                        stillObserving: stillObserving,
                        clearsAutoWakeSelection: clearsAutoWakeSelection,
                        bridge: bridge
                    )
                }

                @AgentSessionActor
                func restoreStillAuthorizedPriorGrantsIfLive() async {
                    // Restore ONLY exact displaced prior LIVE USER grants (never scoped grants,
                    // never dormant saved slots, never synthesizing independent Messages).
                    let displacedLiveUserGrants: [DomainAgentSessionLinkGrant] = committed.revocations.compactMap { notice in
                        let ref = DomainAgentSessionLinkReference(linkID: notice.linkID, generation: notice.generation)
                        guard let grant = snapshot.pairState.grants.values.first(where: { $0.reference == ref }),
                              grant.sourceScopeID == nil
                        else { return nil }
                        return grant
                    }

                    var preservedObserving: Set<EndpointPair> = []
                    for grant in displacedLiveUserGrants where grant.isObservation {
                        preservedObserving.insert(EndpointPair(observer: grant.observer, target: grant.target))
                    }
                    await revokeProvisionalAndSettleRemovals(
                        stillObserving: preservedObserving,
                        clearsAutoWakeSelection: false
                    )

                    guard !displacedLiveUserGrants.isEmpty,
                          !bridge.isFrozenForTermination,
                          bridge.host === host,
                          !bridge.isRetiringEndpoint(in: canonical),
                          host.agentSessionLinkCandidate(for: first, includeLocation: false) != nil,
                          host.agentSessionLinkCandidate(for: second, includeLocation: false) != nil,
                          let store = bridge.intentStore,
                          let reviewed = snapshot.pairReview
                    else {
                        return
                    }

                    func reviewSlot(for key: AgentSessionOversightIntent) -> AgentSessionLinkPairReview.Slot? {
                        if reviewed.forward.key == key { return reviewed.forward }
                        if reviewed.reverse.key == key { return reviewed.reverse }
                        if reviewed.messages.key == key { return reviewed.messages }
                        return nil
                    }

                    await bridge.refreshCommunicationEligibility(for: [first.sessionID, second.sessionID])
                    for grant in displacedLiveUserGrants {
                        guard let level = grant.level else { continue }
                        let key = AgentSessionOversightIntent(
                            observerSessionID: grant.observer.sessionID,
                            targetSessionID: grant.target.sessionID,
                            level: level
                        )
                        guard let slot = reviewSlot(for: key),
                              let expectedToken = slot.token,
                              expectedToken.pair.sourceScopeID == nil,
                              expectedToken.pair.level == level
                        else { continue }
                        let expectedAssertion = snapshot.pairAssertions?.slots[key]?.assertion
                        let currentToken = await store.token(for: key)
                        let currentAssertion = await store.assertionGeneration(for: key)
                        guard currentToken == expectedToken,
                              expectedAssertion == nil || currentAssertion == expectedAssertion
                        else { continue }

                        guard let currentState = await bridge.authority.pairState(between: grant.observer, and: grant.target),
                              bridge.communicationEndpointsMatch(currentState)
                        else { continue }
                        guard let restoreRes = try? await bridge.authority.reservePairEdit(
                            expected: currentState,
                            edit: .restore(level: level)
                        ) else { continue }

                        var restoreSeeds: [UUID: DomainAgentSessionLinkObservationSeed] = [:]
                        var restoreSeededTargets: [UUID: (candidate: AgentSessionLinkEndpointCandidate, seed: DomainAgentSessionObservationSnapshot, sequence: UInt64, runFacts: AgentRunQuietFacts?)] = [:]
                        var seedingFailed = false
                        for addition in restoreRes.additions where addition.level == .observe || addition.level == .manage {
                            guard let liveTarget = host.agentSessionLinkCandidate(for: addition.target, includeLocation: true),
                                  host.agentSessionLinkCandidate(for: addition.observer, includeLocation: true) != nil
                            else {
                                seedingFailed = true
                                break
                            }
                            let seed = host.agentSessionLinkObservationSnapshot(for: liveTarget)
                            let runFacts = host.agentSessionLinkRunFacts(for: liveTarget, capturedStatus: seed.status)
                            let sequence = bridge.allocateSourcePublicationSequence(for: addition.target.sessionID)
                            restoreSeeds[addition.linkID] = DomainAgentSessionLinkObservationSeed(
                                endpoint: addition.target,
                                snapshot: seed,
                                sourcePublicationSequence: sequence,
                                runFacts: runFacts
                            )
                            restoreSeededTargets[addition.linkID] = (liveTarget, seed, sequence, runFacts)
                        }
                        guard !seedingFailed else {
                            await bridge.authority.abandonPairEdit(restoreRes)
                            continue
                        }

                        guard let restoredCommit = try? await bridge.authority.commitPairEdit(
                            restoreRes,
                            seeds: restoreSeeds
                        ) else {
                            await bridge.authority.abandonPairEdit(restoreRes)
                            continue
                        }
                        let preservedRestoration = priorBookkeepingByReference[grant.reference]?.restoration
                        var restoredReferencesInvalidated = false
                        for addition in restoreRes.additions {
                            let ref = AgentSessionLinkRuntimeBridge.reference(for: addition)
                            bridge.bookkeepingByReference[ref] = AgentSessionLinkRuntimeBridge.ReferenceBookkeeping(
                                pair: key,
                                token: expectedToken,
                                assertionGeneration: currentAssertion,
                                observerEndpoint: addition.observer,
                                targetEndpoint: addition.target,
                                restoration: preservedRestoration
                            )
                            if preservedRestoration != nil, !bridge.restorationAllowsDelivery(ref) {
                                restoredReferencesInvalidated = true
                            }
                        }
                        if restoredReferencesInvalidated {
                            for addition in restoreRes.additions {
                                let ref = AgentSessionLinkRuntimeBridge.reference(for: addition)
                                bridge.bookkeepingByReference.removeValue(forKey: ref)
                                await bridge.revoke(
                                    reference: ref,
                                    settlesDurableIntent: false,
                                    refreshingProjections: false
                                )
                            }
                            // Requeue ONLY the exact still-active owner for transient rollback failure
                            // (e.g. incomplete discovery) without reviving already-terminal entries.
                            _ = bridge.launchCoordinator?.requeueActiveRestoredAfterTransientRollbackFailure(
                                pair: key,
                                reference: grant.reference,
                                token: expectedToken,
                                assertedAt: currentAssertion
                            )
                            continue
                        }
                        if preservedRestoration != nil {
                            let transferred: Bool
                            if restoreRes.additions.count == 1, let addition = restoreRes.additions.first {
                                let ref = AgentSessionLinkRuntimeBridge.reference(for: addition)
                                transferred = bridge.launchCoordinator?.rebindActiveRestoredReference(
                                    pair: key,
                                    from: grant.reference,
                                    to: ref,
                                    token: expectedToken,
                                    assertedAt: currentAssertion,
                                    observerEndpoint: addition.observer,
                                    targetEndpoint: addition.target
                                ) ?? false
                            } else {
                                transferred = false
                            }
                            if !transferred {
                                for addition in restoreRes.additions {
                                    let ref = AgentSessionLinkRuntimeBridge.reference(for: addition)
                                    bridge.bookkeepingByReference.removeValue(forKey: ref)
                                    await bridge.revoke(
                                        reference: ref,
                                        settlesDurableIntent: false,
                                        refreshingProjections: false
                                    )
                                }
                                continue
                            }
                        }
                        for activation in restoredCommit.activations {
                            bridge.knownObserverEndpoints.insert(activation.grant.observer)
                            bridge.knownTargetEndpoints.insert(activation.grant.target)
                            if let seeded = restoreSeededTargets[activation.grant.id] {
                                if activation.installsTargetObservation {
                                    bridge.lastPublishedSnapshotBySession[activation.grant.target.sessionID] = seeded.seed
                                    let initialFrame = seeded.runFacts?.supplementalNeedsUser == nil
                                        ? nil
                                        : AgentSessionLinkRuntimeBridge.TargetPublicationFrame(
                                            endpoint: activation.grant.target,
                                            sourceSequence: seeded.sequence,
                                            snapshot: seeded.seed,
                                            runFacts: seeded.runFacts
                                        )
                                    bridge.installObservation(
                                        for: seeded.candidate,
                                        initialActivity: seeded.seed.lastActivityAt,
                                        initialFrame: initialFrame
                                    )
                                } else if bridge.chains[activation.grant.target.sessionID] == nil {
                                    bridge.lastPublishedSnapshotBySession.removeValue(forKey: activation.grant.target.sessionID)
                                    bridge.installObservation(for: seeded.candidate, initialActivity: seeded.seed.lastActivityAt)
                                    bridge.publishTargetSnapshot(forTargetSession: activation.grant.target.sessionID)
                                }
                            }
                        }
                        if restoredCommit.state.grants[.messages(restoredCommit.state.key)] != nil {
                            bridge.knownMessagesEndpoints.formUnion([first, second])
                        }
                    }
                }

                // If a window closed, endpoint retired, or bridge froze across `commitPairEdit`,
                // do NOT persist the new edit; settle all removals and apply the exact lifetime
                // policy to detached prior grants (preserving ordinary captured close / quit,
                // retiring on non-parked close or committed deletion).
                guard await additionsRemainLive() else {
                    let isFrozen = bridge.isFrozenForTermination
                    let permanentlyDeleted = isAnyEndpointPermanentlyDeleted()
                    var preservedAutoWakeDirections: Set<EndpointPair> = []
                    if !isFrozen, !permanentlyDeleted {
                        for (reference, bookkeeping) in priorBookkeepingByReference where !bookkeeping.pair.isMessages {
                            guard bridge.launchCoordinator?.preservesClosedReference(
                                reference,
                                pair: bookkeeping.pair,
                                token: bookkeeping.token,
                                assertedAt: bookkeeping.assertionGeneration
                            ) == true else { continue }
                            preservedAutoWakeDirections.insert(
                                EndpointPair(observer: bookkeeping.observerEndpoint, target: bookkeeping.targetEndpoint)
                            )
                        }
                    }
                    await revokeProvisionalAndSettleRemovals(
                        stillObserving: preservedAutoWakeDirections,
                        clearsAutoWakeSelection: !isFrozen
                    )
                    if !isFrozen, let store = bridge.intentStore {
                        for notice in committed.revocations {
                            let ref = DomainAgentSessionLinkReference(linkID: notice.linkID, generation: notice.generation)
                            guard let prior = priorBookkeepingByReference[ref], let token = prior.token else { continue }
                            let preservesSlot = !permanentlyDeleted
                                && bridge.launchCoordinator?.preservesClosedReference(
                                    ref,
                                    pair: prior.pair,
                                    token: token,
                                    assertedAt: prior.assertionGeneration
                                ) == true
                            guard !preservesSlot else { continue }
                            let removal = await store.remove(
                                prior.pair,
                                ifCurrent: token,
                                assertedAt: prior.assertionGeneration
                            )
                            if removal.outcome == .applied {
                                let assertion = await store.assertionGeneration(for: prior.pair)
                                bridge.launchCoordinator?.noteRevocation(
                                    pair: prior.pair,
                                    assertedAt: assertion,
                                    preservesIntent: false
                                )
                            }
                        }
                    }
                    let message = isFrozen
                        ? AgentSessionOversightPersistenceCopy.shutdownBeforeInsert
                        : AgentSessionLinkResolveFailure.closing.uiMessage
                    return .compensatedAfterCommit(.failed(message: message), refreshSurfaces: !isFrozen)
                }

                // Live activation succeeded and endpoints are still live; now persist all three
                // slots atomically. Ordinary retryable SQLite I/O failures return `.applied` with
                // `isDurable == false` and continue retrying normally; rejected receipts fail closed.
                var storeReceipt: AgentSessionOversightIntentMutationReceipt?
                if let store = bridge.intentStore, let reviewed = snapshot.pairReview {
                    let forwardLevel: DomainAgentSessionLinkLevel
                    let reverseLevel: DomainAgentSessionLinkLevel
                    if reviewed.forward.key.observerSessionID == first.sessionID {
                        forwardLevel = firstToSecond
                        reverseLevel = secondToFirst
                    } else {
                        forwardLevel = secondToFirst
                        reverseLevel = firstToSecond
                    }
                    let receipt = await store.confirmPair(
                        reviewed,
                        decision: .link(forward: forwardLevel, reverse: reverseLevel)
                    )
                    storeReceipt = receipt
                    switch receipt.outcome {
                    case .applied, .unchanged:
                        if !receipt.isDurable {
                            bridge.persistencePresentation.availability = receipt.saveState == "pending" ? .saving
                                : receipt.saveState == "not_persisted" ? .suppressed
                                : .blocked(receipt.saveError ?? "Live link applied; continuity saving failed. It is not durable or shared.")
                            bridge.publishPersistencePresentation()
                        }
                    case .tokenMismatch:
                        await restoreStillAuthorizedPriorGrantsIfLive()
                        bridge.persistencePresentation.availability = .blocked(
                            receipt.saveError ?? AgentSessionOversightPersistenceCopy.addWriteFailed
                        )
                        bridge.publishPersistencePresentation()
                        let refreshed = try? await prepare(first: first, second: second, bridge: bridge).get()
                        return .compensatedAfterCommit(
                            .stale(refreshed: refreshed, message: AgentSessionLinkPairEditorCopy.staleEditMessage),
                            refreshSurfaces: true
                        )
                    case .writeFailed, .blocked, .absent:
                        await restoreStillAuthorizedPriorGrantsIfLive()
                        let errorMessage = receipt.saveError ?? AgentSessionOversightPersistenceCopy.addWriteFailed
                        bridge.persistencePresentation.availability = .blocked(errorMessage)
                        bridge.publishPersistencePresentation()
                        return .compensatedAfterCommit(.failed(message: errorMessage), refreshSurfaces: true)
                    }
                }

                #if DEBUG
                    await test_afterStoreConfirmBeforeBookkeeping?()
                #endif

                // Register bookkeeping with the exact committed tokens & assertion generations.
                let store = bridge.intentStore
                for entry in provisionalAdditions {
                    let token = await store?.token(for: entry.intent)
                    let assertion = await store?.assertionGeneration(for: entry.intent)
                    bridge.bookkeepingByReference[entry.reference] = AgentSessionLinkRuntimeBridge.ReferenceBookkeeping(
                        pair: entry.intent,
                        token: token,
                        assertionGeneration: assertion,
                        observerEndpoint: entry.observer,
                        targetEndpoint: entry.target,
                        restoration: nil
                    )
                }

                // Recheck after the store/bookkeeping hops:
                // - Frozen termination preserves the already-committed durable edit and succeeds honestly.
                // - Non-frozen close/deletion runs ONE token-fenced three-slot compensation restoring
                //   prior parked/dormant slots on ordinary close, preserving unchanged dormant slots
                //   when not permanently deleted, and clearing all slots on committed deletion or empty start.
                if await !additionsRemainLive() {
                    if bridge.isFrozenForTermination {
                        await settlePairRevocations(
                            committed.revocations,
                            stillObserving: Set(committed.activations.map { EndpointPair(observer: $0.grant.observer, target: $0.grant.target) })
                                .union(committed.state.grants.values.filter(\.isObservation).map { EndpointPair(observer: $0.observer, target: $0.target) }),
                            clearsAutoWakeSelection: false,
                            bridge: bridge
                        )
                        return .compensatedAfterCommit(.applied, refreshSurfaces: false)
                    }
                    let permanentlyDeleted = isAnyEndpointPermanentlyDeleted()
                    var parkedPriorBySlot: [
                        AgentSessionOversightIntent: (
                            reference: DomainAgentSessionLinkReference,
                            token: AgentSessionOversightIntentToken,
                            assertion: UInt64
                        )
                    ] = [:]
                    if !permanentlyDeleted {
                        for (reference, bookkeeping) in priorBookkeepingByReference {
                            guard let token = bookkeeping.token,
                                  let assertion = bookkeeping.assertionGeneration,
                                  bridge.launchCoordinator?.preservesClosedReference(
                                      reference,
                                      pair: bookkeeping.pair,
                                      token: token,
                                      assertedAt: assertion
                                  ) == true
                            else { continue }
                            parkedPriorBySlot[bookkeeping.pair] = (reference, token, assertion)
                        }
                        // Also capture genuine existing parked ownership from the coordinator for
                        // reviewed dormant slots (e.g. a parked link reopened while unrelated
                        // discovery was incomplete). Strictly fenced by exact prior token & assertion;
                        // unparked dormant slots return nil and never receive synthetic parking.
                        if let reviewed = snapshot.pairReview {
                            for slot in [reviewed.forward, reviewed.reverse, reviewed.messages] {
                                guard parkedPriorBySlot[slot.key] == nil,
                                      dormantPriorSlots[slot.key] != nil,
                                      let token = slot.token,
                                      let assertion = snapshot.pairAssertions?.slots[slot.key]?.assertion,
                                      let parkedRef = bridge.launchCoordinator?.parkedReference(
                                          for: slot.key,
                                          token: token,
                                          assertedAt: assertion
                                      )
                                else { continue }
                                parkedPriorBySlot[slot.key] = (parkedRef, token, assertion)
                            }
                        }
                    }
                    let targetSlots: [AgentSessionOversightIntent: AgentSessionOversightIntent] = if permanentlyDeleted {
                        [:]
                    } else {
                        priorTargetSlots.filter { slotKey, _ in
                            parkedPriorBySlot[slotKey] != nil || dormantPriorSlots[slotKey] != nil
                        }
                    }
                    if let store, let receipt = storeReceipt {
                        var expectedTokens: [AgentSessionOversightIntent: AgentSessionOversightIntentToken?] = [:]
                        if let reviewed = snapshot.pairReview {
                            expectedTokens[reviewed.forward.key] = reviewed.forward.token
                            expectedTokens[reviewed.reverse.key] = reviewed.reverse.token
                            expectedTokens[reviewed.messages.key] = reviewed.messages.token
                        }
                        for transition in receipt.transitions {
                            expectedTokens[transition.pair] = transition.after
                        }
                        let compReceipt = await store.compensatePairCommit(
                            canonical: canonical,
                            expectedTokens: expectedTokens,
                            targetSlots: targetSlots
                        )
                        switch compReceipt.outcome {
                        case .applied, .unchanged:
                            for transition in compReceipt.transitions {
                                let assertion = await store.assertionGeneration(for: transition.pair)
                                if let after = transition.after {
                                    if let parked = parkedPriorBySlot[transition.pair] {
                                        // Rebind only exact captured parked owners without clearing parking.
                                        bridge.launchCoordinator?.rebindParkedToken(
                                            pair: transition.pair,
                                            ifParkedReference: parked.reference,
                                            previousToken: parked.token,
                                            previousAssertionGeneration: parked.assertion,
                                            to: after,
                                            assertedAt: assertion
                                        )
                                    } else {
                                        // Never invent parking for dormant/uncaptured slots.
                                        bridge.launchCoordinator?.updateUnparkedTokenPreservingState(
                                            pair: transition.pair,
                                            token: after,
                                            assertedAt: assertion
                                        )
                                    }
                                } else {
                                    bridge.launchCoordinator?.noteRevocation(
                                        pair: transition.pair,
                                        assertedAt: assertion,
                                        preservesIntent: false
                                    )
                                }
                            }
                        case .tokenMismatch, .writeFailed, .blocked, .absent:
                            bridge.persistencePresentation.availability = .blocked(
                                compReceipt.saveError ?? AgentSessionOversightPersistenceCopy.stopWriteFailed
                            )
                            bridge.publishPersistencePresentation()
                        }
                    }
                    // Preserve Auto-wake selection strictly per parked directional slot so one
                    // parked slot never suppresses Auto-wake cleanup for an unparked removed reverse observer.
                    var preservedAutoWakeDirections: Set<EndpointPair> = []
                    for slotKey in parkedPriorBySlot.keys where !slotKey.isMessages {
                        let pair = slotKey.observerSessionID == first.sessionID
                            ? EndpointPair(observer: first, target: second)
                            : EndpointPair(observer: second, target: first)
                        preservedAutoWakeDirections.insert(pair)
                    }
                    await revokeProvisionalAndSettleRemovals(
                        stillObserving: preservedAutoWakeDirections,
                        clearsAutoWakeSelection: true
                    )
                    return .compensatedAfterCommit(
                        .failed(message: AgentSessionLinkResolveFailure.closing.uiMessage),
                        refreshSurfaces: true
                    )
                }

                if let store, let receipt = storeReceipt {
                    for transition in receipt.transitions {
                        let assertion = await store.assertionGeneration(for: transition.pair)
                        bridge.launchCoordinator?.noteInteractiveTokenChange(
                            pair: transition.pair,
                            token: transition.after,
                            assertedAt: assertion
                        )
                    }
                }
                return .ok(committed)
            }

        let committed: DomainAgentSessionLinkPairCommit
        switch liveAndDurable {
        case let .ok(value):
            committed = value
        case let .done(outcome):
            host.agentSessionLinkReleasePromptInventoryHold(firstHold, for: first, publishing: nil)
            host.agentSessionLinkReleasePromptInventoryHold(secondHold, for: second, publishing: nil)
            return outcome
        case let .compensatedAfterCommit(outcome, refreshSurfaces):
            if refreshSurfaces, !bridge.isFrozenForTermination {
                let departed = [first, second].filter {
                    host.agentSessionLinkCandidate(for: $0, includeLocation: false) == nil
                }
                for endpoint in departed {
                    let capturedBookkeeping = bridge.bookkeepingByReference
                    let notices = await bridge.authority.invalidate(endpoint: endpoint, reason: .bindingChanged)
                    await bridge.retireLocalInput(for: [endpoint])
                    bridge.knownObserverEndpoints.remove(endpoint)
                    bridge.knownTargetEndpoints.remove(endpoint)
                    bridge.knownMessagesEndpoints.remove(endpoint)
                    bridge.removeChain(forTargetSession: endpoint.sessionID, matching: endpoint)
                    await bridge.reconcile(
                        after: notices,
                        capturedBookkeeping: capturedBookkeeping,
                        refreshingProjections: false,
                        settlesDurableIntent: true
                    )
                    bridge.launchCoordinator?.noteLifecycleEnded(sessionIDs: [endpoint.sessionID])
                }
            }
            if firstHold != nil {
                let prompt = await bridge.buildPromptInventory(for: first)
                host.agentSessionLinkReleasePromptInventoryHold(firstHold, for: first, publishing: prompt)
            }
            if secondHold != nil {
                let prompt = await bridge.buildPromptInventory(for: second)
                host.agentSessionLinkReleasePromptInventoryHold(secondHold, for: second, publishing: prompt)
            }
            if refreshSurfaces, !bridge.isFrozenForTermination {
                await bridge.invalidateToolAdvertisement(forObserverSession: first.sessionID)
                await bridge.invalidateToolAdvertisement(forObserverSession: second.sessionID)
                await bridge.refreshCommunicationEligibility(for: [first.sessionID, second.sessionID])
                await bridge.requestProjectionRefresh(.sessions([first.sessionID, second.sessionID]))
                await pruneMessagesEndpoints([first, second], bridge: bridge)
                await bridge.refreshCommunicationProjection(for: [first, second], invalidateCatalog: false)
            }
            return outcome
        }

        bridge.publishPersistencePresentation()

        // Reconcile revocations from this pair edit (clear seen, pending sends, auto-wake target
        // selection on explicit removal of Observe, and observation chains).
        await settlePairRevocations(
            committed.revocations,
            stillObserving: Set(committed.activations.map { EndpointPair(observer: $0.grant.observer, target: $0.grant.target) })
                .union(committed.state.grants.values.filter(\.isObservation).map { EndpointPair(observer: $0.observer, target: $0.target) }),
            bridge: bridge
        )

        // Install observation chains and known-endpoint tracking for newly activated grants.
        for activation in committed.activations {
            bridge.knownObserverEndpoints.insert(activation.grant.observer)
            bridge.knownTargetEndpoints.insert(activation.grant.target)
            if let seeded = seededTargets[activation.grant.id] {
                if activation.installsTargetObservation {
                    bridge.lastPublishedSnapshotBySession[activation.grant.target.sessionID] = seeded.seed
                    let initialFrame = seeded.runFacts?.supplementalNeedsUser == nil
                        ? nil
                        : AgentSessionLinkRuntimeBridge.TargetPublicationFrame(
                            endpoint: activation.grant.target,
                            sourceSequence: seeded.sequence,
                            snapshot: seeded.seed,
                            runFacts: seeded.runFacts
                        )
                    bridge.installObservation(
                        for: seeded.candidate,
                        initialActivity: seeded.seed.lastActivityAt,
                        initialFrame: initialFrame
                    )
                } else if bridge.chains[activation.grant.target.sessionID] == nil {
                    bridge.lastPublishedSnapshotBySession.removeValue(forKey: activation.grant.target.sessionID)
                    bridge.installObservation(for: seeded.candidate, initialActivity: seeded.seed.lastActivityAt)
                    bridge.publishTargetSnapshot(forTargetSession: activation.grant.target.sessionID)
                }
            }
        }
        if committed.state.grants[.messages(committed.state.key)] != nil {
            bridge.knownMessagesEndpoints.formUnion([first, second])
        }

        await bridge.invalidateToolAdvertisement(forObserverSession: first.sessionID)
        await bridge.invalidateToolAdvertisement(forObserverSession: second.sessionID)
        await bridge.refreshCommunicationEligibility(for: [first.sessionID, second.sessionID])

        if firstHold != nil {
            let prompt = await bridge.buildPromptInventory(for: first)
            host.agentSessionLinkReleasePromptInventoryHold(firstHold, for: first, publishing: prompt)
        }
        if secondHold != nil {
            let prompt = await bridge.buildPromptInventory(for: second)
            host.agentSessionLinkReleasePromptInventoryHold(secondHold, for: second, publishing: prompt)
        }

        await bridge.requestProjectionRefresh(.sessions([first.sessionID, second.sessionID]))
        if committed.state.grants[.messages(committed.state.key)] == nil {
            await pruneMessagesEndpoints([first, second], bridge: bridge)
        }
        await bridge.refreshCommunicationProjection(for: [first, second], invalidateCatalog: false)
        return .applied
    }

    private static func commitDurableOnlyIfNeeded(
        snapshot: AgentSessionLinkPairEditorSnapshot,
        canonical: AgentSessionOversightIntent,
        firstToSecond: DomainAgentSessionLinkLevel,
        secondToFirst: DomainAgentSessionLinkLevel,
        bridge: AgentSessionLinkRuntimeBridge
    ) async -> AgentSessionLinkPairMutationOutcome {
        guard let store = bridge.intentStore, let reviewed = snapshot.pairReview else {
            return .unchanged
        }
        let first = snapshot.firstEndpoint
        return await bridge.withPairRetirementLane(canonical) {
            guard !bridge.isFrozenForTermination else {
                return .failed(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert)
            }
            guard await store.pairReview(for: canonical) == reviewed,
                  disclosuresStillMatch(snapshot: snapshot, bridge: bridge)
            else {
                let refreshed = try? await prepare(first: snapshot.firstEndpoint, second: snapshot.secondEndpoint, bridge: bridge).get()
                return .stale(refreshed: refreshed, message: AgentSessionLinkPairEditorCopy.staleEditMessage)
            }
            let forwardLevel = reviewed.forward.key.observerSessionID == first.sessionID ? firstToSecond : secondToFirst
            let reverseLevel = reviewed.forward.key.observerSessionID == first.sessionID ? secondToFirst : firstToSecond
            let receipt = await store.confirmPair(
                reviewed,
                decision: .link(forward: forwardLevel, reverse: reverseLevel)
            )
            switch receipt.outcome {
            case .applied:
                for transition in receipt.transitions {
                    let assertion = await store.assertionGeneration(for: transition.pair)
                    bridge.launchCoordinator?.noteInteractiveTokenChange(
                        pair: transition.pair,
                        token: transition.after,
                        assertedAt: assertion
                    )
                }
                return .applied
            case .unchanged:
                return .unchanged
            case .tokenMismatch:
                let refreshed = try? await prepare(first: snapshot.firstEndpoint, second: snapshot.secondEndpoint, bridge: bridge).get()
                return .stale(refreshed: refreshed, message: AgentSessionLinkPairEditorCopy.staleEditMessage)
            case .writeFailed:
                return .failed(message: AgentSessionOversightPersistenceCopy.addWriteFailed)
            case .blocked, .absent:
                return .failed(message: AgentSessionOversightPersistenceCopy.unreadable)
            }
        }
    }

    private static func performUnlink(
        first: DomainAgentSessionLinkEndpointIdentity,
        second: DomainAgentSessionLinkEndpointIdentity,
        canonical: AgentSessionOversightIntent,
        expectedReferences: Set<DomainAgentSessionLinkReference>?,
        expectedPairState: DomainAgentSessionLinkPairState?,
        expectedPairReview: AgentSessionLinkPairReview?,
        expectedPairAssertions: LinkPairAssertions?,
        bridge: AgentSessionLinkRuntimeBridge
    ) async -> AgentSessionLinkPairMutationOutcome {
        let transaction = bridge.registerTransaction()
        defer { bridge.finishTransaction(transaction) }

        guard !bridge.isFrozenForTermination else {
            return .failed(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert)
        }

        let liveAndDurable: StepOutcome<(committed: DomainAgentSessionLinkPairCommit?, mutatedStore: Bool, removalRefused: Bool)> =
            await bridge.withPairRetirementLane(canonical) {
                guard !bridge.isFrozenForTermination else {
                    return .done(.failed(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert))
                }
                guard let currentState = await bridge.authority.pairState(between: first, and: second) else {
                    return .done(.failed(message: AgentOversightUICopy.staleSelectionMessage))
                }
                if let expectedPairState, currentState != expectedPairState {
                    let refreshed = try? await prepare(first: first, second: second, bridge: bridge).get()
                    return .done(.stale(refreshed: refreshed, message: AgentSessionLinkPairEditorCopy.staleEditMessage))
                }
                if let expectedReferences {
                    let liveReferences = Set(currentState.grants.values.map(\.reference))
                    guard liveReferences == expectedReferences else {
                        let refreshed = try? await prepare(first: first, second: second, bridge: bridge).get()
                        return .done(.stale(refreshed: refreshed, message: AgentSessionLinkPairEditorCopy.staleEditMessage))
                    }
                }

                // Check durable review fence when clean (never accepting `clean -> nil` drift);
                // when unlink was confirmed during a pending retry (`expectedPairReview == nil`),
                // verify pending-aware three-slot assertions match before queueing FIFO withdrawal.
                var reviewedForStore: AgentSessionLinkPairReview?
                if let store = bridge.intentStore {
                    await store.serializationBarrier()
                    let currentReview = await store.pairReview(for: canonical)
                    if let expectedPairReview {
                        guard currentReview == expectedPairReview else {
                            let refreshed = try? await prepare(first: first, second: second, bridge: bridge).get()
                            return .done(.stale(refreshed: refreshed, message: AgentSessionLinkPairEditorCopy.staleEditMessage))
                        }
                    } else if let expectedPairAssertions {
                        guard await store.linkPairAssertions(canonical) == expectedPairAssertions else {
                            let refreshed = try? await prepare(first: first, second: second, bridge: bridge).get()
                            return .done(.stale(refreshed: refreshed, message: AgentSessionLinkPairEditorCopy.staleEditMessage))
                        }
                    }
                    reviewedForStore = currentReview
                }

                let committed: DomainAgentSessionLinkPairCommit?
                if !currentState.grants.isEmpty {
                    do {
                        committed = try await bridge.authority.applyPairEdit(expected: currentState, edit: .unlink)
                    } catch {
                        let refreshed = try? await prepare(first: first, second: second, bridge: bridge).get()
                        return .done(.stale(refreshed: refreshed, message: AgentSessionLinkPairEditorCopy.staleEditMessage))
                    }
                } else {
                    committed = nil
                }

                var mutatedStore = false
                var removalRefused = false
                if let store = bridge.intentStore {
                    let receipt = await store.unlinkPair(canonical, reviewed: reviewedForStore)
                    switch receipt.outcome {
                    case .applied:
                        mutatedStore = true
                        for transition in receipt.transitions {
                            let assertion = await store.assertionGeneration(for: transition.pair)
                            bridge.launchCoordinator?.noteRevocation(
                                pair: transition.pair,
                                assertedAt: assertion,
                                preservesIntent: false
                            )
                        }
                    case .unchanged, .absent:
                        break
                    case .tokenMismatch:
                        // Live grants were already withdrawn if present; surface honest unsaved state.
                        removalRefused = true
                        bridge.persistencePresentation.availability = .blocked(
                            receipt.saveError ?? AgentSessionOversightPersistenceCopy.stopWriteFailed
                        )
                        bridge.publishPersistencePresentation()
                    case .writeFailed, .blocked:
                        if committed == nil {
                            return .done(.failed(message: AgentSessionOversightPersistenceCopy.stopWriteFailed))
                        }
                        removalRefused = true
                        bridge.persistencePresentation.availability = .blocked(
                            receipt.saveError ?? AgentSessionOversightPersistenceCopy.stopWriteFailed
                        )
                        bridge.publishPersistencePresentation()
                    }
                }
                return .ok((committed, mutatedStore, removalRefused))
            }

        let result: (committed: DomainAgentSessionLinkPairCommit?, mutatedStore: Bool, removalRefused: Bool)
        switch liveAndDurable {
        case let .ok(value):
            result = value
        case let .done(outcome), let .compensatedAfterCommit(outcome, _):
            return outcome
        }

        if let committed = result.committed {
            await settlePairRevocations(committed.revocations, stillObserving: [], bridge: bridge)
        }
        await bridge.invalidateToolAdvertisement(forObserverSession: first.sessionID)
        await bridge.invalidateToolAdvertisement(forObserverSession: second.sessionID)
        await bridge.refreshCommunicationEligibility(for: [first.sessionID, second.sessionID])
        // Refresh targeted endpoints BEFORE pruning knownMessagesEndpoints so Messages-only UI pills clear.
        await bridge.requestProjectionRefresh(.sessions([first.sessionID, second.sessionID]))
        await pruneMessagesEndpoints([first, second], bridge: bridge)
        await bridge.refreshCommunicationProjection(for: [first, second], invalidateCatalog: false)
        // Access has ended and the lane is free: a slow save delays only this reply.
        if let store = bridge.intentStore {
            let saved = await store.removalIsSaved(of: [
                AgentSessionOversightIntent(observerSessionID: first.sessionID, targetSessionID: second.sessionID),
                AgentSessionOversightIntent(observerSessionID: second.sessionID, targetSessionID: first.sessionID),
                canonical.messagesKey
            ])
            guard saved, !result.removalRefused else {
                return .failed(message: AgentSessionOversightPersistenceCopy.stopWriteFailed)
            }
        }
        return (result.committed == nil && !result.mutatedStore) ? .unchanged : .applied
    }

    private static func settlePairRevocations(
        _ notices: [DomainAgentSessionLinkRevocationNotice],
        stillObserving: Set<EndpointPair>,
        clearsAutoWakeSelection: Bool = true,
        bridge: AgentSessionLinkRuntimeBridge
    ) async {
        let remaining = stillObserving
        for notice in notices {
            let reference = DomainAgentSessionLinkReference(linkID: notice.linkID, generation: notice.generation)
            bridge.bookkeepingByReference.removeValue(forKey: reference)
            guard !notice.isMessagesPair else { continue }
            bridge.monitorSeenByReference.removeValue(forKey: reference)
            AgentSessionLinkExecutionRuntime.cancelRunStartedByRevokedLink(notice)
            bridge.activityRecorder?.retire(
                .init(
                    id: notice.linkID,
                    generation: notice.generation,
                    observer: notice.observerSessionID,
                    target: notice.targetSessionID
                ),
                removingHistory: false
            )
            if let observer = notice.observerEndpoint {
                bridge.passiveNoticesByObserver[observer]?.localInputFrontiers.removeValue(forKey: reference)
                if clearsAutoWakeSelection,
                   let target = notice.targetEndpoint,
                   !remaining.contains(EndpointPair(observer: observer, target: target)),
                   let host = bridge.host,
                   let candidate = host.agentSessionLinkCandidate(for: observer, includeLocation: false)
                {
                    // Explicit removal of Observe clears target-level Auto-wake selection.
                    var selected = host.agentSessionLinkAutoWakeTargetSessionIDs(for: candidate)
                    if selected.remove(target.sessionID) != nil {
                        _ = host.agentSessionLinkSetAutoWakeTargetSessionIDs(selected, for: observer)
                    }
                }
            }
        }
        bridge.releasePendingSends(after: notices)
        let targetSessions = Set(notices.filter { !$0.isMessagesPair }.map(\.targetSessionID))
        await bridge.reconcile(afterTargetSessions: targetSessions)
        for sessionID in Set(notices.flatMap { [$0.observerSessionID, $0.targetSessionID] }) {
            let outbound = await bridge.authority.links(forObserver: sessionID)
            if outbound.isEmpty {
                bridge.knownObserverEndpoints = bridge.knownObserverEndpoints.filter { $0.sessionID != sessionID }
            }
            let inbound = await bridge.authority.links(forTarget: sessionID)
            if inbound.isEmpty {
                bridge.knownTargetEndpoints = bridge.knownTargetEndpoints.filter { $0.sessionID != sessionID }
            }
        }
    }

    private static func pruneMessagesEndpoints(
        _ endpoints: [DomainAgentSessionLinkEndpointIdentity],
        bridge: AgentSessionLinkRuntimeBridge
    ) async {
        for endpoint in endpoints {
            let inputs = await bridge.authority.projectionInputs(forEndpoint: endpoint)
            AgentSessionLinkPeerCommunication.recordPublishedCommunicationRevision(
                communicationRevision: inputs.communication?.communicationRevision ?? 0,
                authorityRevision: inputs.outbound.authorityRevision,
                for: endpoint,
                bridge: bridge
            )
            if inputs.messagesPeers.isEmpty {
                bridge.knownMessagesEndpoints.remove(endpoint)
                bridge.cachedMessagesPeersByEndpoint.removeValue(forKey: endpoint)
            } else {
                bridge.cachedMessagesPeersByEndpoint[endpoint] = inputs.messagesPeers
            }
        }
    }

    private static func mapPairError(
        _ error: DomainAgentSessionLinkPairError,
        first: DomainAgentSessionLinkEndpointIdentity,
        second: DomainAgentSessionLinkEndpointIdentity,
        bridge: AgentSessionLinkRuntimeBridge
    ) async -> AgentSessionLinkPairMutationOutcome {
        switch error {
        case .stale, .pending, .invalidSeed:
            let refreshed = try? await prepare(first: first, second: second, bridge: bridge).get()
            return .stale(refreshed: refreshed, message: AgentSessionLinkPairEditorCopy.staleEditMessage)
        case .restricted:
            return .failed(message: AgentSessionLinkPairEditorCopy.restrictedLinkWarning)
        case .scopeOwned:
            return .failed(message: AgentSessionLinkPairEditorCopy.scopeLockedExplanation)
        case .unavailable:
            return .failed(message: "Both sessions must be loaded, user-owned top-level chats with agent_session_link enabled.")
        }
    }

    private static func independentScopeSummaries(
        firstID: UUID,
        secondID: UUID,
        firstName: String,
        secondName: String,
        bridge: AgentSessionLinkRuntimeBridge
    ) -> [String] {
        var summaries: [String] = []
        let runtime = bridge.delegationScopes
        for (id, name) in [(firstID, firstName), (secondID, secondName)] where runtime.sessionWideApprovals.contains(id) {
            summaries.append("\(name): Grant all for this session")
        }
        for scope in runtime.allLiveScopes() {
            let touchesPair: Bool = switch scope.grant.kind {
            case let .session(target):
                scope.grant.granteeSessionID == firstID || scope.grant.granteeSessionID == secondID
                    || target == firstID || target == secondID
            case .tree, .workspace, .allSessions:
                scope.grant.granteeSessionID == firstID || scope.grant.granteeSessionID == secondID
            }
            guard touchesPair else { continue }
            let granteeName = scope.grant.granteeSessionID == firstID ? firstName
                : scope.grant.granteeSessionID == secondID ? secondName
                : (
                    DelegationDisplayNames.sessionTitle(scope.grant.granteeSessionID)
                        ?? AgentMonitorSessionIDFormatter.short(scope.grant.granteeSessionID)
                )
            summaries.append("\(granteeName): \(DelegationActiveScopesSection.summary(scope))")
        }
        return summaries
    }

    private static func supportingRecordDescriptions(
        firstName: String,
        secondName: String,
        abGrant: DomainAgentSessionLinkGrant?,
        baGrant: DomainAgentSessionLinkGrant?,
        messagesGrant: DomainAgentSessionLinkGrant?,
        abSaved: AgentSessionOversightIntent?,
        baSaved: AgentSessionOversightIntent?,
        messagesSaved: AgentSessionOversightIntent?
    ) -> [String] {
        var items: [String] = []
        if let level = abGrant?.level ?? abSaved?.level {
            let scopeSuffix = (abGrant?.sourceScopeID ?? abSaved?.sourceScopeID) != nil ? " (scope-owned)" : ""
            items.append("\(firstName) → \(secondName): \(AgentSessionLinkPairEditorCopy.levelTitle(level))\(scopeSuffix)")
        } else if abGrant != nil {
            items.append("\(firstName) → \(secondName): Restricted legacy grant")
        }
        if let level = baGrant?.level ?? baSaved?.level {
            let scopeSuffix = (baGrant?.sourceScopeID ?? baSaved?.sourceScopeID) != nil ? " (scope-owned)" : ""
            items.append("\(secondName) → \(firstName): \(AgentSessionLinkPairEditorCopy.levelTitle(level))\(scopeSuffix)")
        } else if baGrant != nil {
            items.append("\(secondName) → \(firstName): Restricted legacy grant")
        }
        if messagesGrant != nil || messagesSaved != nil {
            items.append("\(firstName) ↔ \(secondName): Messages link")
        }
        return items
    }
}
