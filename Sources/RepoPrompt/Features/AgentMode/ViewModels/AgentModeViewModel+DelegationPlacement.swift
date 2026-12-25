import Foundation
import RepoPromptAgentRuntime

extension AgentModeViewModel {
    /// Compatibility entry for local creation callers; saved admin targets prepare a writer before
    /// entering their final synchronous decision region. There is no unloaded-file rewrite fallback.
    func commitDelegationPlacement(
        sessionID: UUID,
        organizationalParentID: UUID?,
        delegationScopeID: UUID?
    ) throws -> DelegationPlacementCommit? {
        try runtimeHost.w25CommitDelegationPlacementSync(
            sessionID: sessionID,
            organizationalParentID: organizationalParentID,
            delegationScopeID: delegationScopeID,
            projectWriter: { [self] writer in
                projectLocalDelegationPlacement(
                    writer: writer,
                    sessionID: sessionID,
                    organizationalParentID: organizationalParentID,
                    delegationScopeID: delegationScopeID
                )
            }
        )
    }

    func commitDelegationPlacementAsync(
        sessionID: UUID,
        organizationalParentID: UUID?,
        delegationScopeID: UUID?
    ) async throws -> DelegationPlacementCommit? {
        try await runtimeHost.w25CommitDelegationPlacement(
            sessionID: sessionID,
            organizationalParentID: organizationalParentID,
            delegationScopeID: delegationScopeID,
            projectWriter: { [self] writer in
                projectLocalDelegationPlacement(
                    writer: writer,
                    sessionID: sessionID,
                    organizationalParentID: organizationalParentID,
                    delegationScopeID: delegationScopeID
                )
            }
        )
    }

    private func projectLocalDelegationPlacement(
        writer: AgentSessionRuntimeStore.Writer,
        sessionID: UUID,
        organizationalParentID: UUID?,
        delegationScopeID: UUID?
    ) {
        WindowStatesManager.shared.projectDelegationPlacement(writer)
        // An isolated composition may not be registered as a window yet.
        if var entry = ownerValidatedSessionIndex[sessionID] {
            entry.organizationalParentID = organizationalParentID
            entry.delegationScopeID = delegationScopeID
            sessionIndexStore.applyLocalUpsert(entry)
        }
    }

    private func delegationSpawnTargetFallback(for sessionID: UUID) -> DelegationSpawnTargetPlacement? {
        ownerValidatedSessionIndex[sessionID].map { entry in
            DelegationSpawnTargetPlacement(
                organizationalParentID: entry.organizationalParentID,
                parentSessionID: entry.parentSessionID,
                createdByOverseerSessionID: entry.createdByOverseerSessionID,
                delegationScopeID: entry.delegationScopeID
            )
        }
    }

    private func resolvedUniqueLiveTabID(for sessionID: UUID) -> UUID? {
        let snapshot = makePersistentBindingResolutionSnapshot(for: [sessionID])
        if case let .unique(tabID) = persistentBindingResolution(for: sessionID, using: snapshot) {
            return tabID
        }
        return nil
    }

    /// Placement facts of a session this window owns: the live tab when there is one, else the
    /// owner-validated index entry; `nil` when neither is known.
    func delegationSpawnTargetPlacement(sessionID: UUID) -> DelegationSpawnTargetPlacement? {
        runtimeHost.w25DelegationSpawnTargetPlacementSync(
            liveTabID: resolvedUniqueLiveTabID(for: sessionID),
            expectedSessionID: sessionID,
            indexFallback: delegationSpawnTargetFallback(for: sessionID)
        )
    }

    func delegationSpawnTargetPlacementAsync(sessionID: UUID) async -> DelegationSpawnTargetPlacement? {
        await runtimeHost.w25DelegationSpawnTargetPlacement(
            liveTabID: resolvedUniqueLiveTabID(for: sessionID),
            expectedSessionID: sessionID,
            indexFallback: delegationSpawnTargetFallback(for: sessionID)
        )
    }

    /// What an `agent_run start` into `tabID` by `creatorSessionID` would target, for scope admission:
    /// a new session, an existing session with no tree placement (it joins under the creator), an
    /// already-placed session that stays put (adopted, spawned, or the creator's own lane), or another
    /// creator's lane that the start would move.
    func delegationSpawnTarget(tabID: UUID?, creatorSessionID: UUID?) -> DelegationSpawnTarget {
        guard let tabID, let sessionID = boundSessionID(for: tabID) else { return .newSession }
        return DelegationSpawnTarget.classify(
            sessionID: sessionID,
            placement: delegationSpawnTargetPlacement(sessionID: sessionID),
            creatorSessionID: creatorSessionID
        )
    }

    /// Stages an auto-join stamp on the exact creating runtime, without publishing an incomplete
    /// payload through the ordinary placement writer. The creator's configured first save owns
    /// persistence; membership still sees the in-memory placement immediately.
    func stageCreationDelegationPlacementIfUnplaced(
        creationHandle: AgentSessionCreationHandle,
        sessionID: UUID,
        creatorSessionID: UUID,
        delegationScopeID: UUID
    ) throws -> Bool {
        let stamped = try runtimeHost.w25StageCreationDelegationPlacementIfUnplacedSync(
            creationHandle: creationHandle,
            sessionID: sessionID,
            creatorSessionID: creatorSessionID,
            delegationScopeID: delegationScopeID,
            requireAdmission: { [self] session, handle in
                try requireSessionConfigurationAdmission(session, creationHandle: handle)
            }
        )
        guard stamped else { return false }
        if var entry = ownerValidatedSessionIndex[sessionID] {
            entry.organizationalParentID = creatorSessionID
            entry.delegationScopeID = delegationScopeID
            sessionIndexStore.applyLocalUpsert(entry)
        }
        return true
    }

    /// Auto-join stamp for a session created (or taken) under `creatorSessionID`'s scope. Never
    /// overwrites an existing organizational parent or scope stamp, and never moves a session whose
    /// spawn parent or lane creator is someone else.
    ///
    /// - Returns: `nil` when the session is not owned here or must not be stamped.
    func stampDelegationPlacementIfUnplaced(
        sessionID: UUID,
        creatorSessionID: UUID,
        delegationScopeID: UUID
    ) throws -> DelegationPlacementCommit? {
        guard let placement = delegationSpawnTargetPlacement(sessionID: sessionID),
              placement.admitsStamp(by: creatorSessionID)
        else { return nil }
        return try commitDelegationPlacement(
            sessionID: sessionID,
            organizationalParentID: creatorSessionID,
            delegationScopeID: delegationScopeID
        )
    }
}
