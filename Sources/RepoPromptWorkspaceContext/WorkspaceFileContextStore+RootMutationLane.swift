import Foundation
import RepoPromptFileSystem
import RepoPromptFoundation

/// Orders changes to one root's catalog.
///
/// A root mutation waits for the running root mutation and for every running path mutation in that
/// root. A path mutation never waits: a root mutation can itself reach a missing-file prune in its
/// own root, and would then wait for itself.
extension WorkspaceFileContextStore {
    struct PathMutationToken: Hashable {
        let id: UUID
        let rootEpoch: WorkspaceCodemapRootEpoch
        let standardizedRelativePaths: Set<String>
    }

    struct RootMutationToken: Hashable {
        let id: UUID
        let rootEpoch: WorkspaceCodemapRootEpoch
    }

    func beginPathMutation(rootID: UUID, relativePaths: Set<String>) -> PathMutationToken? {
        let paths = Set(relativePaths.map(StandardizedPath.relative).filter { !$0.isEmpty })
        guard !paths.isEmpty, let state = rootStatesByID[rootID] else { return nil }
        let token = PathMutationToken(
            id: UUID(),
            rootEpoch: WorkspaceCodemapRootEpoch(rootID: rootID, rootLifetimeID: state.lifetimeID),
            standardizedRelativePaths: paths
        )
        pathMutationTokensByID[token.id] = token
        return token
    }

    func finishPathMutation(_ token: PathMutationToken?) {
        guard let token, pathMutationTokensByID.removeValue(forKey: token.id) != nil else { return }
        resumePathMutationWaitersIfClear(rootEpoch: token.rootEpoch)
    }

    /// A cancelled file mutation can still be writing. It keeps its token until that write drains.
    func finishPathMutationAfterDrain(
        _ token: PathMutationToken?,
        service: FileSystemService,
        relativePaths: Set<String>
    ) {
        Task { [weak self] in
            await service.awaitMutationDrain(conflictingWith: relativePaths)
            await self?.finishPathMutation(token)
        }
    }

    /// Returns nil when the caller was cancelled or the root was unloaded while waiting.
    func beginRootMutation(rootID: UUID) async -> RootMutationToken? {
        guard let initialState = rootStatesByID[rootID] else { return nil }
        let rootEpoch = WorkspaceCodemapRootEpoch(rootID: rootID, rootLifetimeID: initialState.lifetimeID)
        while true {
            guard await waitForRootMutation(rootEpoch: rootEpoch),
                  !Task.isCancelled,
                  rootStatesByID[rootID]?.lifetimeID == rootEpoch.rootLifetimeID
            else { return nil }
            if !hasPathMutation(rootEpoch: rootEpoch) {
                let token = RootMutationToken(id: UUID(), rootEpoch: rootEpoch)
                rootMutationTokensByRootEpoch[rootEpoch] = token
                return token
            }
            // Another root mutation can take its turn while path mutations finish, so check both again.
            guard await waitForPathMutations(rootEpoch: rootEpoch) else { return nil }
        }
    }

    func finishRootMutation(_ token: RootMutationToken?) {
        guard let token, rootMutationTokensByRootEpoch[token.rootEpoch] == token else { return }
        rootMutationTokensByRootEpoch.removeValue(forKey: token.rootEpoch)
        resumeRootMutationWaiters(rootEpoch: token.rootEpoch)
    }

    /// Drops every token and releases every waiter of a root that is being unloaded.
    func closeMutationLane(rootEpoch: WorkspaceCodemapRootEpoch) {
        rootMutationTokensByRootEpoch.removeValue(forKey: rootEpoch)
        for (id, token) in pathMutationTokensByID where token.rootEpoch == rootEpoch {
            pathMutationTokensByID.removeValue(forKey: id)
        }
        resumeRootMutationWaiters(rootEpoch: rootEpoch)
        resumePathMutationWaitersIfClear(rootEpoch: rootEpoch)
    }

    private func hasPathMutation(rootEpoch: WorkspaceCodemapRootEpoch) -> Bool {
        pathMutationTokensByID.values.contains { $0.rootEpoch == rootEpoch }
    }

    private func waitForRootMutation(rootEpoch: WorkspaceCodemapRootEpoch) async -> Bool {
        while rootMutationTokensByRootEpoch[rootEpoch] != nil {
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if rootMutationTokensByRootEpoch[rootEpoch] == nil || Task.isCancelled {
                        continuation.resume()
                    } else {
                        rootMutationWaitersByRootEpoch[rootEpoch, default: [:]][waiterID] = continuation
                    }
                }
            } onCancel: {
                Task { await self.cancelRootMutationWaiter(rootEpoch: rootEpoch, waiterID: waiterID) }
            }
            guard !Task.isCancelled,
                  rootStatesByID[rootEpoch.rootID]?.lifetimeID == rootEpoch.rootLifetimeID
            else { return false }
        }
        return true
    }

    private func waitForPathMutations(rootEpoch: WorkspaceCodemapRootEpoch) async -> Bool {
        while hasPathMutation(rootEpoch: rootEpoch) {
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if !hasPathMutation(rootEpoch: rootEpoch) || Task.isCancelled {
                        continuation.resume()
                    } else {
                        pathMutationWaitersByRootEpoch[rootEpoch, default: [:]][waiterID] = continuation
                    }
                }
            } onCancel: {
                Task { await self.cancelPathMutationWaiter(rootEpoch: rootEpoch, waiterID: waiterID) }
            }
            guard !Task.isCancelled,
                  rootStatesByID[rootEpoch.rootID]?.lifetimeID == rootEpoch.rootLifetimeID
            else { return false }
        }
        return true
    }

    private func resumeRootMutationWaiters(rootEpoch: WorkspaceCodemapRootEpoch) {
        let waiters = rootMutationWaitersByRootEpoch.removeValue(forKey: rootEpoch) ?? [:]
        waiters.values.forEach { $0.resume() }
    }

    private func resumePathMutationWaitersIfClear(rootEpoch: WorkspaceCodemapRootEpoch) {
        guard !hasPathMutation(rootEpoch: rootEpoch) else { return }
        let waiters = pathMutationWaitersByRootEpoch.removeValue(forKey: rootEpoch) ?? [:]
        waiters.values.forEach { $0.resume() }
    }

    private func cancelRootMutationWaiter(rootEpoch: WorkspaceCodemapRootEpoch, waiterID: UUID) {
        rootMutationWaitersByRootEpoch[rootEpoch]?.removeValue(forKey: waiterID)?.resume()
    }

    private func cancelPathMutationWaiter(rootEpoch: WorkspaceCodemapRootEpoch, waiterID: UUID) {
        pathMutationWaitersByRootEpoch[rootEpoch]?.removeValue(forKey: waiterID)?.resume()
    }
}
