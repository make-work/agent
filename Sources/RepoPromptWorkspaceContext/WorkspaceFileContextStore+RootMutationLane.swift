import CoreServices
import Dispatch
import Foundation
import RepoPromptCodeMapCore
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceCore

extension WorkspaceFileContextStore {
    /// Revokes path-level authority immediately for an explicit file mutation without making
    /// disk I/O wait behind retained publisher-derived codemap convergence. The returned token
    /// and retained flight continue fencing demand/projection admission until derived work settles.
    func beginCodemapPathFence(
        rootID: UUID,
        commands: [CodemapInvalidationCommand]
    ) -> CodemapPathFenceToken? {
        beginCodemapPathInvalidation(rootID: rootID, commands: commands).token
    }

    /// Invalidates codemap graph-index authority synchronously, while letting publisher ingress
    /// commit the basic catalog without awaiting derived engine/graph convergence.
    func beginCodemapPathInvalidation(
        rootID: UUID,
        commands rawCommands: [CodemapInvalidationCommand],
        publicationCorrelation: EditFlowPerf.LifecycleCorrelation? = nil,
        diagnosticRootToken: UUID? = nil,
        servicePublicationSequence: UInt64? = nil
    ) -> (token: CodemapPathFenceToken?, flightID: UUID?, task: Task<Void, Never>?) {
        let commands = rawCommands.compactMap(standardizedCodemapInvalidationCommand)
        let paths = codemapPaths(in: commands)
        guard !paths.isEmpty, let state = rootStatesByID[rootID] else { return (nil, nil, nil) }
        let rootEpoch = WorkspaceCodemapRootEpoch(rootID: rootID, rootLifetimeID: state.lifetimeID)

        retainCodemapRootStatusCoverageAcrossPathInvalidation(
            rootEpoch: rootEpoch,
            standardizedRelativePaths: paths
        )
        advanceCodemapGraphIndexInvalidationGeneration(rootEpoch: rootEpoch)
        _ = cancelCodemapGraphIndexBuildLaunchForInvalidation(rootEpoch: rootEpoch)

        let token = CodemapPathFenceToken(
            id: UUID(),
            rootEpoch: rootEpoch,
            standardizedRelativePaths: paths,
            shouldRescheduleGraphIndex: true
        )
        codemapPathFenceTokensByID[token.id] = token

        let predecessorTask = codemapPathInvalidationFlightsByRootEpoch[rootEpoch]?.task
        let cleanupTask = codemapCleanupFlightsByRootID[rootID]?.task
        guard var session = codemapSessionsByRootEpoch[rootEpoch] else {
            #if DEBUG
                guard codemapPathInvalidationStageHandlerForTesting != nil else {
                    return (token, nil, nil)
                }
                let flightID = UUID()
                activeCodemapPathInvalidationFlightIDs.insert(flightID)
                let task = Task { [weak self] in
                    guard let self else { return }
                    await reportCodemapPathInvalidationStage(
                        .rootMutationFence,
                        rootEpoch: rootEpoch,
                        flightID: flightID,
                        publicationCorrelation: publicationCorrelation,
                        diagnosticRootToken: diagnosticRootToken,
                        servicePublicationSequence: servicePublicationSequence
                    )
                    await finishCodemapPathInvalidationWithoutAuthority(
                        flightID: flightID,
                        rootEpoch: rootEpoch
                    )
                }
                codemapPathInvalidationFlightsByRootEpoch[rootEpoch] = CodemapPathInvalidationFlight(
                    id: flightID,
                    rootEpoch: rootEpoch,
                    task: task
                )
                return (token, flightID, task)
            #else
                return (token, nil, nil)
            #endif
        }

        let removedMarkerReadiness = session.markerReadinessByFileID.values
            .filter { paths.contains($0.standardizedRelativePath) }
            .map {
                WorkspaceCodemapMarkerReadinessChange(
                    fileID: $0.fileID,
                    standardizedRelativePath: $0.standardizedRelativePath,
                    requestGeneration: $0.requestGeneration,
                    pathGeneration: $0.pathGeneration,
                    state: .unavailable
                )
            }
            .sorted {
                if $0.standardizedRelativePath != $1.standardizedRelativePath {
                    return $0.standardizedRelativePath < $1.standardizedRelativePath
                }
                return $0.fileID.uuidString < $1.fileID.uuidString
            }
        for change in removedMarkerReadiness {
            session.markerReadinessByFileID.removeValue(forKey: change.fileID)
        }
        let markerReadinessEvent: WorkspaceCodemapMarkerReadinessEvent? = if removedMarkerReadiness.isEmpty {
            nil
        } else {
            WorkspaceCodemapMarkerReadinessEvent(
                rootEpoch: rootEpoch,
                revision: session.markerReadinessRevision &+ 1,
                changes: removedMarkerReadiness
            )
        }
        if markerReadinessEvent != nil {
            session.markerReadinessRevision &+= 1
        }

        var affectedRecords: [CodemapDemandRecord] = []
        for (fileID, record) in session.demandsByFileID where paths.contains(record.identity.standardizedRelativePath) {
            affectedRecords.append(record)
            session.demandsByFileID.removeValue(forKey: fileID)
            session.bundlesByRequestID.removeValue(forKey: record.ticket.requestID)?.close()
        }
        let affectedRequestIDs = Set(affectedRecords.map(\.ticket.requestID))
        session.presentationRecordsByID = session.presentationRecordsByID.filter {
            $0.value.requestIDs.isDisjoint(with: affectedRequestIDs)
        }
        for record in affectedRecords {
            record.task?.cancel()
        }
        for path in paths {
            let current = session.pathGenerationsByRelativePath[path] ?? session.authority.ingressGeneration
            session.pathGenerationsByRelativePath[path] = current == .max ? .max : current + 1
        }

        let graph = session.selectionGraph
        codemapSessionsByRootEpoch[rootEpoch] = session
        if let markerReadinessEvent {
            yieldCodemapMarkerReadiness(markerReadinessEvent)
        }

        let flightID = UUID()
        activeCodemapPathInvalidationFlightIDs.insert(flightID)
        let task = Task { [weak self] in
            guard let self else { return }
            await reportCodemapPathInvalidationStage(
                .rootMutationFence,
                rootEpoch: rootEpoch,
                flightID: flightID,
                publicationCorrelation: publicationCorrelation,
                diagnosticRootToken: diagnosticRootToken,
                servicePublicationSequence: servicePublicationSequence
            )
            guard await waitForCodemapRootMutationFenceIfNeeded(rootEpoch: rootEpoch) else {
                await finishCodemapPathInvalidation(flightID: flightID, authority: session.authority)
                return
            }
            if let cleanupTask {
                await reportCodemapPathInvalidationStage(
                    .cleanupFlight,
                    rootEpoch: rootEpoch,
                    flightID: flightID,
                    publicationCorrelation: publicationCorrelation,
                    diagnosticRootToken: diagnosticRootToken,
                    servicePublicationSequence: servicePublicationSequence
                )
                await cleanupTask.value
            }
            if let predecessorTask {
                await reportCodemapPathInvalidationStage(
                    .predecessorFlight,
                    rootEpoch: rootEpoch,
                    flightID: flightID,
                    publicationCorrelation: publicationCorrelation,
                    diagnosticRootToken: diagnosticRootToken,
                    servicePublicationSequence: servicePublicationSequence
                )
                await predecessorTask.value
            }
            guard await codemapAuthorityIsCurrent(session.authority) else {
                await finishCodemapPathInvalidation(flightID: flightID, authority: session.authority)
                return
            }
            await performCodemapPathInvalidation(
                flightID: flightID,
                authority: session.authority,
                engine: session.engine,
                setupTask: session.setupTask,
                graph: graph,
                commands: commands,
                publicationCorrelation: publicationCorrelation,
                diagnosticRootToken: diagnosticRootToken,
                servicePublicationSequence: servicePublicationSequence
            )
        }
        codemapPathInvalidationFlightsByRootEpoch[rootEpoch] = CodemapPathInvalidationFlight(
            id: flightID,
            rootEpoch: rootEpoch,
            task: task
        )
        return (token, flightID, task)
    }
    @discardableResult
    func removeCodemapPathFenceToken(id: UUID) -> Bool {
        codemapPathFenceTokensByID.removeValue(forKey: id) != nil
    }

    func releaseCodemapPathFence(
        _ token: CodemapPathFenceToken?,
        didCommitMutation: Bool = true
    ) {
        guard let token else { return }
        guard removeCodemapPathFenceToken(id: token.id) else {
            #if DEBUG
                discardedCodemapPathFenceReleaseCounterForTesting += 1
            #endif
            return
        }
        // The fence itself advanced projection/path authority and cancelled old work. A failed
        // disk mutation still needs one restoration preload, while committed work needs the same
        // reschedule against the new public catalog.
        if token.shouldRescheduleGraphIndex {
            codemapGraphIndexBuildReschedulePendingRootEpochs.insert(token.rootEpoch)
        }
        _ = didCommitMutation
        schedulePendingCodemapGraphIndexBuildIfFullyUnfenced(rootEpoch: token.rootEpoch)
        resumeCodemapPathQuiescenceWaitersIfNeeded(rootEpoch: token.rootEpoch)
    }

    func retainCodemapPathFenceUntilMutationDrain(
        _ token: CodemapPathFenceToken?,
        service: FileSystemService,
        relativePaths: Set<String>
    ) {
        Task { [weak self] in
            await service.awaitMutationDrain(conflictingWith: relativePaths)
            await self?.releaseCodemapPathFence(token, didCommitMutation: true)
        }
    }

    func beginCodemapRootMutationFence(
        rootID: UUID,
        command: CodemapInvalidationCommand,
        cancelCleanupWaitWithCaller: Bool = false
    ) async -> CodemapRootMutationFenceToken? {
        guard let initialState = rootStatesByID[rootID] else { return nil }
        let rootEpoch = WorkspaceCodemapRootEpoch(
            rootID: rootID,
            rootLifetimeID: initialState.lifetimeID
        )
        let token: CodemapRootMutationFenceToken
        while true {
            guard await waitForCodemapRootMutationFenceIfNeeded(rootEpoch: rootEpoch),
                  !Task.isCancelled,
                  rootStatesByID[rootID]?.lifetimeID == rootEpoch.rootLifetimeID
            else {
                return nil
            }
            if codemapPathWorkIsQuiescent(rootEpoch: rootEpoch) {
                token = CodemapRootMutationFenceToken(id: UUID(), rootEpoch: rootEpoch)
                codemapRootMutationFenceTokensByRootEpoch[rootEpoch] = token
                break
            }
            // Drain path work before acquiring the root fence. Retained path flights wait on an
            // already-held root fence, so installing the root fence first would make each side
            // wait for the other. After path work drains, loop back through the root-fence lane so
            // competing root mutations remain serialized.
            guard await waitForCodemapPathQuiescenceIfNeeded(rootEpoch: rootEpoch) else {
                return nil
            }
        }
        var didTransferFenceOwnership = false
        defer {
            if !didTransferFenceOwnership {
                finishCodemapRootMutationFence(token, didCommitMutation: false)
            }
        }
        await fenceCodemapRootAuthority(
            rootIDs: [rootID],
            command: command,
            cancellableCleanupEpoch: cancelCleanupWaitWithCaller ? rootEpoch : nil
        )
        guard !Task.isCancelled,
              rootStatesByID[rootID]?.lifetimeID == rootEpoch.rootLifetimeID
        else {
            return nil
        }
        didTransferFenceOwnership = true
        return token
    }

    func codemapPathWorkIsQuiescent(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> Bool {
        codemapPathInvalidationFlightsByRootEpoch[rootEpoch] == nil &&
            !codemapPathFenceTokensByID.values.contains(where: { $0.rootEpoch == rootEpoch })
    }

    func waitForCodemapPathQuiescenceIfNeeded(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async -> Bool {
        while !codemapPathWorkIsQuiescent(rootEpoch: rootEpoch) {
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if codemapPathWorkIsQuiescent(rootEpoch: rootEpoch) ||
                        Task.isCancelled ||
                        rootStatesByID[rootEpoch.rootID]?.lifetimeID != rootEpoch.rootLifetimeID
                    {
                        continuation.resume()
                    } else {
                        codemapPathQuiescenceWaitersByRootEpoch[rootEpoch, default: [:]][waiterID] = continuation
                    }
                }
            } onCancel: {
                Task { await self.cancelCodemapPathQuiescenceWaiter(rootEpoch: rootEpoch, waiterID: waiterID) }
            }
            guard !Task.isCancelled,
                  rootStatesByID[rootEpoch.rootID]?.lifetimeID == rootEpoch.rootLifetimeID
            else { return false }
        }
        return true
    }

    func cancelCodemapPathQuiescenceWaiter(
        rootEpoch: WorkspaceCodemapRootEpoch,
        waiterID: UUID
    ) {
        guard let continuation = codemapPathQuiescenceWaitersByRootEpoch[rootEpoch]?
            .removeValue(forKey: waiterID)
        else { return }
        if codemapPathQuiescenceWaitersByRootEpoch[rootEpoch]?.isEmpty == true {
            codemapPathQuiescenceWaitersByRootEpoch.removeValue(forKey: rootEpoch)
        }
        continuation.resume()
    }

    func resumeCodemapPathQuiescenceWaitersIfNeeded(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) {
        guard codemapPathWorkIsQuiescent(rootEpoch: rootEpoch) else { return }
        let waiters = codemapPathQuiescenceWaitersByRootEpoch.removeValue(forKey: rootEpoch) ?? [:]
        for continuation in waiters.values {
            continuation.resume()
        }
    }

    func waitForCodemapRootMutationFenceIfNeeded(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async -> Bool {
        while codemapRootMutationFenceTokensByRootEpoch[rootEpoch] != nil {
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if codemapRootMutationFenceTokensByRootEpoch[rootEpoch] == nil || Task.isCancelled {
                        continuation.resume()
                    } else {
                        codemapRootMutationFenceWaitersByRootEpoch[rootEpoch, default: [:]][waiterID] = continuation
                    }
                }
            } onCancel: {
                Task { await self.cancelCodemapRootMutationFenceWaiter(rootEpoch: rootEpoch, waiterID: waiterID) }
            }
            guard !Task.isCancelled,
                  rootStatesByID[rootEpoch.rootID]?.lifetimeID == rootEpoch.rootLifetimeID
            else { return false }
        }
        return true
    }

    func cancelCodemapRootMutationFenceWaiter(
        rootEpoch: WorkspaceCodemapRootEpoch,
        waiterID: UUID
    ) {
        guard let continuation = codemapRootMutationFenceWaitersByRootEpoch[rootEpoch]?
            .removeValue(forKey: waiterID)
        else { return }
        if codemapRootMutationFenceWaitersByRootEpoch[rootEpoch]?.isEmpty == true {
            codemapRootMutationFenceWaitersByRootEpoch.removeValue(forKey: rootEpoch)
        }
        continuation.resume()
    }

    func finishCodemapRootMutationFence(
        _ token: CodemapRootMutationFenceToken?,
        didCommitMutation: Bool
    ) {
        guard let token,
              codemapRootMutationFenceTokensByRootEpoch[token.rootEpoch] == token
        else { return }
        codemapRootMutationFenceTokensByRootEpoch.removeValue(forKey: token.rootEpoch)
        // Root fencing detaches the previous authority before the mutation begins. Restore
        // preload even when the disk operation fails; successful mutations observe the same
        // post-publication scheduling point.
        if rootStatesByID[token.rootEpoch.rootID]?.lifetimeID == token.rootEpoch.rootLifetimeID {
            codemapGraphIndexBuildReschedulePendingRootEpochs.insert(token.rootEpoch)
        }
        _ = didCommitMutation
        let waiters = codemapRootMutationFenceWaitersByRootEpoch.removeValue(forKey: token.rootEpoch) ?? [:]
        for continuation in waiters.values {
            continuation.resume()
        }
        schedulePendingCodemapGraphIndexBuildIfFullyUnfenced(rootEpoch: token.rootEpoch)
    }
}
