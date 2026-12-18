import Foundation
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
@MainActor
enum AgentSessionLinkPairTransaction {
    /// Returns true if any live grant or saved slot already connects these two sessions.
    /// Used by legacy Oversee shortcuts so existing Messages or Observe links open the Link & Edit
    /// editor instead of silently bypassing confirmation via `suppressOversightLinkConfirmation`.
    static func hasExistingNonManagedOrPairLink(
        observer: DomainAgentSessionLinkEndpointIdentity,
        target: DomainAgentSessionLinkEndpointIdentity,
        bridge: AgentSessionLinkRuntimeBridge? = nil
    ) async -> Bool {
        let bridge = bridge ?? .shared
        guard observer.sessionID != target.sessionID else { return false }
        if let state = await bridge.authority.pairState(between: observer, and: target) {
            let forward = state.grants[.direction(holder: observer.sessionID, subject: target.sessionID)]
            if let forward, forward.level != .manage { return true }
            if forward == nil, state.grants[.messages(state.key)] != nil { return true }
            if state.requiresRestrictionResolution { return true }
        }
        if let store = bridge.intentStore {
            let intent = AgentSessionOversightIntent(
                observerSessionID: observer.sessionID,
                targetSessionID: target.sessionID
            )
            if let review = await store.pairReview(for: intent) {
                let forwardSlot = observer.sessionID == review.forward.key.observerSessionID
                    ? review.forward
                    : review.reverse
                if let saved = forwardSlot.token?.pair, saved.level != .manage { return true }
                if forwardSlot.token == nil, review.messages.token != nil { return true }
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
        var saveState = "not_persisted"
        if let store = bridge.intentStore {
            if await store.readyLaunchLoad == nil {
                _ = await store.loadForLaunch()
            }
            await store.serializationBarrier()
            pairReview = await store.pairReview(for: canonical)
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

        let abSavedSlot: AgentSessionLinkPairReview.Slot? = pairReview.map {
            $0.forward.key.observerSessionID == first.sessionID ? $0.forward : $0.reverse
        }
        let baSavedSlot: AgentSessionLinkPairReview.Slot? = pairReview.map {
            $0.forward.key.observerSessionID == second.sessionID ? $0.forward : $0.reverse
        }
        let messagesSavedSlot = pairReview?.messages

        let wasLinked = !pairState.grants.isEmpty
            || abSavedSlot?.token != nil
            || baSavedSlot?.token != nil
            || messagesSavedSlot?.token != nil

        let currentFirstToSecond = abGrant?.level ?? abSavedSlot?.token?.pair.level ?? .messages
        let currentSecondToFirst = baGrant?.level ?? baSavedSlot?.token?.pair.level ?? .messages
        let firstToSecondScopeID = abGrant?.sourceScopeID ?? abSavedSlot?.token?.pair.sourceScopeID
        let secondToFirstScopeID = baGrant?.sourceScopeID ?? baSavedSlot?.token?.pair.sourceScopeID
        let isRestricted = pairState.requiresRestrictionResolution
        let hasRedundantMessagesSlot = (abGrant != nil || baGrant != nil) && (messagesGrant != nil || messagesSavedSlot?.token != nil)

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
            abSaved: abSavedSlot?.token?.pair,
            baSaved: baSavedSlot?.token?.pair,
            messagesSaved: messagesSavedSlot?.token?.pair
        )

        var saveBlockerReason: String?
        if isRestricted {
            saveBlockerReason = AgentSessionLinkPairEditorCopy.restrictedLinkWarning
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
    /// this pair without revoking unrelated delegation scopes.
    static func unlink(
        first: DomainAgentSessionLinkEndpointIdentity,
        second: DomainAgentSessionLinkEndpointIdentity,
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
            await performUnlink(first: first, second: second, canonical: canonical, bridge: bridge)
        }
    }

    private enum StepOutcome<Value> {
        case ok(Value)
        case done(AgentSessionLinkPairMutationOutcome)
    }

    private struct EndpointPair: Hashable {
        let observer: DomainAgentSessionLinkEndpointIdentity
        let target: DomainAgentSessionLinkEndpointIdentity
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

        let durableStep: StepOutcome<AgentSessionOversightIntentMutationReceipt?> =
            await bridge.withPairRetirementLane(canonical) {
                guard !bridge.isFrozenForTermination else {
                    return .done(.failed(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert))
                }
                await bridge.refreshCommunicationEligibility(for: [first.sessionID, second.sessionID])
                guard let currentState = await bridge.authority.pairState(between: first, and: second),
                      currentState == snapshot.pairState,
                      bridge.communicationEndpointsMatch(currentState)
                else {
                    let refreshed = try? await prepare(first: first, second: second, bridge: bridge).get()
                    return .done(.stale(refreshed: refreshed, message: AgentSessionLinkPairEditorCopy.staleEditMessage))
                }

                guard let store = bridge.intentStore else {
                    return .ok(nil)
                }
                guard let reviewed = snapshot.pairReview else {
                    return .done(.failed(message: AgentSessionOversightPersistenceCopy.unreadable))
                }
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
                switch receipt.outcome {
                case .applied, .unchanged:
                    if !receipt.isDurable {
                        bridge.persistencePresentation.availability = receipt.saveState == "pending" ? .saving
                            : receipt.saveState == "not_persisted" ? .suppressed
                            : .blocked(receipt.saveError ?? "Live link applied; continuity saving failed. It is not durable or shared.")
                        bridge.publishPersistencePresentation()
                    }
                    for transition in receipt.transitions {
                        let assertion = await store.assertionGeneration(for: transition.pair)
                        bridge.launchCoordinator?.noteInteractiveTokenChange(
                            pair: transition.pair,
                            token: transition.after,
                            assertedAt: assertion
                        )
                    }
                    return .ok(receipt)
                case .tokenMismatch:
                    let refreshed = try? await prepare(first: first, second: second, bridge: bridge).get()
                    return .done(.stale(refreshed: refreshed, message: AgentSessionLinkPairEditorCopy.staleEditMessage))
                case .writeFailed:
                    return .done(.failed(message: AgentSessionOversightPersistenceCopy.addWriteFailed))
                case .blocked, .absent:
                    return .done(.failed(message: AgentSessionOversightPersistenceCopy.unreadable))
                }
            }

        let durableReceipt: AgentSessionOversightIntentMutationReceipt?
        switch durableStep {
        case let .ok(receipt):
            durableReceipt = receipt
        case let .done(outcome):
            return outcome
        }

        if bridge.isFrozenForTermination {
            return .failed(message: AgentSessionOversightPersistenceCopy.shutdownAfterInsert)
        }
        bridge.publishPersistencePresentation()

        // Reserve and commit live authority edit atomically.
        let reservation: DomainAgentSessionLinkPairReservation
        do {
            reservation = try await bridge.authority.reservePairEdit(
                expected: snapshot.pairState,
                edit: .confirm(first: firstToSecond, second: secondToFirst)
            )
        } catch let error as DomainAgentSessionLinkPairError {
            await compensateFreshAdditions(durableReceipt, canonical: canonical, bridge: bridge)
            return await mapPairError(error, first: first, second: second, bridge: bridge)
        } catch {
            await compensateFreshAdditions(durableReceipt, canonical: canonical, bridge: bridge)
            return .failed(message: AgentOversightUICopy.staleSelectionMessage)
        }

        if reservation.additions.isEmpty, reservation.removals.isEmpty {
            await bridge.authority.abandonPairEdit(reservation)
            return durableReceipt?.outcome == .applied ? .applied : .unchanged
        }

        // Register bookkeeping for every reserved addition before committing.
        let store = bridge.intentStore
        var reservedReferences: [DomainAgentSessionLinkReference] = []
        for addition in reservation.additions {
            let reference = AgentSessionLinkRuntimeBridge.reference(for: addition)
            let intent = AgentSessionOversightIntent(
                observerSessionID: addition.observer.sessionID,
                targetSessionID: addition.target.sessionID,
                level: addition.level ?? .messages
            )
            let token = await store?.token(for: intent)
            let assertion = await store?.assertionGeneration(for: intent)
            bridge.bookkeepingByReference[reference] = AgentSessionLinkRuntimeBridge.ReferenceBookkeeping(
                pair: intent,
                token: token,
                assertionGeneration: assertion,
                observerEndpoint: addition.observer,
                targetEndpoint: addition.target,
                restoration: nil
            )
            reservedReferences.append(reference)
        }

        // Build synchronous observation seeds for any newly added Observe/Manage directions.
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
                for reference in reservedReferences {
                    bridge.bookkeepingByReference.removeValue(forKey: reference)
                }
                await compensateFreshAdditions(durableReceipt, canonical: canonical, bridge: bridge)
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

        let firstHold = host.agentSessionLinkWithholdPromptInventory(for: first)
        let secondHold = host.agentSessionLinkWithholdPromptInventory(for: second)
        let committed: DomainAgentSessionLinkPairCommit
        do {
            committed = try await bridge.authority.commitPairEdit(reservation, seeds: seeds)
        } catch let error as DomainAgentSessionLinkPairError {
            host.agentSessionLinkReleasePromptInventoryHold(firstHold, for: first, publishing: nil)
            host.agentSessionLinkReleasePromptInventoryHold(secondHold, for: second, publishing: nil)
            for reference in reservedReferences {
                bridge.bookkeepingByReference.removeValue(forKey: reference)
            }
            await compensateFreshAdditions(durableReceipt, canonical: canonical, bridge: bridge)
            return await mapPairError(error, first: first, second: second, bridge: bridge)
        } catch {
            host.agentSessionLinkReleasePromptInventoryHold(firstHold, for: first, publishing: nil)
            host.agentSessionLinkReleasePromptInventoryHold(secondHold, for: second, publishing: nil)
            for reference in reservedReferences {
                bridge.bookkeepingByReference.removeValue(forKey: reference)
            }
            await compensateFreshAdditions(durableReceipt, canonical: canonical, bridge: bridge)
            return .failed(message: AgentOversightUICopy.staleSelectionMessage)
        }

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
        } else {
            await pruneMessagesEndpoints([first, second], bridge: bridge)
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
        await bridge.refreshCommunicationProjection(for: [first, second], invalidateCatalog: false)
        return .applied
    }

    private static func performUnlink(
        first: DomainAgentSessionLinkEndpointIdentity,
        second: DomainAgentSessionLinkEndpointIdentity,
        canonical: AgentSessionOversightIntent,
        bridge: AgentSessionLinkRuntimeBridge
    ) async -> AgentSessionLinkPairMutationOutcome {
        let transaction = bridge.registerTransaction()
        defer { bridge.finishTransaction(transaction) }

        guard !bridge.isFrozenForTermination else {
            return .failed(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert)
        }

        let liveAndDurable: StepOutcome<DomainAgentSessionLinkPairCommit?> =
            await bridge.withPairRetirementLane(canonical) {
                guard !bridge.isFrozenForTermination else {
                    return .done(.failed(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert))
                }
                let currentState = await bridge.authority.pairState(between: first, and: second)
                if let store = bridge.intentStore {
                    await store.serializationBarrier()
                    if let review = await store.pairReview(for: canonical) {
                        let receipt = await store.confirmPair(review, decision: .unlink)
                        if receipt.outcome == .writeFailed {
                            return .done(.failed(message: AgentSessionOversightPersistenceCopy.stopWriteFailed))
                        }
                        for transition in receipt.transitions {
                            let assertion = await store.assertionGeneration(for: transition.pair)
                            bridge.launchCoordinator?.noteRevocation(
                                pair: transition.pair,
                                assertedAt: assertion,
                                preservesIntent: false
                            )
                        }
                    }
                    // When pairReview is nil (protected/unreadable durable row), local withdrawal
                    // of live grants still proceeds per spec.
                }
                guard let currentState, !currentState.grants.isEmpty else {
                    return .ok(nil)
                }
                do {
                    let committed = try await bridge.authority.applyPairEdit(expected: currentState, edit: .unlink)
                    return .ok(committed)
                } catch {
                    return .done(.failed(message: AgentOversightUICopy.staleSelectionMessage))
                }
            }

        let committed: DomainAgentSessionLinkPairCommit?
        switch liveAndDurable {
        case let .ok(value):
            committed = value
        case let .done(outcome):
            return outcome
        }

        if let committed {
            await settlePairRevocations(committed.revocations, stillObserving: [], bridge: bridge)
        }
        await pruneMessagesEndpoints([first, second], bridge: bridge)
        await bridge.invalidateToolAdvertisement(forObserverSession: first.sessionID)
        await bridge.invalidateToolAdvertisement(forObserverSession: second.sessionID)
        await bridge.refreshCommunicationEligibility(for: [first.sessionID, second.sessionID])
        await bridge.requestProjectionRefresh(.sessions([first.sessionID, second.sessionID]))
        await bridge.refreshCommunicationProjection(for: [first, second], invalidateCatalog: false)
        return committed == nil ? .unchanged : .applied
    }

    private static func settlePairRevocations(
        _ notices: [DomainAgentSessionLinkRevocationNotice],
        stillObserving: Set<EndpointPair>,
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
                if let target = notice.targetEndpoint,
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
        for endpoint in endpoints where bridge.knownMessagesEndpoints.contains(endpoint) {
            let inputs = await bridge.authority.projectionInputs(forEndpoint: endpoint)
            if inputs.messagesPeers.isEmpty {
                bridge.knownMessagesEndpoints.remove(endpoint)
            }
        }
    }

    /// Compensates only fresh additions created by THIS operation; never resurrects a removed right.
    private static func compensateFreshAdditions(
        _ receipt: AgentSessionOversightIntentMutationReceipt?,
        canonical: AgentSessionOversightIntent,
        bridge: AgentSessionLinkRuntimeBridge
    ) async {
        guard let store = bridge.intentStore, let receipt, !bridge.isFrozenForTermination else { return }
        let freshAdditions = receipt.transitions.filter { $0.before == nil && $0.after != nil }
        guard !freshAdditions.isEmpty else { return }
        await bridge.withPairRetirementLane(canonical) {
            for transition in freshAdditions {
                guard let token = transition.after else { continue }
                let assertion = await store.assertionGeneration(for: transition.pair)
                _ = await store.remove(transition.pair, ifCurrent: token, assertedAt: assertion)
                bridge.launchCoordinator?.noteInteractiveTokenChange(
                    pair: transition.pair,
                    token: nil,
                    assertedAt: assertion
                )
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
