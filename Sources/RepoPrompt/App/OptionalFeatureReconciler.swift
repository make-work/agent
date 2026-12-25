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

    init(
        settings: GlobalSettingsStore, manager: WindowStatesManager, workers: [OptionalFeature: Worker],
        retireProvider: @escaping RetireProvider = { session, scope in
            // It waits for a finished turn to be cleaned up, so nothing here may wait for it.
            Task { await scope.execution?.retireIdleProvider(of: session, in: scope) }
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
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.switchesChanged() } }
            .store(in: &observations)
        // A turn that was running at the switch keeps its process until the turn ends.
        manager?.agentRuntimeStore.writerRunStateChanges
            .sink { [weak self] ids in MainActor.assumeIsolated { self?.runStatesChanged(ids) } }
            .store(in: &observations)
        reconcileWorkers()
    }

    /// Quit has begun. Whatever still runs is stopped by the quit sequence, and nothing starts again.
    func freeze() {
        isFrozen = true
        observations.removeAll()
    }

    private func switchesChanged() {
        reconcileWorkers()
        guard let manager else { return }
        var seen: Set<ObjectIdentifier> = []
        let hosts = manager.allWindows.map(\.agentModeViewModel.runtimeHost) + manager.agentRuntimeStore.retainedExecutionHosts
        for host in hosts where seen.insert(ObjectIdentifier(host.scope)).inserted {
            host.scope.sessions.values.forEach { retireIfOff($0, in: host.scope) }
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
        for id in sessionIDs {
            guard case let .unique(writer)? = manager?.agentRuntimeStore.resolveWriter(sessionID: id) else { continue }
            retireIfOff(writer.session, in: writer.scope)
        }
    }

    private func retireIfOff(_ session: AgentTabSession, in scope: AgentSessionRuntimeStore.Scope) {
        guard !isFrozen, let feature = session.selectedAgent.optionalFeature,
              !settings.optionalFeatures().isOn(feature) else { return }
        retireProvider(session, scope)
    }
}
