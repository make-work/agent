import Combine
import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

/// Starts and stops the app-wide optional workers as their switches change. It is their only starter.
@MainActor
final class OptionalFeatureReconciler {
    /// `start` is called once per switch-on. A failed start is not repeated: the worker shows its error.
    struct Worker {
        let start: @MainActor () -> Void
        let stop: @MainActor () -> Void
    }

    typealias RetireProvider = @MainActor (AgentTabSession, AgentSessionRuntimeStore.Scope) -> Void

    private let settings: GlobalSettingsStore
    private let workers: [OptionalFeature: Worker]
    private let retireProvider: RetireProvider
    private weak var manager: WindowStatesManager?
    private var running: Set<OptionalFeature> = []
    private var isFrozen = false
    private var observations: Set<AnyCancellable> = []
    private var switchReconcileTask: Task<Void, Never>?

    init(
        settings: GlobalSettingsStore, manager: WindowStatesManager, workers: [OptionalFeature: Worker],
        retireProvider: @escaping RetireProvider = { session, scope in
            // It waits for a finished turn to be cleaned up, so nothing here may wait for it.
            Task { await scope.w25RetireIdleProvider(of: session) }
        }
    ) {
        self.settings = settings
        self.manager = manager
        self.workers = workers
        self.retireProvider = retireProvider
    }

    func start() {
        guard observations.isEmpty, !isFrozen else { return }
        settings.optionalFeatureChanges
            .sink { [weak self] _ in self?.switchesChanged() }
            .store(in: &observations)
        // A turn that was running at the switch keeps its process until the turn ends.
        if let store = manager?.agentRuntimeStore {
            let task = Task { [weak self, store] in
                let stream = await store.w25ObserveWriterRunStateChanges()
                for await ids in stream {
                    guard let self, !isFrozen else { break }
                    runStatesChanged(ids)
                }
            }
            AnyCancellable { task.cancel() }.store(in: &observations)
        }
        reconcileWorkers()
    }

    /// Quit has begun. Whatever still runs is stopped by the quit sequence, and nothing starts again.
    func freeze() {
        isFrozen = true
        switchReconcileTask?.cancel()
        switchReconcileTask = nil
        observations.removeAll()
    }

    #if DEBUG
        func test_awaitPendingSwitchReconcile() async {
            await switchReconcileTask?.value
        }
    #endif

    private func switchesChanged() {
        switchReconcileTask?.cancel()
        switchReconcileTask = nil
        reconcileWorkers()
        guard !isFrozen, let manager else { return }
        let disabledFeatures = Set(OptionalFeature.allCases.filter { !settings.optionalFeatures().isOn($0) })
        guard !disabledFeatures.isEmpty else { return }
        let store = manager.agentRuntimeStore
        let windowScopes = manager.allWindows.map(\.agentModeViewModel.runtimeSessionStore)
        switchReconcileTask = Task { [weak self, store] in
            let targets = await store.w25SessionsUsingDisabledFeatures(
                disabledFeatures,
                windowScopes: windowScopes
            )
            guard let self, !isFrozen, !Task.isCancelled else { return }
            for target in targets {
                retireProvider(target.session, target.scope)
            }
        }
    }

    private func reconcileWorkers() {
        for (feature, worker) in workers where !isFrozen {
            if settings.optionalFeatures().isOn(feature) {
                if running.insert(feature).inserted { worker.start() }
            } else if running.remove(feature) != nil {
                worker.stop()
            }
        }
    }

    private func runStatesChanged(_ sessionIDs: Set<UUID>) {
        guard !isFrozen, let manager, !sessionIDs.isEmpty else { return }
        let disabledFeatures = Set(OptionalFeature.allCases.filter { !settings.optionalFeatures().isOn($0) })
        guard !disabledFeatures.isEmpty else { return }
        let store = manager.agentRuntimeStore
        Task { [weak self, store] in
            let targets = await store.w25WriterSessionsUsingDisabledFeatures(
                sessionIDs: sessionIDs,
                disabledFeatures: disabledFeatures
            )
            guard let self, !isFrozen else { return }
            for target in targets {
                retireProvider(target.session, target.scope)
            }
        }
    }
}
