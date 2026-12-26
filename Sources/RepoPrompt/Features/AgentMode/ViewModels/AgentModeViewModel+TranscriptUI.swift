import Foundation
import RepoPromptAgentRuntime

struct AgentQuietTranscriptDisplayCache {
    struct Key: Equatable {
        let session: ObjectIdentifier
        let binding: AgentSessionRestorationBindingToken?
        let tabID: UUID?
        let presentationRevision: Int
        let maskRevision: UInt64
        let archivedSnapshotRevision: UInt64
        let cacheInvalidationRevision: UInt64
    }

    struct Archive {
        let key: Key
        let region: AgentTranscriptProjectionBuilder.DisplayMaskRegion

        func matches(_ candidate: Key) -> Bool {
            key.session == candidate.session && key.binding == candidate.binding
                && key.tabID == candidate.tabID && key.maskRevision == candidate.maskRevision
                && key.archivedSnapshotRevision == candidate.archivedSnapshotRevision
        }
    }

    let key: Key
    let result: AgentTranscriptProjectionBuilder.DisplayMaskResult
    let renderEntries: AgentTranscriptRenderEntries
    weak var validationSession: AgentTabSession?
}

@MainActor
extension AgentModeViewModel {
    func w25TranscriptFacts(
        for tabID: UUID?,
        session: TabSession?
    ) -> AgentW25TranscriptSessionFacts? {
        guard let tabID else { return nil }
        let liveSession = session ?? w25_cachedSessionsByTabID[tabID] ?? runtimeHost.w25_liveSession(for: tabID)
        let mirror = liveSession?.liveProjectionMirror()
        func overlayingMirror(_ base: AgentW25TranscriptSessionFacts) -> AgentW25TranscriptSessionFacts {
            guard let mirror else { return base }
            let resolvedIdentity = liveSession.map(ObjectIdentifier.init) ?? base.sessionIdentity
            let token = mirror.restorationReadiness.bindingToken ?? mirror.persistentBinding.map {
                AgentSessionRestorationBindingToken(
                    bindingIdentity: $0,
                    bindingTransitionGeneration: mirror.bindingTransitionGeneration
                )
            }
            if base.sessionIdentity == resolvedIdentity,
               base.activeAgentSessionID == mirror.activeAgentSessionID,
               base.persistentSessionBindingIdentity == mirror.persistentBinding,
               base.bindingTransitionGeneration == mirror.bindingTransitionGeneration,
               base.restorationBindingToken == token,
               base.bindingTransitionInProgress == mirror.bindingTransitionInProgress,
               base.hasLoadedPersistedState == mirror.hasLoadedPersistedState,
               base.sourceItemsRevision == mirror.sourceItemsRevision,
               base.isItemsEmpty == mirror.isItemsEmpty,
               base.isArchivedBlocksEmpty == mirror.isArchivedBlocksEmpty,
               base.qualifiedRestorationReadiness == mirror.restorationReadiness,
               base.localConversationOrigin == mirror.localConversationOrigin,
               base.hasSentFirstMessage == mirror.hasSentFirstMessage,
               base.isComposerStartPending == mirror.isComposerStartPending,
               base.runState == mirror.runState,
               base.hasBindingBlockingInteraction == mirror.hasBindingBlockingInteraction,
               base.quietDisplayCacheInvalidationRevision == mirror.quietDisplayCacheInvalidationRevision
            {
                return base
            }
            return AgentW25TranscriptSessionFacts(
                tabID: base.tabID,
                sessionIdentity: resolvedIdentity,
                activeAgentSessionID: mirror.activeAgentSessionID,
                persistentSessionBindingIdentity: mirror.persistentBinding,
                bindingTransitionGeneration: mirror.bindingTransitionGeneration,
                restorationBindingToken: token,
                hasLoadedPersistedState: mirror.hasLoadedPersistedState,
                bindingTransitionInProgress: mirror.bindingTransitionInProgress,
                sourceItemsRevision: mirror.sourceItemsRevision,
                isItemsEmpty: mirror.isItemsEmpty,
                isArchivedBlocksEmpty: mirror.isArchivedBlocksEmpty,
                archivedTranscriptSnapshot: base.archivedTranscriptSnapshot,
                qualifiedRestorationReadiness: mirror.restorationReadiness,
                localConversationOrigin: mirror.localConversationOrigin,
                hasSentFirstMessage: mirror.hasSentFirstMessage,
                isComposerStartPending: mirror.isComposerStartPending,
                runState: mirror.runState,
                hasBindingBlockingInteraction: mirror.hasBindingBlockingInteraction,
                displayMaskRevision: base.displayMaskRevision,
                hiddenSourceIDs: base.hiddenSourceIDs,
                terminalCommitInProgress: base.terminalCommitInProgress,
                shouldDeferQuietDisplayForTerminalCommit: base.shouldDeferQuietDisplayForTerminalCommit,
                archivedTranscriptSnapshotRevision: base.archivedTranscriptSnapshotRevision,
                quietDisplayCacheInvalidationRevision: mirror.quietDisplayCacheInvalidationRevision,
                transcriptAutoFollowArmingState: base.transcriptAutoFollowArmingState,
                restorationRecoveryNotice: base.restorationRecoveryNotice
            )
        }
        if let cached = ui.statusPills.cachedTranscriptFacts(for: tabID) {
            if let session {
                if cached.sessionIdentity == ObjectIdentifier(session) {
                    return overlayingMirror(cached)
                }
            } else {
                return overlayingMirror(cached)
            }
        }
        guard let resolvedSession = liveSession else { return nil }
        let directoryEntry = w25DirectoryEntry(forTabID: tabID)
        let bindingIdentity = mirror?.persistentBinding ?? directoryEntry?.writerIdentity?.restoration.bindingIdentity
        let transitionGeneration = mirror?.bindingTransitionGeneration ?? directoryEntry?.bindingTransitionGeneration ?? 0
        let restorationToken = mirror?.restorationReadiness.bindingToken ?? bindingIdentity.map {
            AgentSessionRestorationBindingToken(
                bindingIdentity: $0,
                bindingTransitionGeneration: transitionGeneration
            )
        } ?? directoryEntry?.writerIdentity?.restoration
        let hasLoadedPersistedState = mirror?.hasLoadedPersistedState ?? directoryEntry?.hasLoadedPersistedState ?? false
        let readiness: AgentSessionRestorationReadiness = if let mirror {
            mirror.restorationReadiness
        } else if let restorationToken, hasLoadedPersistedState {
            .authoritative(restorationToken, .persistedPayloadApplied)
        } else if let restorationToken {
            .pending(restorationToken)
        } else {
            .unbound
        }
        return AgentW25TranscriptSessionFacts(
            tabID: tabID,
            sessionIdentity: ObjectIdentifier(resolvedSession),
            activeAgentSessionID: mirror?.activeAgentSessionID ?? directoryEntry?.sessionID,
            persistentSessionBindingIdentity: bindingIdentity,
            bindingTransitionGeneration: transitionGeneration,
            restorationBindingToken: restorationToken,
            hasLoadedPersistedState: hasLoadedPersistedState,
            bindingTransitionInProgress: mirror?.bindingTransitionInProgress ?? false,
            sourceItemsRevision: mirror?.sourceItemsRevision ?? 0,
            isItemsEmpty: mirror?.isItemsEmpty ?? true,
            isArchivedBlocksEmpty: mirror?.isArchivedBlocksEmpty ?? true,
            archivedTranscriptSnapshot: .empty,
            qualifiedRestorationReadiness: readiness,
            localConversationOrigin: mirror != nil
                ? mirror?.localConversationOrigin
                : (directoryEntry?.isUnsentForegroundDraft == true ? .foregroundDraft : nil),
            hasSentFirstMessage: mirror?.hasSentFirstMessage ?? directoryEntry?.hasConversationContent ?? false,
            isComposerStartPending: mirror?.isComposerStartPending ?? false,
            runState: mirror?.runState ?? directoryEntry?.runState ?? .idle,
            hasBindingBlockingInteraction: mirror?.hasBindingBlockingInteraction ?? directoryEntry?.hasPendingInteraction ?? false,
            displayMaskRevision: 0,
            hiddenSourceIDs: [],
            terminalCommitInProgress: false,
            shouldDeferQuietDisplayForTerminalCommit: false,
            archivedTranscriptSnapshotRevision: 0,
            quietDisplayCacheInvalidationRevision: mirror?.quietDisplayCacheInvalidationRevision ?? 0,
            transcriptAutoFollowArmingState: activeTranscriptFollowBindingState.tabID == tabID
                ? activeTranscriptFollowBindingState.armingState
                : .armed,
            restorationRecoveryNotice: nil
        )
    }

    private func quietDisplayKey(
        _ facts: AgentW25TranscriptSessionFacts,
        base: AgentTranscriptPresentationSnapshot,
        mirror: AgentTabSession.LiveProjectionMirror?
    ) -> AgentQuietTranscriptDisplayCache.Key {
        .init(
            session: facts.sessionIdentity,
            binding: facts.restorationBindingToken,
            tabID: base.tabID,
            presentationRevision: base.revision,
            maskRevision: facts.displayMaskRevision,
            archivedSnapshotRevision: facts.archivedTranscriptSnapshotRevision,
            cacheInvalidationRevision: mirror?.quietDisplayCacheInvalidationRevision ?? facts.quietDisplayCacheInvalidationRevision
        )
    }

    /// Owning UI sync only. Snapshot getters never populate/invalidate this cache.
    @discardableResult
    func prepareQuietTranscriptDisplay() -> Bool {
        guard let tabID = currentTabID,
              let session = activeSession,
              let facts = w25TranscriptFacts(for: tabID, session: session)
        else { return true }
        // Inline run-state publication can reenter UI sync while the terminal barrier owns the
        // actor. Its existing phase-end callback requests the scoped refresh after that phase.
        if facts.shouldDeferQuietDisplayForTerminalCommit {
            ui.statusPills.setCachedQuietDisplay(nil, for: tabID)
            let host = runtimeHost
            Task { _ = await host.w25DeferQuietDisplayForTerminalCommitIfNeeded(tabID: tabID) }
            return false
        }
        let base = scopedActiveTranscriptPresentation(for: tabID)
        let key = quietDisplayKey(facts, base: base, mirror: session.liveProjectionMirror())
        guard ui.statusPills.cachedQuietDisplay(for: tabID)?.key != key else { return true }
        let hidden = facts.hiddenSourceIDs
        let reusable = ui.statusPills.cachedQuietArchiveDisplay(for: tabID).flatMap { $0.matches(key) ? $0.region : nil }
        let archive = hidden.isEmpty ? nil : reusable ?? AgentTranscriptProjectionBuilder.maskArchiveForLocalDisplay(
            facts.archivedTranscriptSnapshot, hiddenSourceIDs: hidden
        )
        ui.statusPills.setCachedQuietArchiveDisplay(
            archive.map { AgentQuietTranscriptDisplayCache.Archive(key: key, region: $0) },
            for: tabID
        )
        var result = AgentTranscriptProjectionBuilder.maskForLocalDisplay(
            base, archivedBlocks: facts.archivedTranscriptSnapshot.blocks, hiddenSourceIDs: hidden, reusableArchive: archive
        )
        if reusable == nil, let archive {
            // Charge the initial archive traversal to this owner sync, not just the helper call.
            result = .init(
                presentation: result.presentation, archivedBlocks: result.archivedBlocks,
                blockVisits: result.blockVisits + archive.blockVisits, rowVisits: result.rowVisits + archive.rowVisits,
                anchorVisits: result.anchorVisits, archiveBlockVisits: archive.blockVisits, archiveRowVisits: archive.rowVisits
            )
        }
        let previousRenderEntries = ui.statusPills.cachedQuietDisplay(for: tabID)?.renderEntries
            ?? (ui.transcript.snapshot.presentation.tabID == tabID ? ui.transcript.snapshot.renderEntries : nil)
        let renderEntries = AgentTranscriptRenderEntries(
            blocks: result.presentation.visibleBlocks,
            recentAssistantItemIDs: result.presentation.metadata.recentAssistantItemIDs,
            reusing: previousRenderEntries
        )
        ui.statusPills.setCachedQuietDisplay(
            AgentQuietTranscriptDisplayCache(
                key: key,
                result: result,
                renderEntries: renderEntries,
                validationSession: session
            ),
            for: tabID
        )
        #if DEBUG
            perfRecorder.increment("quiet.display.cache.build", tabID: tabID)
            perfRecorder.event("quiet.display.work", tabID: tabID, fields: [
                "blocks": String(result.blockVisits), "rows": String(result.rowVisits), "anchors": String(result.anchorVisits),
                "archiveBlocks": String(result.archiveBlockVisits), "archiveRows": String(result.archiveRowVisits)
            ])
        #endif
        return true
    }

    func selectedRestorationSettlement() -> AgentSelectedRestorationSettlement {
        AgentTranscriptPanePresentation.restorationSettlement(transcriptPaneInput(tabID: currentTabID, session: activeSession))
    }

    func transcriptPaneInput(tabID: UUID?, session: TabSession?) -> AgentTranscriptPanePresentation.Input {
        let paneOwner = transcriptPaneTargetOwner()
        // Only the resolved installed owner authorizes session evidence (scope, content, run, record);
        // awaiting-owner, settled-unowned and no-workspace targets carry none (§4.5).
        let authorizedOwner: SessionIndexOwner? = if case let .owner(owner) = paneOwner {
            owner
        } else {
            nil
        }
        let facts = w25TranscriptFacts(for: tabID, session: session)
        let scope = authorizedOwner.flatMap { owner in
            facts.flatMap { transcriptPresentationScope(for: $0) }.flatMap { $0.owner == owner ? $0 : nil }
        }
        let targetWorkspaceID: UUID? = switch paneOwner {
        case let .owner(owner): owner.workspaceID
        case let .activationFailed(owner): owner.workspaceID
        case let .awaitingOwner(workspaceID): workspaceID
        case .noWorkspace: nil
        case let .settledUnowned(workspaceID, _): workspaceID
        }
        let discovery = agentSessionLinkDiscoveryState
        let isDiscoveryPending = targetWorkspaceID != nil
            && !discovery.isComplete
            && discovery.epoch.workspaceID == targetWorkspaceID
        let presentation = scopedActiveTranscriptPresentation(for: tabID)
        let content = scope.flatMap { _ -> AgentTranscriptPaneContentFacts? in
            guard presentation.tabID == tabID, let contentScope = activeTranscriptPresentationScope else { return nil }
            return AgentTranscriptPaneContentFacts(
                scope: contentScope,
                hasUsableContent: !presentation.visibleRows.isEmpty || !presentation.workingRows.isEmpty,
                hasArchivedHistory: !(facts?.archivedTranscriptSnapshot.blocks.isEmpty ?? true)
            )
        }
        let runtimeUnavailable: AgentTranscriptPanePresentation.UnavailableReason? = if scope?.binding != nil, let facts {
            switch facts.qualifiedRestorationReadiness {
            case .interrupted: .interrupted
            case .terminal(_, .missingPayload): .missing
            case .terminal: .loadFailed
            default: nil
            }
        } else {
            nil
        }
        return AgentTranscriptPanePresentation.Input(
            target: AgentTranscriptPaneTarget(
                owner: paneOwner,
                tabID: tabID,
                sessionActivationGeneration: sessionActivationGeneration,
                scope: scope
            ),
            content: content,
            localConversation: scope.flatMap { scope in
                guard let facts, let origin = facts.localConversationOrigin else { return nil }
                return .init(
                    scope: scope,
                    origin: origin,
                    isSendingFirstMessage: !facts.hasSentFirstMessage && facts.isComposerStartPending
                )
            },
            liveRunScope: facts.flatMap { $0.runState.isActive || $0.hasBindingBlockingInteraction ? scope : nil },
            isDiscoveryPending: isDiscoveryPending,
            record: scope.flatMap { transcriptRestoration.record(for: $0.tabID) },
            runtimeUnavailable: runtimeUnavailable
        )
    }

    func restorationRecoveryNoticeDidChange(
        for tabID: UUID,
        notice: AgentSessionRestorationRecoveryNotice?
    ) {
        ui.transcript.updateRestorationRecoveryNotice(notice, for: tabID)
        guard tabID == currentTabID, !isActiveUISyncSuppressed else { return }
        syncTranscriptUIState()
    }

    func makeTranscriptUISnapshot() -> AgentTranscriptUISnapshot {
        let tabID = currentTabID
        let session = activeSession
        let facts = w25TranscriptFacts(for: tabID, session: session)
        let paneInput = transcriptPaneInput(tabID: tabID, session: session)
        let scopedBase = scopedActiveTranscriptPresentation(for: tabID)
        let cached = tabID.flatMap { id in
            facts.flatMap { facts in
                ui.statusPills.cachedQuietDisplay(for: id).flatMap {
                    $0.key == quietDisplayKey(facts, base: scopedBase, mirror: session?.liveProjectionMirror()) ? $0 : nil
                }
            }
        }
        let scopedPresentation = cached?.result.presentation ?? scopedBase
        // Existing rows/history survive a rejected operation, not a content-identity replacement.
        let canPresentExistingTranscript = paneInput.content?.canPresentExistingTranscript(for: paneInput.target) == true
        let contentScopeMismatches = activeTranscriptContentScopeMismatches(paneInput.target)
        let presentation = contentScopeMismatches && !canPresentExistingTranscript
            ? AgentTranscriptPresentationSnapshot(revision: scopedPresentation.revision)
            : scopedPresentation
        let resolvedRecoveryNotice: AgentSessionRestorationRecoveryNotice? = if let tabID,
                                                                                let observed = ui.transcript.observedRestorationRecoveryNotice(for: tabID)
        {
            observed
        } else {
            facts?.restorationRecoveryNotice
        }
        return AgentTranscriptUISnapshot(
            currentTabID: tabID,
            presentation: presentation,
            renderEntries: contentScopeMismatches && !canPresentExistingTranscript ? nil : cached?.renderEntries,
            isHydrated: isActiveTranscriptPresentationHydrated(for: tabID),
            presentationRevision: activeTranscriptPresentationRevision(for: tabID),
            displayMaskRevision: facts?.displayMaskRevision ?? 0,
            followBindingState: activeTranscriptFollowBindingState,
            activeSessionLoadInProgressTabID: activeSessionLoadInProgressTabID,
            activeBashLiveExecutionByItemID: activeBashLiveExecutionByItemID,
            runtimeFooterByItemID: agentMessageRuntimeFooters(for: tabID),
            fallbackFollowArmingState: facts?.transcriptAutoFollowArmingState ?? .armed,
            archivedBlocks: canPresentExistingTranscript ? cached?.result.archivedBlocks ?? facts?.archivedTranscriptSnapshot.blocks ?? [] : [],
            panePresentation: AgentTranscriptPanePresentation.resolve(paneInput),
            paneTarget: paneInput.target,
            restorationRecoveryNotice: resolvedRecoveryNotice
        )
    }
}
