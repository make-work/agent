import Foundation
import RepoPromptAIContracts

package protocol CursorACPModelDiscoveryClient: Sendable {
    func discoverModels(workspacePath: String?) async throws -> ACPDiscoveredSessionModels?
}

// SEARCH-HELPER: Cursor ACP model polling, dynamic discovery, subscribe, registry refresh
/// Centralized polling service for Cursor ACP dynamic model options.
///
/// Cursor can expose model metadata through ACP session bootstrap responses. This mirrors the
/// OpenCode model discovery path while preserving Cursor's static Auto fallback when no
/// dynamic model metadata is available yet.
package actor CursorACPModelPollingService {
    package struct Registry: Sendable {
        let update: @Sendable (ACPDiscoveredSessionModels) -> Bool
        let snapshot: @Sendable () -> ACPDiscoveredSessionModels?
        let snapshotAfterWarm: @Sendable () async -> ACPDiscoveredSessionModels?

        package init(
            update: @escaping @Sendable (ACPDiscoveredSessionModels) -> Bool,
            snapshot: @escaping @Sendable () -> ACPDiscoveredSessionModels?,
            snapshotAfterWarm: @escaping @Sendable () async -> ACPDiscoveredSessionModels?
        ) {
            self.update = update
            self.snapshot = snapshot
            self.snapshotAfterWarm = snapshotAfterWarm
        }
    }

    package struct Snapshot: Equatable {
        package let models: ACPDiscoveredSessionModels
        package let fetchedAt: Date
        package let isLiveDiscovery: Bool
    }

    private let client: any CursorACPModelDiscoveryClient
    private let registry: Registry
    private let intervalNanos: UInt64

    private var pollingTask: Task<Void, Never>?
    package struct RefreshResult {
        package let isReady: Bool
        package let advertisedCount: Int?
        package let errorMessage: String?
    }

    private var inFlightRefresh: Task<RefreshResult, Never>?
    /// The refresh `suspend()` cancelled. Nothing new starts until it has ended.
    private var stoppedRefresh: Task<RefreshResult, Never>?
    private var oneShotDiscoveries: Set<Task<ACPDiscoveredSessionModels?, any Error>> = []
    private var continuations: [UUID: AsyncStream<Snapshot>.Continuation] = [:]
    #if DEBUG
        private var testRefreshNowInFlightJoinObservers: [UUID: AsyncStream<Void>.Continuation] = [:]
    #endif
    private var latest: Snapshot?
    private var preferredWorkspacePath: String?
    private var isShutdown = false
    private var isSuspended: Bool

    package init(
        client: any CursorACPModelDiscoveryClient,
        registry: Registry,
        intervalNanos: UInt64 = 300_000_000_000,
        isSuspended: Bool = false
    ) {
        self.client = client
        self.registry = registry
        self.intervalNanos = intervalNanos
        self.isSuspended = isSuspended
    }

    package func latestSnapshot() async -> Snapshot? {
        if let latest {
            return latest
        }
        return await registrySnapshotAfterWarmingStore()
    }

    #if DEBUG
        package func test_refreshNowInFlightJoinEvents() -> AsyncStream<Void> {
            let id = UUID()
            let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            testRefreshNowInFlightJoinObservers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeTestRefreshNowInFlightJoinObserver(id) }
            }
            return stream
        }
    #endif

    package func discoverOnce(workspacePath: String?) async throws -> Snapshot? {
        guard !isShutdown else { return nil }
        await awaitStoppedRefresh()
        guard !isSuspended else { throw CancellationError() }
        preferredWorkspacePath = normalizedWorkspacePath(workspacePath)
        let discovery = Task { [client, workspacePath = preferredWorkspacePath] in
            try await client.discoverModels(workspacePath: workspacePath)
        }
        oneShotDiscoveries.insert(discovery)
        let result = await withTaskCancellationHandler { await discovery.result } onCancel: { discovery.cancel() }
        oneShotDiscoveries.remove(discovery)
        // Stays true after `resume()`, so a result from before the switch-off is never published.
        guard !discovery.isCancelled, !isSuspended else { throw CancellationError() }
        guard let discovered = try result.get() else { return nil }
        applyRefreshResult(discovered)
        return await latestSnapshot()
    }

    package func subscribe(workspacePath: String?) async -> AsyncStream<Snapshot> {
        guard !isShutdown else {
            return AsyncStream { continuation in
                continuation.finish()
            }
        }

        preferredWorkspacePath = normalizedWorkspacePath(workspacePath)
        let id = UUID()
        let (stream, continuation) = AsyncStream<Snapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }

        if latest == nil, let cached = await registrySnapshotAfterWarmingStore() {
            guard !isShutdown else {
                continuation.finish()
                return stream
            }
            if latest == nil {
                latest = cached
            }
        }
        if let latest {
            continuation.yield(latest)
        }

        guard !isShutdown else { return stream }
        startPollingIfNeeded()
        return stream
    }

    @discardableResult
    package func refreshNow(workspacePath: String?) async -> Bool {
        await refreshCatalog(workspacePath: workspacePath).isReady
    }

    package func refreshCatalog(workspacePath: String?) async -> RefreshResult {
        guard !isShutdown, !isSuspended else { return .init(isReady: false, advertisedCount: nil, errorMessage: "Cursor discovery is stopped.") }
        preferredWorkspacePath = normalizedWorkspacePath(workspacePath)
        if let existing = inFlightRefresh {
            #if DEBUG
                publishTestRefreshNowInFlightJoin()
            #endif
            return await existing.value
        }
        return await performRefresh()
    }

    /// Stops discovery while the provider is switched off, and returns once all discovery in flight
    /// has ended. Unlike `shutdown()`, subscribers stay attached so that `resume()` can serve them again.
    package func suspend() async {
        guard !isShutdown else { return }
        isSuspended = true
        latest = nil
        pollingTask?.cancel()
        pollingTask = nil
        if let inFlightRefresh {
            inFlightRefresh.cancel()
            stoppedRefresh = inFlightRefresh
            self.inFlightRefresh = nil
        }
        for discovery in oneShotDiscoveries {
            discovery.cancel()
        }
        await awaitStoppedRefresh()
    }

    package func resume() {
        guard !isShutdown, isSuspended else { return }
        isSuspended = false
        if !continuations.isEmpty { startPollingIfNeeded() }
    }

    private func awaitStoppedRefresh() async {
        while let refresh = stoppedRefresh {
            _ = await refresh.value
            if stoppedRefresh == refresh { stoppedRefresh = nil }
        }
        while let discovery = oneShotDiscoveries.first(where: \.isCancelled) {
            _ = await discovery.result
            oneShotDiscoveries.remove(discovery)
        }
    }

    package func shutdown(finishSubscribers: Bool = true) async {
        isShutdown = true
        pollingTask?.cancel()
        pollingTask = nil
        inFlightRefresh?.cancel()
        inFlightRefresh = nil
        #if DEBUG
            let activeTestJoinObservers = testRefreshNowInFlightJoinObservers
            testRefreshNowInFlightJoinObservers.removeAll()
            for continuation in activeTestJoinObservers.values {
                continuation.finish()
            }
        #endif
        if finishSubscribers {
            let activeContinuations = continuations
            continuations.removeAll()
            for continuation in activeContinuations.values {
                continuation.finish()
            }
        }
    }

    private func startPollingIfNeeded() {
        guard !isShutdown, !isSuspended else { return }
        guard pollingTask == nil else { return }
        pollingTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                _ = await performRefresh()
                do {
                    try await Task.sleep(nanoseconds: intervalNanos)
                } catch {
                    break
                }
            }
        }
    }

    private func stopPollingIfIdle() {
        guard continuations.isEmpty else { return }
        pollingTask?.cancel()
        pollingTask = nil
    }

    private func removeSubscriber(_ id: UUID) {
        continuations.removeValue(forKey: id)
        stopPollingIfIdle()
    }

    #if DEBUG
        private func publishTestRefreshNowInFlightJoin() {
            for continuation in testRefreshNowInFlightJoinObservers.values {
                continuation.yield(())
            }
        }

        private func removeTestRefreshNowInFlightJoinObserver(_ id: UUID) {
            testRefreshNowInFlightJoinObservers.removeValue(forKey: id)
        }
    #endif

    private func performRefresh() async -> RefreshResult {
        await awaitStoppedRefresh()
        guard !isShutdown, !isSuspended else { return .init(isReady: false, advertisedCount: nil, errorMessage: "Cursor discovery is stopped.") }
        if let existing = inFlightRefresh {
            return await existing.value
        }

        let workspacePath = preferredWorkspacePath
        let task = Task<RefreshResult, Never> { [weak self, workspacePath] in
            guard let self else { return .init(isReady: false, advertisedCount: nil, errorMessage: nil) }
            do {
                let discovered = try await client.discoverModels(workspacePath: workspacePath)
                guard !Task.isCancelled else { return .init(isReady: false, advertisedCount: nil, errorMessage: nil) }
                if let discovered {
                    await applyRefreshResult(discovered)
                    return .init(isReady: true, advertisedCount: discovered.options.count, errorMessage: nil)
                }
                await publishLiveReadinessWithoutModels()
                return .init(isReady: true, advertisedCount: nil, errorMessage: "Cursor returned no model metadata. Previous models were kept.")
            } catch {
                // Keep the last registry/cache snapshot when preflight or ACP discovery fails.
                return .init(isReady: false, advertisedCount: nil, errorMessage: error.localizedDescription)
            }
        }
        inFlightRefresh = task
        defer { if inFlightRefresh == task { inFlightRefresh = nil } }
        return await task.value
    }

    private func publishLiveReadinessWithoutModels() {
        guard !isShutdown, !isSuspended else { return }
        let models = latest?.models
            ?? registry.snapshot()
            ?? ACPDiscoveredSessionModels(options: [], currentModelRaw: nil)
        let snapshot = Snapshot(models: models, fetchedAt: Date(), isLiveDiscovery: true)
        guard latest?.models != snapshot.models || latest?.isLiveDiscovery == false else { return }
        latest = snapshot
        for continuation in continuations.values {
            continuation.yield(snapshot)
        }
    }

    private func applyRefreshResult(_ discovered: ACPDiscoveredSessionModels) {
        guard !isShutdown, !isSuspended else { return }
        _ = registry.update(discovered)
        guard let normalized = registry.snapshot() else { return }
        let snapshot = Snapshot(models: normalized, fetchedAt: Date(), isLiveDiscovery: true)
        guard latest?.models != snapshot.models || latest?.isLiveDiscovery == false else { return }
        latest = snapshot
        for continuation in continuations.values {
            continuation.yield(snapshot)
        }
    }

    private func registrySnapshotAfterWarmingStore() async -> Snapshot? {
        guard let models = await registry.snapshotAfterWarm() else {
            return nil
        }
        return Snapshot(models: models, fetchedAt: Date(), isLiveDiscovery: false)
    }

    private func normalizedWorkspacePath(_ path: String?) -> String? {
        guard let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.path
    }
}
